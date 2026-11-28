#!/usr/bin/env bash
# Builds Keycunda from the local working tree and pushes the image to MicroK8s' local registry
# (localhost:32000). No GitHub, no GHCR: this is the only place Keycunda's image comes from.
#
#   ./build-keycunda.sh            build + push, print the image name on stdout (the installer uses this)
#   ./build-keycunda.sh --test     same, but run the full `mvn verify` test suite first
#   ./build-keycunda.sh --deploy   build + push, then roll the running Deployment onto the new image
#
# Everything except the final image name goes to stderr, so `KEYCUNDA_IMAGE="$(./build-keycunda.sh)"` works.
set -euo pipefail

REGISTRY="${DEV_REGISTRY:-localhost:32000}"
KEEP_LOCAL_IMAGES=3
RUN_TESTS=false
DEPLOY=false
for arg in "$@"; do
  case "${arg}" in
    --test)   RUN_TESTS=true ;;
    --deploy) DEPLOY=true ;;
    *) echo "Unknown option: ${arg}" >&2; exit 2 ;;
  esac
done

banner() {
  { echo "=================================================================="; echo "$1"; echo "=================================================================="; } >&2
}
die() { echo "ERROR: $1" >&2; exit 1; }

cd "$(dirname "${BASH_SOURCE[0]}")"

command -v mvn >/dev/null    || die "mvn not found. Run ./1-install-microk8s.sh (it installs Maven and a JDK), or: sudo apt install maven openjdk-25-jdk"
command -v docker >/dev/null || die "docker not found. Run ./1-install-microk8s.sh first."
docker info >/dev/null 2>&1  || die "Cannot talk to Docker. Log out and back in (docker group) or reboot after ./1-install-microk8s.sh."
curl -fsS --max-time 5 "http://${REGISTRY}/v2/" >/dev/null 2>&1 \
  || die "The local registry at ${REGISTRY} is not reachable. Enable it once with: sudo microk8s enable registry"

# A clean tree gets a stable tag (same code, same image, no pointless rollout); local edits get a fresh one.
TAG="dev-$(git rev-parse --short HEAD 2>/dev/null || echo nogit)"
if [[ -n "$(git status --porcelain -- keycunda 2>/dev/null)" ]]; then
  TAG="${TAG}-$(date +%s)"
fi
IMAGE="${REGISTRY}/keycunda:${TAG}"

if [[ "${RUN_TESTS}" == true ]]; then
  banner "Building Keycunda and running its tests (mvn verify)"
  (cd keycunda && mvn -B -q verify) >&2
else
  banner "Building Keycunda (mvn package, tests skipped - use --test to run them)"
  (cd keycunda && mvn -B -q -DskipTests package) >&2
fi

banner "Building and pushing ${IMAGE}"
docker build -q -t "${IMAGE}" keycunda >&2
docker push -q "${IMAGE}" >&2

# Keep the newest few images locally; the registry itself keeps everything it was given.
docker images --format '{{.CreatedAt}}|{{.Repository}}:{{.Tag}}' "${REGISTRY}/keycunda" \
  | sort -r | tail -n +$((KEEP_LOCAL_IMAGES + 1)) | cut -d'|' -f2 \
  | xargs -r docker rmi >/dev/null 2>&1 || true

if [[ "${DEPLOY}" == true ]]; then
  banner "Rolling the Keycunda Deployment onto ${IMAGE}"
  microk8s kubectl set image deployment/keycunda keycunda="${IMAGE}" -n camunda >&2
  microk8s kubectl rollout status deployment/keycunda -n camunda --timeout=5m >&2
  # newest pod only: right after a rollout the old one can still be terminating
  POD="$(microk8s kubectl get pods -n camunda -l app=keycunda --sort-by=.metadata.creationTimestamp -o name | tail -n 1)"
  [[ -n "${POD}" ]] && microk8s kubectl logs "${POD}" -n camunda --tail=15 >&2 || true
  echo "Note: re-running ./2-install-camunda-microk8s.sh rebuilds and redeploys from the working tree anyway." >&2
fi

echo "${IMAGE}"
