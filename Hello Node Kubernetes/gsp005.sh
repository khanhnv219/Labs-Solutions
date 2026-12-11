#!/bin/bash
# GSP005 - Hello Node Kubernetes

BLACK=$(tput setaf 0); RED=$(tput setaf 1); GREEN=$(tput setaf 2)
YELLOW=$(tput setaf 3); CYAN=$(tput setaf 6); WHITE=$(tput setaf 7)
BOLD=$(tput bold); RESET=$(tput sgr0)

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; }
info() { echo "${CYAN}[..]${RESET} $1"; }

prompt_if_empty() {
  local var_name="$1" label="$2" example="${3:-}"
  local current="${!var_name:-}"
  [ -n "${current}" ] && return 0
  local suffix=""
  [ -n "${example}" ] && suffix=" (e.g. ${example})"
  read -r -p "${label}${suffix}: " current
  [ -z "${current}" ] && fail "Required: ${label}"
  printf -v "${var_name}" '%s' "${current}"
  export "${var_name}"
}

echo "${YELLOW}${BOLD}Starting${RESET}" "${GREEN}${BOLD}GSP005${RESET}"

export PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
echo
echo "${YELLOW}${BOLD}Enter values from lab connection details:${RESET}"
prompt_if_empty ZONE "${CYAN}${BOLD}ZONE (GKE cluster)${RESET}" "us-central1-a"
export REGION="${REGION:-${ZONE%-*}}"
prompt_if_empty REGION "${CYAN}${BOLD}REGION (Artifact Registry)${RESET}" "us-central1"
IMAGE_HOST="${REGION}-docker.pkg.dev/${PROJECT_ID}/my-docker-repo/hello-node"

gcloud config set project "${PROJECT_ID}" --quiet
gcloud config set compute/zone "${ZONE}" --quiet
info "PROJECT_ID=${PROJECT_ID} ZONE=${ZONE} REGION=${REGION}"

gcloud services enable \
  container.googleapis.com \
  artifactregistry.googleapis.com \
  --quiet >/dev/null 2>&1 || true

WORKDIR="${HOME}/hello-node-lab"
mkdir -p "${WORKDIR}"
cd "${WORKDIR}"

cat > server.js <<'EOF'
var http = require('http');
var handleRequest = function(request, response) {
  response.writeHead(200);
  response.end("Hello World!");
};
var www = http.createServer(handleRequest);
www.listen(8080);
EOF

cat > Dockerfile <<'EOF'
FROM node:22-bookworm-slim
EXPOSE 8080
COPY server.js .
CMD ["node", "server.js"]
EOF

docker build -t hello-node:v1 . && ok "docker build v1"

if ! gcloud artifacts repositories describe my-docker-repo \
    --location="${REGION}" >/dev/null 2>&1; then
  gcloud artifacts repositories create my-docker-repo \
    --repository-format=docker --location="${REGION}" \
    && ok "Artifact Registry repo" || fail "create repo"
fi

gcloud auth configure-docker "${REGION}-docker.pkg.dev" --quiet

docker tag hello-node:v1 "${IMAGE_HOST}:v1"
docker push "${IMAGE_HOST}:v1" && ok "pushed v1"

if ! gcloud container clusters describe hello-world --zone="${ZONE}" >/dev/null 2>&1; then
  gcloud container clusters create hello-world \
    --num-nodes=2 --machine-type=e2-medium --zone="${ZONE}" \
    && ok "GKE cluster hello-world" || fail "cluster create"
else
  info "cluster hello-world exists"
fi

gcloud container clusters get-credentials hello-world --zone="${ZONE}" --quiet

if ! kubectl get deployment hello-node >/dev/null 2>&1; then
  kubectl create deployment hello-node --image="${IMAGE_HOST}:v1" \
    && ok "deployment hello-node" || fail "deployment"
else
  kubectl set image deployment/hello-node hello-node="${IMAGE_HOST}:v1" 2>/dev/null || true
fi

if ! kubectl get service hello-node >/dev/null 2>&1; then
  kubectl expose deployment hello-node --type=LoadBalancer --port=8080 \
    && ok "service hello-node" || fail "expose service"
else
  info "service hello-node exists"
fi

kubectl scale deployment hello-node --replicas=4
kubectl rollout status deployment/hello-node --timeout=300s
kubectl get deployments,pods,services
ok "scaled to 4 replicas"

echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"