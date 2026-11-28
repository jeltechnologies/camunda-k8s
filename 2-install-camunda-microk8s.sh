#!/usr/bin/env bash
set -euo pipefail

# 1-install-microk8s.sh adds $USER to the 'microk8s' group, but that only
# takes effect in a new login session. If this shell predates that (no
# reboot/re-login since install), re-exec ourselves under the group via
# sg instead of failing with "Insufficient permissions to access MicroK8s".
if getent group microk8s | grep -qw "$USER" && ! id -nG | grep -qw microk8s; then
  echo "=================================================================="
  echo "Applying 'microk8s' group membership for this session"
  echo "=================================================================="
  exec sg microk8s -c "$(printf '%q ' "$0" "$@")"
fi

echo ==================================================================
echo Welcome to the Camunda microk8s installer
echo ==================================================================

# Prompt for the sudo password up front, before the config wizard, so the
# install doesn't stall on a password prompt partway through (and so a
# cached credential is ready for the many sudo calls later on).
echo "This installer needs sudo. Please provide your password:"
sudo -v

# Sourced, not executed: the wizard asks for the password, which is never stored on disk and so
# can only reach this script through the shell. The wizard was written without `set -eu`.
set +euo pipefail
source ./configure-env.sh
set -euo pipefail
source ./install-env.sh

if [[ "${HELM_CHART_VERSION%%.*}" -ge 15 ]]; then
  CAMUNDA_LINE="8.10"
  CAMUNDA_LINE_DESCRIPTION="8.10+ (Camunda Hub)"
  CAMUNDA_VALUES_TEMPLATE="template-values-camunda-8.10.yaml"
else
  CAMUNDA_LINE="8.9"
  CAMUNDA_LINE_DESCRIPTION="8.9 legacy (Console + Web Modeler)"
  CAMUNDA_VALUES_TEMPLATE="template-values-camunda-8.9.yaml"
fi
# envsubst (keycunda template) only sees exported variables.
export CAMUNDA_LINE

# Force-restart kube-system pods to ensure clean state.
# Handles any stuck pods from prior node restarts/reboots.
echo "=================================================================="
echo "Restarting kube-system pods for clean state..."
echo "=================================================================="
microk8s kubectl delete pod -n kube-system --all --grace-period=0 --force 2>/dev/null || true
echo "Waiting for kube-system to recover..."
microk8s kubectl wait --namespace kube-system \
  --for=condition=ready pod \
  --selector='!job-name' \
  --timeout=30s 2>/dev/null || true

# c8ctl and the Camunda AI skills are installed by 1-install-microk8s.sh
# (its last step). The example profile below is created here instead because
# it needs ${CAMUNDA_DOMAIN}, which only exists after the wizard above.
echo "=================================================================="
echo "Creating example c8ctl profile 'dev'"
echo "=================================================================="
echo "Update the client secret below after creating a matching 'c8ctl' client"
echo "(audience: orchestration-api) at https://${CAMUNDA_DOMAIN}/keycunda/clients"
c8 add profile dev \
  --baseUrl="https://${CAMUNDA_DOMAIN}/orchestration" \
  --clientId=c8ctl \
  --clientSecret=UPDATE_ME \
  --audience=orchestration-api \
  --oAuthUrl="https://${CAMUNDA_DOMAIN}/auth/oauth2/token"

echo "=================================================================="
echo "Checking Helm version"
echo "=================================================================="
HELM_MAJOR=$(helm version --short 2>/dev/null | grep -oP 'v\K[0-9]+' | head -1)
if [[ "${HELM_MAJOR}" -lt 4 ]]; then
  echo "ERROR: Helm v4 is required (detected v${HELM_MAJOR}). Run 1-install-microk8s.sh to upgrade."
  exit 1
fi
echo "Helm $(helm version --short) — OK"

echo ==========================================
echo Fixing hosts file
echo ==========================================
sudo ./install-fix-hosts.sh

echo "=================================================================="
echo Adding Helm repositories
echo "=================================================================="
helm repo add camunda https://helm.camunda.io
helm repo update

echo "Camunda domain          : ${CAMUNDA_DOMAIN}"
echo "Password                : (hidden)"
echo "------------------------------------------------------------------"
echo "Workflow engine domain  : ${ZEEBE_DOMAIN}"
echo "Kubernetes namespace    : camunda"
echo "Helm chart version      : ${HELM_CHART_VERSION}"
echo "Camunda version         : ${CAMUNDA_APP_VERSION}"
echo "Camunda line            : ${CAMUNDA_LINE_DESCRIPTION}"
echo "Helm values template    : ${CAMUNDA_VALUES_TEMPLATE}"
echo "Elasticsearch version   : ${ES_VERSION}"
echo "PostgreSQL version      : ${PG_VERSION}"

echo "=================================================================="
echo Configuring Zeebe gRPC TCP passthrough for nginx ingress
echo "=================================================================="
microk8s kubectl get namespace ingress 2>/dev/null || microk8s kubectl create namespace ingress
microk8s kubectl create configmap nginx-ingress-tcp-microk8s-conf \
  --namespace ingress \
  --from-literal=26500="camunda/camunda-zeebe-gateway:26500" \
  --dry-run=client -o yaml | microk8s kubectl apply -f -

echo "=================================================================="
echo Waiting for nginx ingress to be ready
echo "=================================================================="
microk8s kubectl wait --namespace ingress \
  --for=condition=ready pod \
  --selector=name=nginx-ingress-microk8s \
  --timeout=120s

echo "=================================================================="
echo Creating namespaces, TLS certificates and passwords
echo "=================================================================="
if ! microk8s kubectl get namespace camunda &>/dev/null; then
    microk8s kubectl create namespace camunda
fi

./create-certifcate.sh "${CAMUNDA_DOMAIN}" -n camunda
./create-certifcate.sh "${ZEEBE_DOMAIN}"   -n camunda

# When behind a reverse proxy, pods making their own outbound HTTPS calls to $CAMUNDA_DOMAIN
# (OIDC discovery) would otherwise leave the cluster and loop back through the external proxy,
# hitting its cert instead of the one global.tls.caBundle trusts. Override CoreDNS so
# $CAMUNDA_DOMAIN resolves in-cluster to this node's own IP, landing on this box's nginx-ingress
# instead - see "Ingress-behind-proxy pitfalls" / the caBundle comments in the template-values-*
# files for the full investigation.
if [[ "${BEHIND_REVERSE_PROXY:-false}" == "true" ]]; then
  echo "=================================================================="
  echo "Behind reverse proxy - pointing \$CAMUNDA_DOMAIN at this node in CoreDNS"
  echo "=================================================================="
  NODE_INTERNAL_IP=$(microk8s kubectl get node -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
  echo "Node internal IP: ${NODE_INTERNAL_IP}"
  microk8s kubectl create configmap coredns -n kube-system \
    --from-literal=Corefile="$(cat <<COREFILE
.:53 {
    errors
    health {
      lameduck 5s
    }
    ready
    hosts {
      ${NODE_INTERNAL_IP} ${CAMUNDA_DOMAIN}
      fallthrough
    }
    log . {
      class error
    }
    kubernetes cluster.local in-addr.arpa ip6.arpa {
      pods insecure
      fallthrough in-addr.arpa ip6.arpa
    }
    prometheus :9153
    forward . /etc/resolv.conf
    cache 30
    loop
    reload
    loadbalance
}
COREFILE
)" --dry-run=client -o yaml | microk8s kubectl apply -f -
  microk8s kubectl rollout restart deployment coredns -n kube-system
  microk8s kubectl rollout status deployment coredns -n kube-system --timeout=60s
fi

echo "=================================================================="
echo Setting passwords for the cluster
echo "=================================================================="
# The password goes to kubectl through a heredoc on stdin (base64, so no quoting problems), never
# as a command-line argument, which would be visible to every user via `ps`. `create`, not
# `apply`, so no last-applied annotation copies the data. Bash heredocs are pipes/in-memory.
microk8s kubectl delete secret camunda-credentials -n camunda --ignore-not-found
PASSWORD_B64="$(printf '%s' "${PASSWORD}" | base64 -w0)"
microk8s kubectl create -f - <<SECRET_EOF
apiVersion: v1
kind: Secret
metadata:
  name: camunda-credentials
  namespace: camunda
type: Opaque
data:
  identity-identity-client-token: ${PASSWORD_B64}
  identity-connectors-client-token: ${PASSWORD_B64}
  identity-optimize-client-token: ${PASSWORD_B64}
  identity-orchestration-client-token: ${PASSWORD_B64}
  webmodeler-postgresql-user-password: ${PASSWORD_B64}
  orchestration-postgresql-password: ${PASSWORD_B64}
  identity-postgresql-password: ${PASSWORD_B64}
  keycunda-postgresql-password: ${PASSWORD_B64}
SECRET_EOF
unset PASSWORD_B64

echo "=================================================================="
echo Generating the Keycunda signing key, if it does not already exist
echo "=================================================================="
if microk8s kubectl get secret keycunda-signing-key -n camunda &>/dev/null; then
  echo "keycunda-signing-key already exists - keeping it, so existing tokens stay valid."
else
  echo "No existing signing key found, generating one..."
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 \
    | microk8s kubectl create secret generic keycunda-signing-key \
        --from-file=private-key.pem=/dev/stdin \
        -n camunda
fi

if [[ "${CAMUNDA_LINE}" == "8.10" ]]; then
  echo "=================================================================="
  echo Generating the Camunda Hub Pusher credentials, if they do not already exist
  echo "=================================================================="
  if microk8s kubectl get secret camunda-hub-pusher -n camunda &>/dev/null; then
    echo "camunda-hub-pusher already exists - keeping it."
  else
    echo "No existing Pusher credentials found, generating them..."
    microk8s kubectl create secret generic camunda-hub-pusher \
      --from-literal=app-key="$(openssl rand -hex 16)" \
      --from-literal=app-secret="$(openssl rand -hex 32)" \
      -n camunda
  fi

  echo "=================================================================="
  echo Syncing the engine secret store from the connector secrets
  echo "=================================================================="
  # camunda-secrets backs Orchestration's file secret store (`=camunda.secrets.NAME`, see
  # template-values-camunda-8.10.yaml). It is always derived from connector-secrets - the one
  # Secret admins manage through Keycunda's Secrets page - with the SECRET_ prefix stripped, since
  # that prefix is only a connectors-runtime requirement. Keycunda rewrites both on every
  # "Apply to cluster"; this step covers boxes whose connector-secrets predate that. Delete then
  # create (not apply), same as ClusterSecretsApplier, so no key outlives its removal.
  # `|| true`: a fresh install has no connector-secrets yet (pipefail would abort) -> empty mirror.
  camunda_secrets_json=$({ microk8s kubectl get secret connector-secrets -n camunda -o json 2>/dev/null || true; } \
    | python3 -c '
import json, sys
raw = sys.stdin.read()
data = (json.loads(raw).get("data") or {}) if raw.strip() else {}
data = {(k[len("SECRET_"):] if k.startswith("SECRET_") else k): v for k, v in data.items()}
print(json.dumps({"apiVersion": "v1", "kind": "Secret", "type": "Opaque",
                  "metadata": {"name": "camunda-secrets", "namespace": "camunda"},
                  "data": data}))
')
  microk8s kubectl delete secret camunda-secrets -n camunda --ignore-not-found
  echo "${camunda_secrets_json}" | microk8s kubectl create -f -
fi


echo "******************************************************************"
echo "Installation is starting"
echo ""
echo "P-L-E-A-S-E  W-A-I-T"
echo ""
echo "This may take up to 20 minutes"
echo "******************************************************************"

echo "=================================================================="
echo "Installing Elasticsearch ${ES_VERSION}"
echo "=================================================================="

envsubst '${ES_VERSION}' \
  < template-elasticsearch.yaml | microk8s kubectl apply -f -

echo "Waiting for Elasticsearch to be ready..."
microk8s kubectl rollout status statefulset/camunda-elasticsearch-master -n camunda --timeout=5m
echo "Elasticsearch installed. Service: camunda-elasticsearch-master:9200"

echo "=================================================================="
echo "Installing PostgreSQL ${PG_VERSION}"
echo "=================================================================="
envsubst '${PG_VERSION}' \
  < template-postgresql.yaml | microk8s kubectl apply -f -

echo "Waiting for PostgreSQL to be ready..."
microk8s kubectl rollout status statefulset/camunda-postgresql -n camunda --timeout=3m
echo "PostgreSQL installed. Service: camunda-postgresql:5432"

echo "=================================================================="
echo "Ensuring PostgreSQL app users/databases exist with the current password"
echo "=================================================================="
# camunda-postgresql-init only runs against a fresh PGDATA volume, so a
# database added after this box's PVC was first initialized (or a $PASSWORD
# that changed across runs) never gets picked up on re-install. Self-heal it
# here: create anything missing (ignore "already exists"), then always
# re-sync each user's password to the current $PASSWORD.
# Each user's password is read inside the pod from the PG_PASSWORD_* env vars (from the
# camunda-credentials Secret) and handed to psql as a variable, so it never appears in a command
# line, here or in the pod. Only the variable's *name* is passed as an argument.
pg_as_postgres() {
  microk8s kubectl exec -i -n camunda camunda-postgresql-0 -- \
    bash -c 'psql -U postgres -v ON_ERROR_STOP=1 -v pw="${!1}" -f -' _ "$1"
}
for entry in "keycunda:keycunda:PG_PASSWORD_KEYCUNDA" "webmodeler:web-modeler:PG_PASSWORD_WEBMODELER" \
             "orchestration:orchestration:PG_PASSWORD_ORCHESTRATION" "identity:identity:PG_PASSWORD_IDENTITY"; do
  IFS=: read -r db_user db_name pw_var <<< "${entry}"
  if printf '%s\n' "CREATE USER \"${db_user}\" WITH PASSWORD :'pw';" | pg_as_postgres "${pw_var}" >/dev/null 2>&1; then
    echo "Role ${db_user} created"
  else
    echo "Role ${db_user} exists"
  fi
  if printf '%s\n' "CREATE DATABASE \"${db_name}\" OWNER \"${db_user}\";" | pg_as_postgres "${pw_var}" >/dev/null 2>&1; then
    echo "Database ${db_name} created"
  else
    echo "Database ${db_name} exists"
  fi
  printf '%s\n' "GRANT ALL PRIVILEGES ON DATABASE \"${db_name}\" TO \"${db_user}\";" | pg_as_postgres "${pw_var}"
  printf '%s\n' "ALTER USER \"${db_user}\" WITH PASSWORD :'pw';" | pg_as_postgres "${pw_var}"
done

echo "=================================================================="
echo "Building Keycunda from this working tree into the local registry"
echo "=================================================================="
# The registry addon lives here, not in 1-install-microk8s.sh, so boxes installed before it existed
# get it on their next run of this script. Enabling an already-enabled addon is a harmless no-op.
sudo microk8s enable registry
microk8s kubectl rollout status deployment/registry -n container-registry --timeout=5m
# No GHCR: ./build-keycunda.sh runs mvn + docker build and pushes to localhost:32000 (microk8s
# registry addon), printing the image name on stdout. Everything else it prints goes to stderr.
KEYCUNDA_IMAGE="$(./build-keycunda.sh)"
export KEYCUNDA_IMAGE
echo "Keycunda image          : ${KEYCUNDA_IMAGE}"

echo "=================================================================="
echo "Installing Keycunda (${KEYCUNDA_IMAGE}): RBAC, Deployment, Service and ingress"
echo "=================================================================="
# One manifest: the ServiceAccount/Role/RoleBinding for Secrets Management's "Apply to cluster",
# the Deployment + Service, and the Ingress objects (/auth plus the /keycunda/* aliases).
envsubst '${KEYCUNDA_IMAGE} ${CAMUNDA_DOMAIN} ${CAMUNDA_LINE} ${AUTHORIZATIONS_ENABLED} ${DEMO_NAME} ${DEMO_EMAIL}' \
  < template-keycunda.yaml | microk8s kubectl apply -f -

# The image tag changes whenever the Keycunda sources do (see build-keycunda.sh), so applying the
# manifest rolls the Deployment by itself; an unchanged tree keeps the running pod. Sessions and
# tokens live in Postgres, so nobody is logged out either way.
echo "Waiting for Keycunda to be ready..."
microk8s kubectl rollout status deployment/keycunda -n camunda --timeout=5m
echo "Keycunda installed. Service: keycunda.camunda:80/auth"

echo "=================================================================="
echo Uninstalling previous Camunda installation if present
echo "=================================================================="
# Only removes resources the Helm release itself owns - the "connector-secrets" Secret that
# Keycunda's Secrets Management page manages (secret/ClusterSecretsApplier.java) is created
# imperatively, outside this release, specifically so admin-added/removed connector secrets
# survive every reinstall. Never add a step here that deletes it directly.
helm uninstall camunda -n camunda 2>/dev/null || true

microk8s kubectl delete pvc camunda-connectors-custom -n camunda --ignore-not-found
microk8s kubectl delete pv  camunda-connectors-pv           --ignore-not-found

echo "=================================================================="
echo Generating Helm values from template
echo "=================================================================="
echo "Using Helm values template: ${CAMUNDA_VALUES_TEMPLATE}"
# Throwaway basic-auth password for Orchestration's initial user (unused with OIDC login).
ORCHESTRATION_INIT_PASSWORD="$(openssl rand -base64 24)"
export ORCHESTRATION_INIT_PASSWORD
envsubst '${CAMUNDA_DOMAIN} ${ZEEBE_DOMAIN} ${CAMUNDA_APP_VERSION} ${OLLAMA_ENABLED} ${OLLAMA_MODEL} ${OLLAMA_URL} ${GITLAB_URL} ${SWAGGER_ENABLED} ${AUTHORIZATIONS_ENABLED} ${DEMO_EMAIL} ${DEMO_NAME} ${ORCHESTRATION_INIT_PASSWORD}' \
  < "${CAMUNDA_VALUES_TEMPLATE}" > values-camunda.yaml

echo "=================================================================="
echo Creating host directories for Camunda volumes
echo "=================================================================="
mkdir -p ~/camunda-docs
mkdir -p ~/camunda-connectors

echo "=================================================================="
echo Creating PVs and PVCs for document storage and custom connectors
echo "=================================================================="
envsubst '${HOME}' \
  < template-volumes.yaml | microk8s kubectl apply -f -
echo "PVC camunda-docs-pvc created"
echo "PVC camunda-connectors-custom created"

echo ""
echo "=================================================================="
echo "Installing Camunda..."
echo "=================================================================="
helm install camunda camunda/camunda-platform \
  --version "${HELM_CHART_VERSION}" \
  --namespace camunda \
  -f values-camunda.yaml \
  --timeout 20m \
  --wait

echo "=================================================================="
echo Seeding Identity mapping rule for baseline demo user access
echo "=================================================================="
./seed-identity-mapping-rules.sh

if [[ "${CAMUNDA_LINE}" == "8.10" ]]; then
  echo "=================================================================="
  echo "Publishing the standard connector templates to the Hub Catalog"
  echo "=================================================================="
  ./publish-connector-templates.sh
fi

echo ""
echo "=================================================================="
echo "Camunda started successfully!"
echo ""
microk8s kubectl get pods -n camunda
echo "=================================================================="
echo ""
echo "============================================================"
echo "  Camunda installation complete!"
echo "============================================================"
echo ""
echo "  URL:      https://${CAMUNDA_DOMAIN}"
echo "  Auth:     https://${CAMUNDA_DOMAIN}/auth"
echo "  Keycunda: https://${CAMUNDA_DOMAIN}/keycunda"
echo "  Identity: https://${CAMUNDA_DOMAIN}/identity"
if [[ "${CAMUNDA_LINE}" == "8.10" ]]; then
  echo "  Hub:      https://${CAMUNDA_DOMAIN}/hub"
  echo "  Clusters: https://${CAMUNDA_DOMAIN}/hub/clusters"
  echo "  Admin:    https://${CAMUNDA_DOMAIN}/orchestration/admin"
else
  echo "  Modeler:  https://${CAMUNDA_DOMAIN}/modeler"
  echo "  Console:  https://${CAMUNDA_DOMAIN}/console"
fi
echo "  Operate:  https://${CAMUNDA_DOMAIN}/orchestration/operate"
echo "  Tasklist: https://${CAMUNDA_DOMAIN}/orchestration/tasklist"
echo "  Optimize: https://${CAMUNDA_DOMAIN}/optimize"
echo "  Swagger:  https://${CAMUNDA_DOMAIN}/orchestration/swagger"
echo "  Zeebe:    grpc://${ZEEBE_DOMAIN}:26500"
echo ""
echo "  Watch pod status with:"
echo "  microk8s kubectl get pods -n camunda -w"
echo ""
echo "  Name:              ${DEMO_NAME}"
echo "  Log in with email: ${DEMO_EMAIL}"
echo "  Password:          the one you entered in the wizard"
echo ""
echo "  Document storage : ~/camunda-docs"
echo "  Custom connectors: ~/camunda-connectors"
echo ""
echo "  c8ctl profile 'dev' created with a placeholder secret - create a matching"
echo "  'c8ctl' client (audience: orchestration-api) at"
echo "  https://${CAMUNDA_DOMAIN}/keycunda/clients, then update it with:"
echo "  c8 add profile dev --clientSecret=<real-secret> --baseUrl=https://${CAMUNDA_DOMAIN}/orchestration --clientId=c8ctl --audience=orchestration-api --oAuthUrl=https://${CAMUNDA_DOMAIN}/auth/oauth2/token"
echo ""
