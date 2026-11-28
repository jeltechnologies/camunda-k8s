# CLAUDE.md

Guidance for Claude Code when working in this repository.

## What this is

Bash + Kubernetes manifests that install a complete Camunda 8 platform (Orchestration/Zeebe,
Operate, Tasklist, Web Modeler, Optimize, Console, Identity, Connectors) onto a **single Ubuntu
box** running MicroK8s, fronted by nginx ingress with OIDC authentication provided by a small,
purpose-built identity provider on real path-based URLs.

Almost everything here is shell scripts and YAML templates — no build, no test suite, no CI for
those. **One deliberate exception:** `keycunda/` is real application source
code (Spring Boot, Maven build; built locally into the MicroK8s registry, no CI and no GHCR). It replaces Keycloak as the
platform's OIDC provider. See its own `README.md` for how to build/run/test it.

Target audience is demos, learning and experimenting — explicitly not production (see README).
Keycunda is explicitly **demo-grade**, not an enterprise-security Identity Provider: no MFA, no
audit logging, no key rotation, single in-memory JWT signing key regenerated on every restart. Do
not present it as a production-hardened component.

## Repository layout

| File | Role |
|---|---|
| `1-install-microk8s.sh` | Host prep: apt upgrade, Docker Engine (+ the `DOCKER-USER` iptables fix — see Architecture facts below), swapoff, MicroK8s 1.32, addons, kubectl config, Helm v4, then (last, after the cluster is up) Node.js LTS (via NodeSource's `setup_lts.x`, since Ubuntu's own packaged Node major is too old) + the `@camunda8/cli` c8ctl CLI + a clone of `camunda/skills` to `/opt/camunda-skills` (update with `git -C /opt/camunda-skills pull --ff-only`) symlinked into `~/.claude/skills` (and `/etc/skel`). Run once, then reboot. |
| `2-install-camunda-microk8s.sh` | The main orchestrator. Everything else is called from here. |
| `configure-env.sh` | Interactive wizard; **writes `install-env.sh`** (the generated config, without the password). |
| `password-lib.sh` | Sourced helpers (`obtain_password`, `read_cluster_password`) for the cluster password, which is never stored on disk. |
| `.env.example` | Documents the shape of `install-env.sh` with placeholder values — reference only, not consumed by any script. |
| `install-fix-hosts.sh` | Adds `/etc/hosts` entries (skipped when behind a reverse proxy). Needs root. |
| `create-certifcate.sh` | Self-signed TLS cert → `tls-secret-<domain>` k8s secret. (Filename typo is intentional//historic — do not "fix" it without updating callers.) |
| `template-*.yaml` | `envsubst` input templates — **the only YAML you should edit**. |
| `template-values-camunda-8.10.yaml` | 8.10-line (Helm chart 15.x) counterpart to `template-values-camunda-8.9.yaml` — see "Two Helm value templates, one per Camunda major line" below. |
| `keycunda/` | Spring Boot OIDC identity provider — source, Maven build, own README. |
| `build-keycunda.sh` | Builds Keycunda from the working tree (host `mvn package`, then `docker build` of `keycunda/Dockerfile`, a runtime-only image around the jar) and pushes it to the MicroK8s registry at `localhost:32000` (addon enabled by `2-install-camunda-microk8s.sh`, not script 1, so older boxes get it on their next run; `DEV_REGISTRY` overrides). Prints the image name on stdout, everything else on stderr. Options: `--test` (`mvn verify` first), `--deploy` (`kubectl set image` + rollout wait + log tail: the quick dev loop). Tag is `dev-<git sha>`, with a timestamp suffix when `keycunda/` has uncommitted changes. Keeps the last 3 images in local Docker. Called by the installer. |
| `seed-identity-mapping-rules.sh` | Idempotently grants every demo user (via Identity's "AllUsers" mapping rule) baseline Web Modeler/Console/Optimize/Orchestration access — see "Identity's own authorization store needs its own bootstrap, twice over" in Architecture facts below. |
| `grant-webmodeler-public-api-access.sh <client-id>` | Idempotently grants one admin-managed M2M client (created via keycunda's `/admin/clients`, not a fixed Camunda-component client) full CRUD access to Web Modeler's public API, via the same claim-matching mapping-rule mechanism as `seed-identity-mapping-rules.sh` — see the same "Identity's own authorization store..." note. |
| `publish-connector-templates.sh` | Install step (8.10 only): publishes the standard connector templates to Hub's Catalog as the first user. See Install flow step 11. |
| `tail-connector-logs.sh` | Convenience log tail for the connectors pod. |

## The templating model — most important thing to know

Generated files are **gitignored and overwritten on every install**. Never edit them:

```
template-values-camunda-8.9.yaml       (8.9/chart 14.x)  --envsubst-->  values-camunda.yaml  (gitignored)
template-values-camunda-8.10.yaml  (8.10/chart 15.x+) --envsubst-->  values-camunda.yaml  (gitignored)
template-elasticsearch.yaml                     --envsubst-->  piped straight to kubectl apply
template-postgresql.yaml                        --envsubst-->  piped straight to kubectl apply
template-keycunda.yaml  (RBAC + Deployment/Service + Ingresses)  --envsubst-->  piped straight to kubectl apply
template-volumes.yaml
configure-env.sh                                --writes-->    install-env.sh          (gitignored)
```

`values-camunda.yaml` is present in the working tree but ignored — treat it as build output when
diagnosing something, not as a file to change.

### Adding a new variable requires three edits

`envsubst` is called with an **explicit allow-list**; any `${VAR}` not in the list is passed
through literally into the manifest and will silently break the deploy. To add a variable:

1. `configure-env.sh` — add the `DEFAULT_*`, the `read -p` prompt (if user-facing), the
   "reuse previous values" branch at the top, **and** the `export` line in the `install-env.sh`
   heredoc at the bottom.
2. `2-install-camunda-microk8s.sh` — add `${VAR}` to the `envsubst '...'` allow-list for the
   template that consumes it.
3. The `template-*.yaml` itself.

Current allow-lists in `2-install-camunda-microk8s.sh`:
- elasticsearch: `${ES_VERSION}`
- postgresql: `${PG_VERSION}` (passwords come from `camunda-credentials` via `secretKeyRef`, never templated)
- keycunda: `${KEYCUNDA_IMAGE} ${CAMUNDA_DOMAIN} ${CAMUNDA_LINE} ${AUTHORIZATIONS_ENABLED} ${DEMO_NAME} ${DEMO_EMAIL}`
- volumes: `${HOME}`
- camunda values: `${CAMUNDA_DOMAIN} ${ZEEBE_DOMAIN} ${CAMUNDA_APP_VERSION} ${OLLAMA_ENABLED} ${OLLAMA_MODEL} ${OLLAMA_URL} ${GITLAB_URL} ${SWAGGER_ENABLED} ${AUTHORIZATIONS_ENABLED} ${DEMO_EMAIL} ${DEMO_NAME} ${ORCHESTRATION_INIT_PASSWORD}` —
  shared by whichever of `template-values-camunda-8.9.yaml` / `template-values-camunda-8.10.yaml` gets
  picked (see below), so a new variable needs step 3 done in both files if it's not version-specific.

### Two Helm value templates, one per Camunda major line

`template-values-camunda-8.9.yaml` targets the 8.9 chart line (Helm chart 14.x, the "legacy" wizard
option). `template-values-camunda-8.10.yaml` targets 8.10 (chart 15.x+, the current "stable").
`2-install-camunda-microk8s.sh` decides the line **once**, right after sourcing `install-env.sh`,
by comparing `HELM_CHART_VERSION`'s major version against 15 — **not** `CAMUNDA_APP_VERSION` —
since the chart's `values.yaml` schema is what the template actually has to match, and the two
version numbers aren't always in lockstep pre-GA. That one block sets `CAMUNDA_LINE`
(`8.9`/`8.10`), `CAMUNDA_LINE_DESCRIPTION` and `CAMUNDA_VALUES_TEMPLATE`, and every 8.10-only step
keys off `CAMUNDA_LINE` (today: creating the `camunda-hub-pusher` Secret). An 8.9 install
therefore never sees any of the 8.10 changes described below. Add any new version-specific step
the same way, not as another inline `HELM_CHART_VERSION` check.

`configure-env.sh`'s version menu has four choices: 1 latest alpha, 2 latest stable, 3 legacy,
4 manual. Legacy is the newest non-pre-release row of the
`Camunda ${LEGACY_CAMUNDA_MINOR} — Standard support until ...` section of the Helm version matrix
(`LEGACY_CAMUNDA_MINOR=8.9`, a constant next to the other version pins). It is pinned to 8.9 on
purpose, not "the previous minor", because only the 14.x line has its own values template. Once
8.11 ships, "previous minor" would mean 8.10, which uses the 8.10 template anyway. The chosen
Legacy exists only for **fresh** 8.9 installs: downgrading an existing 8.10 box is out of scope,
since reinstalls keep PostgreSQL data that 8.10 has already migrated. There is deliberately no
guard for this in the scripts. The chosen channel is stored as `VERSION_CHANNEL` (`alpha`/`stable`/`legacy`/`manual`) in `install-env.sh`.
This replaces the old numeric `VERSION_CHOICE`, which an older `install-env.sh` may still carry and
which the reuse block maps: `1`→alpha, `3`→manual, anything else→stable. Note that "latest alpha"
can be *older* than "latest stable" right after a GA. The parser takes the first pre-release row
across all supported minors, so today it offers 8.10.0-alpha5, which predates 8.10.2.

The 8.10 file is a **full copy** of the 8.9 one, not a diff/overlay: neither Helm values nor the
identity chart's `identity.configuration` mechanism support merging a partial override into a
nested list/map from a different source (confirmed the hard way — see below). Keep unrelated
changes mirrored between the two files by hand; diverge only where a chart/app version genuinely
requires it, and comment every such spot.

Known differences today, in `template-values-camunda-8.10.yaml` (plus one in keycunda):
- **Console is gone in 8.10 - Camunda Hub replaces both Console and Web Modeler** (one
  `camunda/hub` image, still the `web-modeler-restapi`/`websockets` workloads at `/modeler` and
  `/modeler-ws`). The 8.10 template therefore uses `camundaHub:` (top-level) and
  `global.identity.auth.camundaHub` instead of `webModeler:` / `global.identity.auth.webModeler`,
  and has no `console:` / `global.identity.auth.console` at all - chart 15.x ignores those, only
  printing deprecation warnings. Settings go directly under `camundaHub`, never under
  `camundaHub.webModeler`/`camundaHub.console` (chart fails the render). Hub's cluster pages
  (Console's old Clusters view, incl. per-cluster Connectors/inbound connector logs) live at
  `/modeler/clusters`. Hub only shows the components listed in its `camunda.hub.clusters`
  config. The 8.10 template therefore has **no hand-written `restapi.configuration` or
  `restapi.clusters`**: chart 15.x generates the full list itself (`default-cluster` with
  orchestration/connectors/operate/tasklist/admin/optimize, each with a readiness URL, plus a
  `management-cluster` for Identity). An earlier hand-written list here only had orchestration,
  which is why Connectors and its logs were missing from Hub. Our real Hub customizations
  (`username-claim: name`, `server.forward-headers-strategy: native`, mail from-address,
  `zeebe.client.maxMetadataSize`) live in `camundaHub.restapi.extraConfiguration`, which the
  chart Spring-imports on top of its generated `application.yaml`. **Keycunda's links** (`admin/portal.html`, `admin/fragments/nav.html`) switch on the `hub` model attribute
  (`GlobalModelAttributes`, from `keycunda.camunda-line` / env `CAMUNDA_LINE`, which the install
  script passes via `template-keycunda.yaml`; default 8.10). 8.10: a single "Hub" link at **`/hub`** (the 8.10 template's
  `camundaHub.contextPath`; WebSocket `/hub-ws`) - Hub covers Modeler, Clusters, Dashboard and Admin, so the other
  links are hidden. 8.9 shows the legacy set: Console `/console`, Dashboard `/modeler/dashboard`, Identity `/identity`,
  Modeler `/modeler`, Operate/Tasklist `/orchestration`, Optimize `/optimize`. The `web-modeler` OIDC client registers both `/modeler/login-callback` and `/hub/login-callback`. The fixed `console` OIDC client in `OidcClientsConfig` stays, since 8.9 installs still
  log in to the real Console with it.
- **Aligned with chart 15.x defaults**: the 8.10 template sets only values that differ from
  `helm show values camunda/camunda-platform --version 15.0.0`. It uses no unused keys (chart 15.x
  has no `global.identity.auth.orchestration/connectors` client keys - those clients are
  configured under `orchestration.security`/`connectors.security`) and no deprecated keys:
  - **Authorizations are a wizard question** (`AUTHORIZATIONS_ENABLED`, default `false`). In the 8.10
    template it is set via `orchestration.extraConfiguration` (`camunda.security.authorizations.enabled`),
    not the deprecated `orchestration.security.authorizations.enabled` Helm key. Cosmetic side
    effect: the chart copies only the deprecated Helm key into Hub's generated `default-cluster`, so
    Hub always reports authorizations as enabled and may show "grant authorizations in Admin" hints
    even when Orchestration has them off. The 8.9 template still uses the Helm key (three spots).
  - **Groups and role-based access (8.10 template)**: Keycunda has three fixed groups
    (`user/Groups.java`: `admins`, `developers`, `task-users`), assigned to users as checkboxes on the
    Users add/edit pages (all groups are pre-checked on the add page) (table `user_groups`, many-to-many; the default admin is always in `admins`) and
    stamped into every *user* token as a `groups` claim (a plain `ArrayList`, like the audience claim). The
    8.10 template sets `camunda.security.authentication.oidc.groups-claim: groups` and
    `camunda.security.initialization.authorizations` (ownerType `GROUP`) in `orchestration.extraConfiguration`
    (not the deprecated `orchestration.security.authentication.oidc.groupsClaim` /
    `initialization.authorizations` Helm keys): `admins` = default role `admin`; `developers` = Operate + Tasklist
    and any process/decision/resource; `task-users` = Tasklist and `agentic-workflow-orchestration` only
    (`CREATE_PROCESS_INSTANCE` + user-task permissions). Verified on the live cluster: rows appear in the
    orchestration DB `authorizations` table with owner type GROUP, even though the groups themselves are not
    in Orchestration's own store. Adding a group = `Groups.java` + the Helm authorizations. Users without any
    group get nothing once authorizations are enabled. **With authorizations disabled Keycunda hides the group
    UI** (Groups column and checkboxes; `keycunda.authorizations-enabled`, env `AUTHORIZATIONS_ENABLED` from
    `template-keycunda.yaml`) and leaves existing memberships untouched on edit; the `groups` claim is still emitted.
  - **Login clients (admin UI, only relevant with authorizations enabled)**: web apps outside the stack (for example the
    demo ticketing simulator, client ID e.g. `ticketing-simulator`) log users in through Keycunda and call Camunda with the
    *user's* token, so the user's groups decide what the app may do for them. They are managed at `/admin/login-clients`
    (alias `/keycunda/login-clients`, own Ingress in `template-keycunda.yaml`; nav link only when `authorizationsEnabled`;
    existing clients keep working when it is off) in table `oauth_login_clients` (`login/` package,
    `web/AdminLoginClientController`). Each is a **public PKCE authorization-code client** (no secret) with its own
    audience(s) (checkboxes like API clients, Orchestration pre-checked) and **redirect URI patterns**, one per line
    (`login/RedirectPatterns`): `https` only (`http` only on localhost), `*` matches any text, and in the host `*` is only
    allowed as the first label (`https://*.example.com/*`, never `https://*`). Spring's redirect check is exact-match, so
    `SecurityConfig` installs custom authorization-code and logout validators that consult the patterns, which
    `CompositeRegisteredClientRepository` carries in the client settings (`RedirectPatterns.SETTING`); the registered URIs
    are placeholders. Clients without patterns (fixed and API clients) keep exact matching. IDs are unique across fixed,
    API and login clients (checked in both controllers); a login client's ID can be renamed (checked the same way; a rename
    needs the app reconfigured and logs its users out). The old fixed `ticketing-simulator` client, its
    `SIMULATOR_*` variables and the allowed-domain policy are gone: create the client in the UI instead.
  - Deprecated orchestration keys that *were* migrated live in `orchestration.extraConfiguration`
    (`demo-overrides.yaml`): `autoconfigure-camunda-exporter: false`, plus the OIDC
    `redirect-uri` and Operate/Tasklist `redirectRootUrl`. Without them the chart derives all of
    these from `oidc.redirectUrl`'s default `http://localhost:8080`. Side effect, cosmetic only:
    Management Identity's "Orchestration" application entry shows root-url
    `http://localhost:8080`. In GENERIC mode Identity never registers clients with keycunda.
  - `global.compatibility.nginx.renderAnnotations: false`, with the annotations that shim used to
    inject declared explicitly on `global.ingress` and `orchestration.ingress.grpc`. The rendered
    Ingresses are byte-identical; nothing changes when chart 16 removes the shim.
  - Hub's Pusher (WebSocket) credentials come from the `camunda-hub-pusher` Secret, not the
    chart's deprecated per-render auto-generation. `2-install-camunda-microk8s.sh` creates it
    once with random `app-key`/`app-secret` values (same create-if-missing pattern as
    `keycunda-signing-key`), and never recreates it. The app key is sent to browsers, so it must
    not be `$PASSWORD`.
  - `orchestration.index.prefix` was dropped: it only affects Elasticsearch/OpenSearch secondary
    storage, and Orchestration uses RDBMS.
- **Local document store (8.10 only, so far)**: chart 15.x has no `global.documentStore.type.local`
  (only aws/gcp/azure/inmemory), so such a block is silently ignored and documents land in the
  in-memory store (`"storeId":"in-memory"` in the document references; lost on restart, nothing in
  `~/camunda-docs`). `template-values-camunda-8.10.yaml` therefore sets `orchestration.env`
  `DOCUMENT_STORE_LOCAL_CLASS=io.camunda.document.store.localstorage.LocalStorageDocumentStoreProvider`
  (class name read from `document-store-8.10.x.jar`) and `DOCUMENT_STORE_LOCAL_PATH=/camunda-docs`;
  the chart still renders `DOCUMENT_DEFAULT_STORE_ID=local` from `activeStoreId`. The 8.9 template
  still carries the old, ineffective `local:` block and was deliberately not touched. Verified
  working on the live cluster: `DOCUMENT_STORE_LOCAL_PATH` is the right property name.
- **Fixed**: `identity.env` carries six `IDENTITY_MAPPINGRULES_0_*` entries working around a
  startup crash in Identity 8.10.0-alpha4.2. Root cause (found by extracting and decompiling the
  running `identity.jar` — `BOOT-INF/classes/application.yaml`, and
  `io.camunda.identity.impl.oidc.initializer.OidcMappingRuleInitializer`/
  `MappingRuleInitializerService`/`AbstractOidcMappingRuleServiceImpl`): the jar's own bundled
  default config unconditionally defines one mapping rule ("OC Cluster Endpoint Access") granting
  the role "Web Modeler Public API - Cluster Ping" — a role that only actually gets created when
  Camunda Hub cluster-ping is enabled. The chart's `identity/configmap.yaml` template correctly
  omits that role when ping is disabled (our case — this is a single-box demo, no Hub
  connectivity) but never correspondingly clears the mapping rule referencing it, so Identity
  crash-loops on every startup with `appliedRoleNames.notFound` — not a race, reproduced
  identically across 7 consecutive restarts. All six `IDENTITY_MAPPINGRULES_0_*` fields must be
  set together (not just the broken `APPLIEDROLENAMES_0`): Spring Boot doesn't merge one field
  from an env var into the classpath YAML's entry at the same list index — once any field at that
  index comes from a higher-priority source, the *entire* element is sourced from there, so a
  partial override leaves the untouched fields null (confirmed — it turned
  `appliedRoleNames.notFound` into a second crash, `IllegalArgumentException: The given id must
  not be null`). The override points the rule at the existing "Orchestration" role instead of the
  missing one — deliberately the least-privileged choice, since it's Orchestration's own service
  account mapping to its own role, adding nothing beyond what that account already has via its
  direct M2M permission grant.
- **Fixed, two parts, and NOT 8.10-only — also hit on 8.9.14**: `orchestration.security
  .authentication.oidc` and `connectors` both crash-loop with a PKIX path-building failure fetching
  `${issuer}/.well-known/openid-configuration` over public HTTPS. On 8.10.0-alpha4.2 the call chain
  is `io.camunda.security.spring.oidc.ScopedJwtDecoderFactory`/`ScopedClientRegistrationFactory` →
  `PhysicalTenantHandlerFactory.build` (a new-in-8.10, multi-tenant/"topology" gateway class) and
  `io.camunda.client.impl.oauth.OAuthCredentialsProviderBuilder` for connectors — originally
  assumed 8.10-only because of that class name. **Disproven 2026-08-09**: 8.9.14 crash-loops
  identically, via a different, plain (no multi-tenancy) call chain —
  `io.camunda.authentication.config.WebSecurityConfig$OidcConfiguration
  .clientRegistrationRepository` → `ClientRegistrationFactory.createClientRegistration` → Spring's
  `ClientRegistrations.fromIssuerLocation` — so orchestration's OIDC client-registration bean has
  apparently always made this same outbound discovery call; 8.10 just adds a second call site
  alongside it, not a wholly new behavior. See the comment above `orchestration.security
  .authentication.oidc` in `template-values-camunda-8.10.yaml`, and the matching `global.tls
  .caBundle` comment in `template-values-camunda-8.9.yaml`, for the full traces. Two independent things
  are both required to fix it, in **both** value templates now:
  1. **Trust**: `global.tls.caBundle` (top of `global:` in both `template-values-camunda-8.9.yaml` and
     `template-values-camunda-8.10.yaml`) — the chart's own purpose-built mechanism for this, not a
     hand-rolled initContainer: reuses each component's own image (already ships `keytool`),
     rebuilds a combined truststore into an `emptyDir`, and wires `JAVA_TOOL_OPTIONS` — all
     automatic once `global.tls.caBundle.secret.existingSecret` is set, confirmed by reading
     `templates/orchestration/statefulset.yaml` / `templates/connectors/deployment.yaml` (both
     call the `caBundleInitContainer`/`caBundleJavaToolOptionsEnv`/`caBundleTruststoreVolumeMount`
     helpers unconditionally, gated only on this being non-empty). Points at the same
     `tls-secret-${CAMUNDA_DOMAIN}` secret `create-certifcate.sh` already creates and nginx-ingress
     already serves — no separate CA secret needed; `keytool` will import a self-signed leaf as a
     trusted entry fine, it doesn't require a proper `CA:true` basicConstraint.
  2. **Reachability**: fixing #1 alone traded "unable to find valid certification path" for
     "signature check failed" — a *different* self-signed cert, same CN, was actually being
     served. Root cause: `BEHIND_REVERSE_PROXY=true` means `$CAMUNDA_DOMAIN` resolves via real
     public DNS to an external reverse proxy in front of this box, so a pod's own outbound call to
     `https://$CAMUNDA_DOMAIN/auth/...` leaves the cluster, goes out to the internet, and comes
     back in through that external hop — which terminates TLS with its own cert rather than
     passing through to this box's nginx-ingress. Confirmed with `openssl s_client` from inside a
     pod: connecting to `$CAMUNDA_DOMAIN:443` served a different fingerprint than
     `tls-secret-$CAMUNDA_DOMAIN`; connecting directly to the node's own internal IP with the same
     SNI served the expected one (nginx-ingress-microk8s-controller listens on hostPort 80/443, so
     it's reachable via the node's IP). Fixed in `2-install-camunda-microk8s.sh`, right after the
     TLS certs are created: when `BEHIND_REVERSE_PROXY=true`, it overrides MicroK8s's CoreDNS
     `Corefile` with a `hosts { <node-internal-ip> $CAMUNDA_DOMAIN }` block (`fallthrough` for
     everything else) so in-cluster pods resolve the domain to this node instead of round-tripping
     out — landing on this box's own nginx-ingress and the cert `global.tls.caBundle` trusts. Full
     Corefile replace, not a surgical patch of the live ConfigMap (see the comment in the script
     for why that's an acceptable tradeoff here). Applies regardless of `HELM_CHART_VERSION` —
     confirmed necessary on both lines now, and pods reaching their own public domain without an
     unnecessary round trip through an external proxy is the correct topology either way. Verified
     end-to-end on the live cluster on 8.10: every pod in the `camunda` namespace reached `1/1
     Running`, 0 restarts. **8.9.14 with the now-added `global.tls.caBundle` block has not yet been
     re-verified end-to-end on the live cluster — do that on the next install run.**

## Install flow (`2-install-camunda-microk8s.sh`)

1. `./configure-env.sh` then `source ./install-env.sh`
2. Assert Helm major version ≥ 4 (hard exit otherwise)
3. `sudo ./install-fix-hosts.sh`
4. Add/update the `camunda` Helm repo
5. Create `nginx-ingress-tcp-microk8s-conf` ConfigMap in the **`ingress`** namespace mapping TCP
   `26500 → camunda/camunda-zeebe-gateway:26500` (this is how Zeebe gRPC gets exposed — there are
   no NodePorts anywhere)
6. Create `camunda` namespace, self-signed certs for `$CAMUNDA_DOMAIN` and `$ZEEBE_DOMAIN`
7. Create the `camunda-credentials` secret imperatively — all keys get the same `$PASSWORD`.
   Every template refers to it via `existingSecret`/`existingSecretKey`; no password is ever
   templated directly into the Helm values.
8. Apply Elasticsearch → PostgreSQL → enable the registry addon and build Keycunda (`./build-keycunda.sh`) and apply it, waiting on `rollout status`
   for each
9. `helm uninstall camunda || true`, delete the connectors PV/PVC, regenerate values, recreate
   host dirs + PVs, `helm install camunda camunda/camunda-platform --wait --timeout 20m`
10. `./seed-identity-mapping-rules.sh`
11. 8.10 line only: `./publish-connector-templates.sh` publishes the standard connector templates to Hub's Catalog by calling Keycunda's `/auth/admin/catalog/{plan,publish}` from inside the pod (`kubectl exec` + the image's BusyBox `wget` against `localhost:8080`, no port-forward, nothing exposed on the host), authenticating with HTTP Basic as the first user (`DEMO_EMAIL` + in-memory `$PASSWORD`, passed to curl on stdin). Keycunda's `SecurityConfig` has a separate, stateless, CSRF-free filter chain (`catalogBasicAuthSecurityFilterChain`, `@Order(2)`) with `httpBasic` that matches only `/admin/catalog/**` requests carrying a `Basic` Authorization header (ROLE_ADMIN); everything else, including the Catalog page in a browser, uses the default form-login chain (`CatalogBasicAuthTest`). It skips (with a hint) when the plan needs confirmation, and never fails the install.

Connector secrets are no longer applied by the install script at all — that's now entirely a
post-install, admin-triggered action via Keycunda's Secrets Management page (see the "Secrets
Management" architecture note below and the README's "Secrets" section). The one exception, 8.10
line only: the script re-derives the `camunda-secrets` Secret from `connector-secrets` (keys with
the `SECRET_` prefix stripped, delete-then-create) on every run. `camunda-secrets` backs
Orchestration's **file secret store** (`CAMUNDA_SECRETS_STORES_FILE_DEFAULT_PATH=/etc/camunda/secrets`,
mounted `optional: true` in `template-values-camunda-8.10.yaml`), which resolves FEEL
`=camunda.secrets.NAME` references. Without a declared store, every such reference fails with a
`SECRET_RESOLUTION_ERROR` incident ("No secret store is configured"). Keycunda's
`ClusterSecretsApplier.apply` writes the same mirror on every "Apply to cluster", so the two Secrets
never drift. It doesn't restart Orchestration: kubelet re-syncs the volume (no `subPath`, on
purpose) and `CAMUNDA_SECRETS_CACHE_TTL=1m` (the minimum) bounds staleness. The mirror is
un-prefixed because a file-store secret name is the file name verbatim; mounting
`connector-secrets` directly would have required `camunda.secrets.SECRET_NAME` in models.

Re-running is the supported upgrade path: only the Helm release is torn down. The Elasticsearch,
PostgreSQL and Keycunda Deployment and their PVCs/state are `apply`-ed in place, so
**data survives**. The connectors PV/PVC is deliberately deleted and recreated each run.

## Conventions to follow

- **`microk8s kubectl`, never bare `kubectl`.** Scripts must work in the same shell that ran
  `1-install-microk8s.sh` (the bare `kubectl` alias only exists after a new login shell).
- **Run from the repo root.** All paths are relative (`./install-env.sh`, `./create-certifcate.sh`).
- `set -euo pipefail` at the top of every script; `|| true` on the calls that are allowed to fail.
- Loud banner-style progress output (`echo ====...`) between phases — match the existing style.
- Waits are explicit `kubectl rollout status`/`kubectl wait` with a timeout, never bare `sleep`.
- Version pins live as constants at the top of `configure-env.sh`
  (`ES_VERSION`, `PG_VERSION`, `LEGACY_CAMUNDA_MINOR`) and as `DEFAULT_*` prompts for the Camunda Helm chart
  and app version. `KEYCUNDA_IMAGE` is **not** configured anywhere any more (not in the wizard, `install-env.sh` or
  `.env.example`): `2-install-camunda-microk8s.sh` sets it from `./build-keycunda.sh`, i.e. a build of the local working
  tree in the local registry. An old `install-env.sh` may still export a GHCR value; the installer overwrites it. README.md is
  user-facing and deliberately stays high-level (no versions table, no internals) — this file is
  where version pins and other implementation detail belong, not README.md.

## Architecture facts that are easy to get wrong

- **`1-install-microk8s.sh` installs Docker Engine purely as a demo convenience** (extra containers
  alongside the cluster — local registry, test tooling, ...), and that installation actively breaks
  MicroK8s pod networking unless worked around. Docker sets the **nftables-backend** `FORWARD` chain
  policy to `DROP` and only carves out exceptions for its own bridge networks (`DOCKER-USER`/
  `DOCKER-FORWARD`), while MicroK8s's kube-proxy and Calico write their ACCEPT rules into the
  separate **legacy** iptables backend — the kernel enforces both independently, so nft's `DROP`
  silently blackholes all pod-to-pod and pod-to-Service traffic even though `iptables-legacy -S
  FORWARD` looks completely healthy (routes, Services, Endpoints, CoreDNS config all correct).
  Symptom actually hit: every pod in `CrashLoopBackOff` with `UnknownHostException`/connection
  errors to other in-cluster Services (e.g. Identity failing to resolve `camunda-postgresql`) —
  confirmed by testing that a debug pod couldn't even reach another pod's raw IP directly, ruling out
  DNS/Service config and pointing at pod networking itself; `iptables-nft -S FORWARD` showed the
  DROP policy with only Docker's own chains attached, nothing from Calico/kube-proxy. Fix: an
  unconditional `iptables-nft -I DOCKER-USER -j ACCEPT` — `DOCKER-USER` is the chain Docker
  guarantees to always consult first and never flushes on its own restart, so this hands forwarding
  back to non-Docker (i.e. Kubernetes CNI) traffic without touching Docker's own container network
  isolation rules. That rule alone doesn't survive a reboot (Docker recreates `DOCKER-USER` empty on
  startup), so the script also installs and enables a `docker-user-forward-accept.service` systemd
  oneshot unit (`After=docker.service`/`Requires=docker.service`, so the chain already exists by the
  time it runs) that reapplies the same idempotent insert on every boot.
- **Two datastores, different jobs.** Orchestration uses the **RDBMS** secondary storage
  (`jdbc:postgresql://camunda-postgresql:5432/orchestration`, `exporters.rdbms.enabled: true`,
  `exporters.camunda.enabled: false`). Elasticsearch is there for **Optimize**. Don't assume the
  usual ES-backed Zeebe exporter setup.
- **One PostgreSQL, four databases**, all created by the init ConfigMap in
  `template-postgresql.yaml`: `keycunda` (user `keycunda`,
  matching the image name), `web-modeler` (user `webmodeler`), `orchestration` (user
  `orchestration`), and `identity` (user `identity` — Management Identity's own JPA store,
  needed only in GENERIC OIDC mode; see the note under `identity.externalDatabase` in
  `template-values-camunda-8.9.yaml`). Adding a database means editing that init script — it only
  runs on a **fresh** PG data volume, so an existing install needs manual SQL.
- **keycunda replaced Keycloak, and runs in the `camunda` namespace**
  alongside the rest of the platform, as a plain `kubectl apply`-ed Deployment/Service (not part
  of the Helm release — `helm uninstall camunda` never touches it). It was originally split into
  its own `jeltechnologies` namespace to model "external component this stack depends on", but
  that bought cross-namespace DNS footguns (a component reaching it internally has to remember the
  `.jeltechnologies` suffix everywhere) for no real benefit in a single-box demo, and it caused a
  real bug: Web Modeler's backend fetching JWKS over cluster DNS threw `UnknownHostException`.
  Co-locating it in `camunda` means the short Service name (`keycunda`)
  resolves correctly everywhere, it reads client secrets straight from `camunda-credentials`
  (including its own Postgres password, key `keycunda-postgresql-password`) instead of a
  duplicate `keycunda-credentials` Secret, and its Ingress reuses the same
  `tls-secret-${CAMUNDA_DOMAIN}` instead of a second copy of the cert.

  It runs as a single replica now (`template-keycunda.yaml`, `replicas: 1`)
  — the multi-replica setup was for testing future multi-node deployments, not a current need.
  The JDBC-backed session/token store described below still matters even at replicas: 1: it's what
  makes a pod restart (redeploy, node reschedule) not silently log everyone out, since sessions
  and tokens survive in Postgres rather than in-process memory.

  It has no volume of its own — all state is either in Postgres or in the
  `keycunda-signing-key` Secret, specifically so it can run multiple replicas and
  survive restarts without logging everyone out:
  - **Users** live in the `keycunda` Postgres database (`users` table).
    **Email is the unique login identifier; `name` is free text and not unique.** Users log in
    with email + password. The `preferred_username` claim carries the email (Camunda's own RBAC
    keys off this — see `orchestration.security.initialization` in
    `template-values-camunda-8.9.yaml`); a separate `name` claim carries the free-text display name,
    looked up fresh per token so admin-screen edits show up without a new login.
  - **HTTP sessions** and **issued tokens** (auth codes, access/refresh tokens) are also in that
    same database via `spring-session-jdbc` and `JdbcOAuth2AuthorizationService` — not the
    in-memory defaults — so a request doesn't need to land on the same pod that handled the
    previous one in the flow.
  - **The RSA JWT signing key** comes from the `keycunda-signing-key` Secret
    (`KEYCUNDA_JWT_SIGNING_KEY_PEM`), generated once by `2-install-camunda-microk8s.sh` (idempotent —
    it checks whether the secret already exists before generating) rather than freshly per pod
    startup. Every replica must sign/validate with the *same* key, and a restart must not rotate
    it, or outstanding tokens stop validating. Local dev without that env var falls back to a
    fresh ephemeral key, which is fine for exactly one instance.
  - The JDBC schema for issued tokens is `oauth2-authorization-schema-postgresql.sql`, adapted by
    hand from the schema shipped inside `spring-security-oauth2-authorization-server` (its
    `blob`/`timestamp` columns don't work on Postgres — see the comment in that file — and
    `TIMESTAMP WITH TIME ZONE` was used instead of Postgres's `timestamptz` shorthand so the same
    file also works against H2 in tests).

  Camunda is configured with `global.identity.auth.type: "GENERIC"` (see the comment block at the
  top of that section in
  `template-values-camunda-8.9.yaml`) — a documented, supported Camunda 8.8+ mode for connecting to any
  standards-compliant external OIDC provider instead of the chart's bundled Keycloak. Camunda's own
  `identity` component still manages authorization/roles in its own DB; only *authentication*
  moved. The OAuth2 client set (`camunda-identity`, `orchestration`, `connectors`, `optimize`,
  `web-modeler`, `console`) is fixed in `keycunda/.../OidcClientsConfig.java`
  — adding a new Camunda component means a code change there **and** a matching block in
  `template-values-camunda-8.9.yaml`, cross-checked against `helm show values camunda/camunda-platform
  --version <HELM_CHART_VERSION>` since field names have moved between chart versions (e.g.
  `orchestration.security.authentication.oidc.issuer`, not `issuerUrl`). **Connectors is its own
  client, not a reuse of `orchestration`'s** — `helm template` was needed to find this, since
  neither the docs nor the values.yaml comments call it out: Identity's rendered
  `camunda-connectors-configuration` ConfigMap hardcodes `client-id: "connectors"`. **M2M clients
  accept both `client_secret_basic` and `client_secret_post`** in `OidcClientsConfig.java` —
  Camunda's Java client SDK sends credentials in the token request body, not an `Authorization`
  header; confirmed by testing both directly against `/oauth2/token` when Connectors' M2M auth
  kept failing with 401 despite the secret value being verified correct.
  **That fixed set is separate from user-managed "Clients"** — client-credentials-only OAuth2
  clients an admin creates/deletes at `/admin/clients` (`keycunda/.../client/`
  and `web/AdminClientController.java`), stored in the `oauth_clients` table, for external
  automation talking to Camunda's APIs — the equivalent of what Camunda's own Console calls
  "Clients" from 8.9 onward (formerly "M2M"). `CompositeRegisteredClientRepository` is the actual
  `RegisteredClientRepository` bean; it checks the fixed set first (renamed to the
  `fixedRegisteredClientRepository` bean in `OidcClientsConfig`) and falls through to the database
  for anything else, so a user-managed client can never shadow a fixed one, and
  `AdminClientController` separately rejects the fixed clients' IDs at creation time so one can't
  be created un-reachable. This app only issues the client's token; granting it roles/permissions
  is done in Camunda Identity, same as for human users.

  Each such client has its own `audience` column, editable at `/admin/clients/{id}/edit`, which
  `AuthorizationServerConfig.dynamicClientAudiences` stamps into that client's tokens as `aud` —
  without it, a client created here only ever gets its own client ID as audience, and every
  resource server (Orchestration's REST API included) rejects the token as wrong-audience. Set it
  to `orchestration-api` for a client that needs to call Orchestration, matching what the fixed
  `orchestration`/`connectors` clients get from `keycunda.clients.orchestration.audience`.
  Also unlike user passwords, a client's plaintext secret **is** stored in the clear (the `secret`
  column, alongside `secret_hash`), populated on creation and on every secret change, and shown
  indefinitely on the "API clients" edit page (renamed from "Clients" — see `nav.html`) for as long
  as the client exists — there used to be a one-time-reveal design (an "I've copied this" button
  nulling the column via `ClientRepository.clearSecret`), but that traded away the ability to look
  a secret back up for a security benefit not worth the friction in a demo-grade app, so it was
  dropped in favor of always-visible. **The secret field is a plain editable text input on both
  the add and edit pages** — an admin can type their own value or click "Generate new" (which fills
  the field client-side via `c8ctl-config.js`'s `generateSecret()`, matching
  `AdminClientController.generateSecret()`'s 43-char base64url shape; nothing is persisted until the
  form is submitted). There is **no** separate `regenerate-secret` endpoint anymore — the edit form
  itself now carries the `secret` param, and `AdminClientController.edit` persists it (via
  `ClientRepository.updateSecret`, replacing `secret` + `secret_hash`, invalidating the old value)
  only when it's non-blank and actually differs from the stored value, so a submit that leaves the
  pre-filled field untouched keeps the current secret. `AdminClientController.SECRET_PATTERN`
  (`\S{12,512}`, mirrored as the HTML `pattern` attribute) rejects whitespace and too-short values
  on both add and edit — never trust the client-side check alone. The **add** page (`add-client.html`) has no separate "name" field
  at all — `AdminClientController.newClientForm` pre-fills a randomly generated Client ID
  (`client-XXXXXXXX`) into the one identifier field on page load, editable before submit, and the
  client's `name` column is always set equal to its `clientId` on creation (`AdminClientController
  .add`); the **edit** page still has a separate, independently-editable name field, which is a
  deliberate asymmetry — it's the field to use if you want a friendlier display name later without
  touching the immutable client ID. All known audiences are pre-checked by default on the add page
  (unchecking the ones a client doesn't need is one click; the old design pre-checked only
  Orchestration's). **The known list follows `keycunda.camunda-line`** (`AdminClientController.knownAudiences`): on 8.10 (default) it is Camunda Identity, Orchestration, Optimize, "Camunda Hub API" (`web-modeler-public-api`) and "Camunda Hub (internal API)" (`web-modeler-api`) - Console is gone (the 8.10 chart has no Console client or `console-api` audience), and the two Web Modeler audiences keep their names but are Hub's APIs; on 8.9 the old list (Web Modeler client/public API + Console) is unchanged. Covered by `AdminClientAudiences810Test`/`AdminClientAudiences89Test`. The add page's secret field is pre-filled by `newClientForm` with a
  `generateSecret()` value (so it's copyable before the client exists), but is editable and, unlike
  before, is just a normal `<input name="secret">` — whatever's in it at submit time is what gets
  persisted. Submitting takes the admin back to the **list** page, not
  the edit page as it used to: since the secret was already visible pre-submit, and stays visible
  indefinitely on the edit page afterward per the always-visible design above, there's no longer a
  reason to detour through the edit page right after creation.
- **Identity's own authorization store needs its own bootstrap, twice over.** `global.identity
  .auth.identity.initialClaimName`/`initialClaimValue` in `template-values-camunda-8.9.yaml` (set to
  `preferred_username`/`${DEMO_EMAIL}`) is what makes Management Identity create a "Default"
  mapping rule for the one seeded admin — without it, Identity's own `mapping_rules` table stays
  empty forever (its default `initialClaimName` is `"oid"`, a Microsoft Entra claim our tokens
  never carry), and *no* user has *any* role there, which Web Modeler's `identity.base-url` check
  surfaces as "Access denied to organization ..." / "Could not fetch your shared resources" in the
  UI — found by decoding the actual claims Identity has to work with and cross-checking against
  the chart's own commented generic-OIDC example. That bootstrap only covers the one admin,
  though: Identity has no "match everyone" mapping-rule operator (only `EQUALS`/`CONTAINS` on a
  specific claim+value), so `seed-identity-mapping-rules.sh` separately creates an "AllUsers" rule
  keyed on `demo_user=true` — a claim `AuthorizationServerConfig`'s token customizer stamps on
  every human login specifically so this rule has something constant to match — granting baseline
  Web Modeler/Console/Optimize/Orchestration roles to any user, not just the bootstrap admin. Runs
  after `helm install` in `2-install-camunda-microk8s.sh`; idempotent, safe to re-run.

  **Same gap, but for M2M clients.** Identity's "Applications" concept only covers the fixed,
  Helm-configured client set (`camunda-identity`, `orchestration`, `connectors`, `optimize`,
  `web-modeler`, `console`) — it has no awareness of clients created via
  keycunda's own `/admin/clients` (see the `client` package and
  `CompositeRegisteredClientRepository`), so such a client can never be found or granted a role
  through Identity's own console UI. The fix is the same claim-matching mapping-rule mechanism as
  above: `grant-webmodeler-public-api-access.sh <client-id>` creates a "Web Modeler Public API"
  role (CRUD permissions on the `web-modeler-public-api` audience — the actual external REST API,
  not `web-modeler-api`, which is only the internal one the Web Modeler SPA itself uses and has no
  CRUD-level permissions defined at all) and a mapping rule keyed on `preferred_username` equal to
  the client ID, since `AuthorizationServerConfig`'s token customizer stamps that claim on M2M
  tokens too (client ID standing in for the human email). Also requires that client's own
  `audience` (set via `/admin/clients`) to include `web-modeler-public-api`, or its tokens won't
  carry the right `aud` and Web Modeler rejects them regardless of this grant — found by querying
  Identity's own Postgres `permissions`/`roles_permissions` tables directly, since there's no UI
  for a client Identity doesn't know about.
  **Automated:** `identity/HubApiAccessGrantor` runs the same SQL (role, permissions, per-client
  `<clientId>-m2m` mapping rule) against Identity's own database whenever a client is created or
  edited with the `web-modeler-public-api` audience, revokes the mapping rule when the audience is
  removed or the client deleted, and `HubApiAccessReconciler` grants all existing clients at startup.
  It connects with `keycunda.identity-datasource.*` (env `IDENTITY_DATASOURCE_URL`/`_USERNAME`/`_PASSWORD`,
  wired in `template-keycunda.yaml` from the `identity-postgresql-password` secret key); with no URL it
  does nothing. A failure never blocks the save: the admin page shows a warning pointing at the script.
  The script stays as the manual fallback.
- **The identity provider's brand is "Keycunda" (previously "Caddy" during an earlier iteration,
  before that a plain "Demo Identity Provider") — this time the underlying project was renamed to
  match, not just the UI text.** Directory (`keycunda/`), Maven artifact/groupId's trailing package
  segment (`com.jeltechnologies.keycunda`), Java class names (`KeycundaApplication`,
  `KeycundaProperties`, ...), Docker image name, Postgres database/user, Kubernetes
  Service/Deployment/ServiceAccount/Role/RoleBinding names, the signing-key Secret
  (`keycunda-signing-key`) and the `camunda-credentials` key `keycunda-postgresql-password` all
  say "keycunda" consistently now — see git history for the earlier Caddy-branding-only commit if
  you need to understand what changed between that pass and this one. **One thing deliberately did
  not change:** the OIDC endpoints still live at `/auth` — that's Camunda's own convention for
  this role, not Keycunda's brand name, so it stays regardless of what the app itself is called.
  `/auth` itself is meant to be login/OIDC only now, though — every human-facing admin page
  (portal, Users, Clients, Secrets) is reached through a friendly `/keycunda`/`/keycunda/users`/
  `/keycunda/clients`/`/keycunda/secrets` alias instead, each its own nginx Ingress object in
  `template-keycunda.yaml` (`rewrite-target` is per-Ingress-object, so one alias path needs
  one object) rewriting server-side to `/auth/admin...` before the request reaches the app — the
  app itself has no idea any of these aliases exist, it only ever sees `/auth/admin/...`.
  `admin/fragments/nav.html` links Users/Clients/Secrets via these plain `/keycunda/*` paths
  (not `th:href="@{...}"`, which would resolve against the app's own `/auth` context-path and
  defeat the point). This only covers entry-point navigation, not every internal hop: the
  add/edit/delete forms and controller redirects on those pages still round-trip through
  `/auth/admin/...` under the hood (same as Secrets already did before Users/Clients got the same
  treatment), so the address bar does flip to `/auth/...` once you submit a form rather than just
  click a nav link.
  **User-visible name vs. technical name.** "Keycunda" is the technical name only (code, image,
  paths, k8s objects, this file). Everything a user sees is branded **"Camunda Demo - External
  Identity Provider"**: the `<title>` of every template (login + all `admin/*.html`), the
  top-bar app name and logo alt text (`admin/fragments/nav.html`, `login.html`), the app-switcher
  entry, and the landing page disclaimer in `admin/portal.html` ("This is the Camunda Demo - External
  Identity Provider. ..."; the support paragraph says "This demo identity provider" / "it"
  rather than "Keycunda"). Don't reintroduce "Keycunda" or a plain "Camunda" title in UI text. The
  Camunda logo (`c-logo.png`) and `favicon.ico` are gone: the logo and favicon are now the
  Bootstrap Icons "people" icon, `static/images/people.svg` (fill hard-coded to `#161616`, since an
  `<img>` can't inherit `currentColor`), referenced from the top bar and from each template's
  `<link rel="icon" type="image/svg+xml">` (served via the `/images/**` permitAll rule;
  `SecurityConfig` still lists `/favicon.ico` harmlessly). The login page's "Welcome to Camunda"
  heading was left as is.

  The portal is organized into two areas: **Identity Management** (Users, Clients) and **Secrets
  Management** (the connectors Kubernetes Secret, described next) — deliberately not framed as an
  open-ended "Cluster Management" category anymore, since the portal shouldn't imply more
  functions are coming before they actually exist.
- **Secrets Management (`secret/`, `web/AdminSecretController.java`, `secrets.html`) treats
  Kubernetes itself as the source of truth for reads - there is no database table for it, and no
  HTTP session cache either.** The list page fetches the live connectors Secret fresh via
  `ClusterSecretsApplier.fetch` on every single load, full stop - reloading the page is the only way
  to be sure you're looking at what's actually in the cluster. An earlier version staged edits in a
  `@SessionScope` bean (`SecretsWorkingCopy`, since deleted) seeded once per browser session and
  only pushed back on an explicit "Apply to cluster" click. That cache went stale in a way that cost
  real debugging time: a Keycunda upgrade changed which Secret name is managed (see
  `SecretYamlCodec.DEFAULT_SECRET_NAME` below), and an admin's already-open browser session kept
  showing the old Secret's contents indefinitely, because nothing ever forced a re-fetch once a
  session had loaded once.

  A second version of this feature (briefly) went to the opposite extreme - every add/edit/delete/
  import applied to Kubernetes and restarted the connectors pod immediately, with no staging at
  all - correct, but a poor fit for actually editing several secrets in a row (a restart-and-wait
  per keystroke). **The current design keeps reads always-live but moves staging out of the server
  entirely, into the browser**: `secrets.html` bootstraps a plain JS object from the page's initial
  live snapshot (via Thymeleaf JavaScript inlining - `th:inline="javascript"`, `secretsMap` model
  attribute), and add/edit/delete/import all mutate that in-memory JS object and re-render the
  table client-side - no server round trip, no restart, nothing written anywhere. "Delete all"
  clears the whole in-browser object at once (after a confirm dialog) - the fast path for starting
  over from a clean slate, e.g. immediately followed by importing a fresh file. Import
  (`POST /admin/secrets/import` / `import-text`) is now a parse-only JSON API: it decodes the
  uploaded/pasted YAML or .env content and hands the entries straight back to the browser to merge,
  it never touches Kubernetes. The **only** endpoint that writes anything is
  `POST /admin/secrets/apply-to-cluster`, which takes the browser's *entire* current working set as
  a JSON body (not an incremental diff) and submits it wholesale through the same background-job/
  status-page mechanism described below. Reloading the list page afterward re-fetches live from
  Kubernetes again, so staleness can never survive longer than the current, unsaved browser tab -
  closing the tab without clicking "Apply to cluster" simply discards the edits, same as closing a
  spreadsheet without saving. Values are **not** encrypted anywhere - they sit in the cluster
  exactly as any `kubectl create secret` would leave them (base64 in etcd, no extra layer). This was
  a deliberate choice, not an oversight: an earlier version of this feature stored secrets encrypted
  (AES-GCM) in this app's own Postgres database with Kubernetes as a derived export target, but
  that's needless complexity for what CLAUDE.md already frames as a demo/learning tool, not an
  enterprise secrets manager. The `.env` import parser (`SecretEnvCodec`) is deliberately non-standard: any line that
  isn't itself a new `KEY=` assignment is treated as a continuation of the previous key's value
  (newline preserved), so a multi-line, unquoted value - e.g. a GCP service-account JSON key pasted
  straight after `KEY=` - round-trips correctly. This is not strict dotenv syntax and should not be
  "fixed" into it. Import always upserts by key into the browser's current working set; nothing
  already present is ever removed by an import just because it's absent from the imported file.
  **The managed Secret's name (`SecretYamlCodec.DEFAULT_SECRET_NAME`) is `"connector-secrets"`, not
  `"camunda-connector-secrets"`** - found the hard way after an install where the old
  `update-connector-secrets.sh` script (see below) had already wired the connectors Deployment's
  `envFrom` to a Secret named `connector-secrets` on a previous run, but a since-fixed version of
  this constant defaulted to `camunda-connector-secrets` instead, so the admin UI silently created
  and edited a *different*, disconnected Secret that the connectors pod never read from - values
  added through the page never reached the pod, with no error anywhere to suggest why. Whatever
  this constant is set to must match the name the real Deployment's `envFrom` needs; if you ever
  need to confirm which Secret name is actually live, `kubectl get deployment camunda-connectors -n
  camunda -o jsonpath='{.spec.template.spec.containers[0].envFrom}'` is the ground truth, not
  a recollection of which script or UI was used last.
- **Every secret key added through the Secrets page gets a `SECRET_` prefix automatically if it
  doesn't already have one - not a Keycunda convention, a Camunda requirement.** Camunda's
  self-managed connector-runtime (`EnvironmentSecretProvider`) only resolves an environment-
  variable-backed secret whose name carries this exact prefix - it's a security hardening added in
  8.9 so an arbitrary container env var (`PATH`, `JAVA_HOME`, ...) can't accidentally be exposed as
  a connector secret. Found the hard way: a connector kept reporting `Secret with name
  'INBOUND_MAIL_IMAP_PORT' is not available` even though that exact env var, with the right value,
  was confirmed present in the connectors container - the connector logs themselves eventually
  showed `EnvironmentSecretProvider` explicitly rejecting it and naming the fix ("Rename it to
  'SECRET_INBOUND_MAIL_IMAP_PORT'"). Camunda SaaS has no equivalent requirement, since SaaS never
  exposes secrets as raw container env vars at all - they go through Console's own managed Secrets
  store instead, a different backend entirely. `secrets.html` uppercases the typed key
  (Kubernetes/shell convention) then applies `ensurePrefixed()`/`KEY_PREFIX` (mirrored server-side
  as `AdminSecretController.SELF_MANAGED_SECRET_PREFIX`, used only for the SaaS export below) on
  add, edit (renaming a key), and import (file or pasted), so an admin never has to know/remember
  either convention. **The `SECRET_` prefix is treated purely as an internal storage detail and is
  never shown in the UI** — `displayKey()` strips it back off for the key column, the edit field,
  and every confirm/error message, and everything the user types is taken as the un-prefixed form
  and run back through `ensurePrefixed()` before it's stored in the JS working set. This matches how
  a BPMN's `{{secrets.NAME}}` reference is written (no prefix). There used to be a `notePrefixAdded()`
  info modal fired every time a key got prefixed; it's gone, since the prefix the user would never
  otherwise see is no longer surfaced at all. A static note under the table still explains the
  prefix exists, for anyone exporting or debugging the raw Secret. **Row editing**: the Value column shows a
  `<details>` "View" disclosure plus an "Edit" link (the last column only has "Delete"). Edit turns that row's key
  *and* value into inputs with Save/Cancel (`editingKey`); Save goes through `renameKey()`, which
  applies the same validation as Add (key pattern, uppercase, `ensurePrefixed`, uniqueness) and
  moves the value to the new key. **"View / edit all"** (button in the panel header, `#view-all` /
  `allShown`) makes every row editable at once: no per-row buttons, value edits go into the
  working set on each keystroke, a key rename is committed on `change` (blur) and reverts the field
  with an error banner if invalid or taken. Rows aren't re-sorted during a rename in that mode, so
  focus isn't lost (`row.dataset.key` tracks the current key). `renderTable()` re-applies
  `allShown` after each mutation. Nothing reaches the cluster until "Apply to cluster".

  **The Export panel's "Camunda Self Managed"/"Camunda Software as a Service (Saas)" target
  selector exists because of this same asymmetry.** Self Managed exports keys as-is
  (`SECRET_`-prefixed, ready to feed back into this same stack); SaaS strips that prefix back off
  (`AdminSecretController.stripPrefixForSaas`) before generating the `.yaml`/`.env`, since pasting
  a `SECRET_`-prefixed name into SaaS Console's Secrets screen would just create a secret Console
  itself never needed prefixed - the process's `{{secrets.NAME}}` reference is what actually has to
  match Console's secret name there. One shared radio group (not a `<select>` per format) steers
  both download buttons via `th:formaction`-style JS wiring (`exportSecrets` reads whichever radio
  is checked), rather than duplicating the choice per button.

  **Export is POSTed the browser's current in-memory working set, not a fresh Kubernetes fetch -**
  `exportYaml`/`exportEnv` take `@RequestBody Map<String, String>` instead of calling
  `ClusterSecretsApplier.fetch`, so a download reflects exactly what's shown on screen, including
  unapplied edits, the same "what you see is what you get" principle "Apply to cluster" already
  followed. Since a JS `fetch()` POST can't trigger a native browser download the way a `<form
  method="get">` navigation could, `secrets.html`'s `downloadTextAsFile` builds a `Blob` from the
  response text and clicks a throwaway `<a download>` element instead - the actual YAML/`.env`
  serialization still happens server-side, reusing `SecretYamlCodec`'s SnakeYAML-based escaping
  (correct for values with quotes/colons/newlines) rather than a hand-rolled JS equivalent that
  would risk getting that escaping subtly wrong.
- **"Apply to cluster" (`secret/ClusterSecretsApplier.java`) talks to the Kubernetes API directly
  via the fabric8 `kubernetes-client` Java library, not by shelling out to a script from inside the
  pod.** An earlier iteration of this feature was a plain bash script
  (`update-connector-secrets.sh`, since removed - it needed `microk8s kubectl` and a host shell
  context, neither of which exist inside the Keycunda container, so reusing it as-is was never
  actually possible) run manually as an install step; `ClusterSecretsApplier` is a from-scratch
  reimplementation of the same delete/create-Secret, patch-Deployment-envFrom, restart,
  wait-for-rollout steps, triggered from the admin UI instead of a separate manual script run.
  **`applySecret` explicitly deletes the Secret before creating it fresh, rather than an
  upsert-style `createOrReplace`** - this was the documented intent from the start (see "same
  delete/create-Secret ... steps" just above) but the code actually called `createOrReplace` until
  this was tightened up, leaving an unverified assumption that a replace would implicitly drop any
  key no longer in the submitted set. An explicit delete removes any doubt: whatever's submitted -
  including an empty set, via "Delete all" then "Apply to cluster" - is exactly what the Secret
  contains afterward, never a leftover key from a prior apply or from something created outside
  this app entirely (e.g. a stray manual `kubectl create secret`). Deleting a Secret that doesn't
  exist yet is a harmless no-op. After writing the Secret, `apply()` re-fetches it and compares against what was submitted before
  doing anything else, throwing if they don't match - the explicit "verify it actually loaded"
  step this feature was built around, not just a write-and-hope. Needs its own RBAC: a
  `keycunda` ServiceAccount (referenced via `serviceAccountName` in
  `template-keycunda.yaml`) bound to a Role granting
  get/list/create/update/delete on `secrets` and get/list/patch on `deployments` - no `pods`
  access needed at all (see the rollout-restart fix just below for why) - all namespaced to
  `camunda`, defined in `template-keycunda.yaml` and applied by
  `2-install-camunda-microk8s.sh` in the same manifest, listed ahead of the Deployment. Unlike the old script's
  unconditional JSON-patch append (which would have added a duplicate `envFrom` entry on every
  re-run), `ClusterSecretsApplier` checks whether the Deployment's first container already
  references the target Secret name before patching, so repeated applies stay idempotent. The
  connectors Deployment is found by a case-insensitive name match containing "connector", not a
  hardcoded name.

  **The restart itself is a `kubectl rollout restart`-equivalent (fabric8's
  `.rolling().restart()`, patching `spec.template.metadata.annotations["kubectl.kubernetes.io/
  restartedAt"]`) - not a direct pod delete, which is what this originally did and which had a
  real, reported bug in it.** Deleting the connectors pod directly never touches the Deployment's
  `spec.template` at all, so `metadata.generation` never changes either - from the Deployment
  controller's point of view, nothing "rolled out", it just reactively recreated a pod the
  ReplicaSet noticed was missing. That mattered because the post-apply wait
  (`ClusterSecretsApplier.isFullyRolledOut`) needs something reliable to wait *for*: fabric8's own
  built-in `waitUntilReady()`/`isDeploymentReady()` only compares desired vs. available replica
  counts, and never looks at `status.observedGeneration` - so right after deleting the pod, the
  Deployment's status could still transiently report the *old* (already-ready) counts for a
  moment, and the wait would return almost instantly, before the new pod had actually started.
  Symptom actually hit in practice: an admin added a secret value, "Apply to cluster" reported
  success suspiciously fast, and the connector still couldn't see the new value - the pod was
  never really replaced in time. Fixed by (a) triggering a real rollout-restart, which does bump
  `metadata.generation`, and (b) replacing the wait with a hand-rolled poll
  (`ClusterSecretsApplier.isFullyRolledOut`, unit-tested directly since the in-JVM CRUD mock
  server used by `ClusterSecretsApplierTest` has no real controller to advance
  `status.observedGeneration` on its own) that requires `status.observedGeneration` to have
  caught up to the generation produced by *this specific* restart, in addition to the replica
  counts fabric8's own check already looks at.

  **This imperative `envFrom` patch is not by itself durable across a reinstall, and that gap was
  a second real bug behind connector secrets silently not reaching the pod.** `2-install-camunda-
  microk8s.sh`'s supported reinstall path is `helm uninstall camunda` followed by a fresh
  `helm install` on every run (see "Install flow" above) - that recreates the connectors Deployment
  from the Helm chart's rendered values with no memory of any prior `kubectl`-level patch, so the
  `envFrom` reference `ClusterSecretsApplier` had added disappeared on every reinstall, silently,
  with no error anywhere. Fixed by also declaring the same reference directly in
  `template-values-camunda-8.9.yaml`'s `connectors.envFrom` (the chart supports it natively), marked
  `optional: true` so a fresh install - before this Secret has ever been created via the Secrets
  Management page - doesn't leave the connectors pod stuck in `ContainerCreating`. Both halves
  matter for different reasons: the Helm value makes the reference survive every reinstall from the
  start, while `ClusterSecretsApplier.ensureEnvFromReference`'s imperative check-and-patch stays in
  place as a defensive idempotent no-op (useful for an environment mid-upgrade that hasn't re-run
  the full install script yet). If you ever suspect this is broken again, the ground truth is
  `kubectl get deployment camunda-connectors -n camunda -o jsonpath='{.spec.template.spec.containers[0].envFrom}'`
  and `kubectl exec deploy/camunda-connectors -n camunda -- env` - not a recollection of which
  secret name was used last.

  The apply itself runs on a background thread from `AdminSecretController` (a dedicated
  single-thread `ExecutorService`, so two "Apply to cluster" clicks submitted close together can't
  race each other) with progress tracked in `secret/ApplyJobStatus.java` - a single in-memory
  mutable slot, not persisted, which is fine only because the pod runs at `replicas: 1`; a pod
  restart mid-apply is meant to read as "nothing running" rather than resurrect a stale job.
  **`secrets.html` shows this progress (and its final result) in an in-page themed modal now**,
  polling `GET /admin/secrets/apply-status.json` (a plain `{state, message}` JSON twin of
  `ApplyJobStatus.Job`) every 1.5s via `fetch()`, rather than navigating to a separate page - a
  nicer UX than the browser's own dialogs, and consistent with the same modal now also replacing
  `window.confirm()` for "Delete all" and per-row "Delete" (`showConfirmModal`/`showWaitModal`/
  `showResultModal` in `secrets.html`'s script). The modal's "Close" button reloads the page rather
  than just hiding itself, specifically so the table re-fetches live from Kubernetes and reflects
  what was actually just applied. `apply-status.html`/`GET /admin/secrets/apply-status` (the
  original full-page version, still polling via a plain `<meta http-equiv="refresh">` with no
  JavaScript) is kept as-is and still reachable directly - a working fallback for a client with
  JavaScript disabled, and one less thing to migrate. `secrets.html` itself is the one deliberate
  exception to this app's zero-JS convention, since client-side staging needs it. This used to
  also be where a resync-the-session-working-copy step lived, with a real constraint around it (the
  background thread has no HTTP session bound to it, so touching a `@SessionScope` bean from there
  threw `IllegalStateException: Scope 'session' is not active for the current thread`) - that whole
  concern disappeared along with the working copy itself, since there's nothing left to resync.
- **Catalog publishing (8.10 line only): publishes the standard connector templates to Camunda Hub's
  Catalog, ported from Caddy (`~/projects/camunda-tools/caddy`, `CatalogPublishService`/`CatalogService`/
  `HubApiClient`).** Code is in `keycunda/.../catalog/` plus `web/AdminCatalogController`, a JSON API only:
  there is **no Catalog page, nav link or Ingress alias** (they were removed once the installer started
  publishing automatically - install flow step 11). The `/admin/catalog/{plan,publish,publish-status.json}`
  endpoints stay, because `publish-connector-templates.sh` calls them. Wording is "connector templates",
  never "connectors".
  - **Source**: latest `camunda/connectors` GitHub release ZIP, fetched when a publish is planned/run and
    cached **in memory only** for 10 minutes (`ConnectorTemplateSource`; GitHub allows 60 unauthenticated
    calls/hour). Kept: valid element templates (object with `id`, int `version`, `appliesTo`,
    `properties`), not `[Deprecated]`, **not hybrid** (file name/id/name contains "hybrid"), `engines.camunda`
    not newer than `keycunda.camunda-line`, highest version per id. Mock templates (Caddy's `mock` bundle)
    were deliberately not ported. The pod needs outbound internet.
  - **Hub API**: `HubCatalogClient` calls `{keycunda.hub.base-url}/api/v2/catalog/assets/{search,ingestion}`
    and `DELETE .../{assetKey}`; default base URL `http://camunda-web-modeler-restapi/hub` (in-cluster
    HTTP, no TLS/CA issue; env `HUB_BASE_URL`). Ingestion is **full-state**: anything published but absent from
    the request is unpublished, so `CatalogPublisher.computePlan` re-sends everything already published that
    it still has content for and reports via `POST /admin/catalog/plan` whether the publish would delete deselected assets or unpublish
    assets it has no content for (`needsConfirmation`); the install script then skips instead of publishing.
  - **Auth**: Keycunda calls Hub as itself, not as the logged-in admin. `HubTokenProvider` creates an
    internal client `keycunda-catalog` (audience `web-modeler-public-api`, random secret, row in
    `oauth_clients`, hidden from `/admin/clients` and reserved in `AdminClientController`), calls
    `HubApiAccessGrantor.grant` **every time it fetches a new token** (not at startup: Keycunda starts
    before Identity has created its tables on a fresh install), then gets a client-credentials token from its own
    loopback token endpoint (`http://localhost:8080/auth/oauth2/token`; `iss` stays the public issuer).
    Spring 7's `RestClient` uses Jackson 3, so responses are read as `String` and parsed with the
    Jackson 2 `ObjectMapper` (a `JsonNode` body type fails at runtime).
  - **Request modes**: `mode: all` publishes everything (what the install script sends); `mode: selection` with
    `selectedIds` is kept from the old Advanced UI. Publishing runs on a single-thread executor with
    `CatalogJobStatus` polled through `/admin/catalog/publish-status.json`.
  - **Not verified on a live cluster yet**: the internal Hub context path/base URL, that Hub accepts the
    keycunda-issued token over the in-cluster HTTP URL, and where the Hub UI shows the Catalog entries.
    Covered by unit tests only (`catalog/*Test`, `AdminCatalogControllerTest`, Hub stubbed with a JDK `HttpServer`).
- **Ingress-behind-proxy pitfalls.** Everything is path-routed on one host, TLS-terminated at
  nginx. Components must therefore be told their context path *and* to trust `X-Forwarded-*`.
  The Web Modeler `forward-headers-strategy: native` block in `template-values-camunda-8.9.yaml`
  documents one such fix (Tomcat + `https-only: true` → redirect loop); expect similar issues
  whenever a component is upgraded and read that comment before touching it.
  `keycunda` sets the same `server.forward-headers-strategy=native` for the
  identical reason.
- **Host-path volumes.** `~/camunda-docs` (document store, mounted at `/camunda-docs` in
  identity/optimize/connectors/orchestration) and `~/camunda-connectors` (custom connector JARs,
  mounted at `/opt/custom` with `LOADER_PATH=/opt/custom/connectors`). Both are `hostPath` PVs
  templated with `${HOME}`, so they are tied to the installing user's home directory.
- **`SWAGGER_ENABLED` defaults to `false` on purpose** — it exposes the full REST API surface
  unauthenticated. Do not flip the default; it is called out as a security note in the README.

## Verifying changes

No test harness exists for the shell/YAML side. Reasonable checks before declaring a change good:

```bash
bash -n <script>.sh                                       # syntax
shellcheck <script>.sh                                    # if available
source ./install-env.sh && envsubst '${VAR} ...' < template-x.yaml   # inspect rendered YAML
microk8s kubectl apply --dry-run=server -f -               # validate against the API server
microk8s kubectl get pods -n camunda -w
./tail-connector-logs.sh
```

For `keycunda/`, there **is** a real build to verify (and `./build-keycunda.sh --deploy` puts a local build into the running cluster without a reinstall, `--test` runs the suite first):

```bash
cd keycunda && mvn -q verify         # compiles + runs the test suite
```

A full install takes 15–20 minutes and mutates the host (apt, swap, `/etc/hosts`, snap), so
**never run `1-install-microk8s.sh` or `2-install-camunda-microk8s.sh` speculatively** — render
and inspect instead, and let the user run the installers on their VM.

## Secrets hygiene

`$PASSWORD` is **not** in `install-env.sh`. `2-install-camunda-microk8s.sh` sources `configure-env.sh`, which calls `obtain_password`
(`password-lib.sh`) right after the first user's name and email: it reuses the value from the `camunda-credentials` Secret
(key `keycunda-postgresql-password`) if the user agrees, else asks twice with hidden input. It is
exported in memory only, never printed. Nothing renders it into a manifest or onto a
command line either: `camunda-credentials` is created via a stdin heredoc (base64), the Postgres
StatefulSet gets `POSTGRES_PASSWORD` and `PG_PASSWORD_*` from that Secret via `secretKeyRef`, and
every psql call that needs a password (`2-install-camunda-microk8s.sh`'s user sync, the `seed-*`/
`grant-*` scripts) passes the SQL on stdin and reads the password from the pod's own environment
(`bash -c '... "${!1}"'` / `PGPASSWORD="$PG_PASSWORD_IDENTITY"`), so it never shows up in `ps`.
The orchestration initial user's `password` in the values templates is a random throwaway
(`ORCHESTRATION_INIT_PASSWORD`, basic-auth only, unused with OIDC) because the chart has no
secret-reference option there. `values-camunda.yaml` is therefore free of the cluster password.
`connector-secrets.yaml` holds secrets too, so generated files stay
gitignored. Don't commit them, don't echo their contents into a summary, and don't add generated
filenames to git. The `camunda-credentials` secret's keys (`identity-identity-client-token`,
`identity-orchestration-client-token`, `identity-optimize-client-token`,
`identity-connectors-client-token`, `webmodeler-postgresql-user-password`,
`orchestration-postgresql-password`, `keycunda-postgresql-password`) are all set to the
same `$PASSWORD` too, doing double duty as both database passwords and OAuth2 client secrets for
`keycunda`. The
**`keycunda-signing-key` Secret is deliberately separate** and handled differently: unlike
`camunda-credentials` (deleted and recreated on every install run, harmless since the value always
comes from the same `$PASSWORD`), this one holds randomly generated key material with no external
source of truth, so `2-install-camunda-microk8s.sh` only creates it if it doesn't already exist.
Never change that to an unconditional delete-and-recreate — it would silently invalidate every
outstanding token on the next install run. The `camunda-hub-pusher` Secret (Hub's WebSocket
app key/secret, random, used only by the 8.10 template) follows the same create-if-missing rule.

**`.env` / `.env.example` convention.** Every place secrets live has a matching `.example` file
committed alongside it, documenting the shape with placeholder values only:
- `.env.example` (root) mirrors `install-env.sh` — reference only; `configure-env.sh` is still
  the actual way to produce `install-env.sh`, nobody should hand-write it from the example.
- `keycunda/.env.example` mirrors the `.env` a developer creates for local
  `mvn spring-boot:run` (see that subproject's README).

Both real `.env` files are gitignored. When adding a new secret-bearing variable anywhere, add it
to the relevant `.example` file in the same change — an `.example` file that's drifted out of sync
with what the scripts/app actually read is worse than no example at all.
