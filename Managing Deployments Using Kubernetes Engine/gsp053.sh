#!/bin/bash
# GSP053 - Managing Deployments Using Kubernetes Engine

BLACK=$(tput setaf 0); RED=$(tput setaf 1); GREEN=$(tput setaf 2)
YELLOW=$(tput setaf 3); CYAN=$(tput setaf 6); WHITE=$(tput setaf 7)
BOLD=$(tput bold); RESET=$(tput sgr0)

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; exit 1; }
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

echo "${YELLOW}${BOLD}Starting${RESET}" "${GREEN}${BOLD}GSP053${RESET}"

echo
echo "${YELLOW}${BOLD}Enter value from lab connection details:${RESET}"
prompt_if_empty ZONE "${CYAN}${BOLD}ZONE (GKE cluster)${RESET}" "us-central1-a"

gcloud config set compute/zone "${ZONE}" --quiet
info "ZONE=${ZONE}"

rm -rf kubernetes
gcloud storage cp -r gs://spls/gsp053/kubernetes . || fail "download kubernetes manifests"
cd kubernetes || fail "cd kubernetes"

if ! gcloud container clusters describe bootcamp --zone="${ZONE}" >/dev/null 2>&1; then
  gcloud container clusters create bootcamp \
    --zone="${ZONE}" \
    --machine-type=e2-small \
    --num-nodes=3 \
    --scopes="https://www.googleapis.com/auth/projecthosting,storage-rw" \
    && ok "cluster bootcamp" || fail "cluster create"
else
  info "cluster bootcamp exists"
fi

gcloud container clusters get-credentials bootcamp --zone="${ZONE}" --quiet

kubectl create -f deployments/fortune-app-blue.yaml 2>/dev/null || kubectl apply -f deployments/fortune-app-blue.yaml
kubectl create -f services/fortune-app.yaml 2>/dev/null || kubectl apply -f services/fortune-app.yaml

info "Waiting for fortune-app LoadBalancer IP..."
for _ in $(seq 1 36); do
  SVC_IP=$(kubectl get svc fortune-app -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
  [ -n "${SVC_IP}" ] && break
  sleep 10
done

kubectl get deployments,replicasets,pods,svc/fortune-app
[ -n "${SVC_IP:-}" ] && curl -s "http://${SVC_IP}/version" && echo

kubectl scale deployment fortune-app-blue --replicas=5
sleep 15
kubectl get pods | grep fortune-app-blue | wc -l
kubectl scale deployment fortune-app-blue --replicas=3
sleep 10
kubectl get pods | grep fortune-app-blue | wc -l

kubectl set image deployment/fortune-app-blue \
  fortune-app=us-central1-docker.pkg.dev/qwiklabs-resources/spl-lab-apps/fortune-service:2.0.0
kubectl set env deployment/fortune-app-blue APP_VERSION=2.0.0 2>/dev/null || true
sleep 25
kubectl rollout history deployment/fortune-app-blue

kubectl rollout pause deployment/fortune-app-blue
kubectl rollout resume deployment/fortune-app-blue
kubectl rollout status deployment/fortune-app-blue --timeout=300s
kubectl rollout undo deployment/fortune-app-blue
kubectl rollout status deployment/fortune-app-blue --timeout=300s

kubectl create -f deployments/fortune-app-canary.yaml 2>/dev/null || kubectl apply -f deployments/fortune-app-canary.yaml

kubectl apply -f services/fortune-app-blue-service.yaml
kubectl create -f deployments/fortune-app-green.yaml 2>/dev/null || kubectl apply -f deployments/fortune-app-green.yaml
sleep 20
kubectl apply -f services/fortune-app-green-service.yaml
sleep 10
kubectl apply -f services/fortune-app-blue-service.yaml

[ -n "${SVC_IP:-}" ] && curl -s "http://${SVC_IP}/version" && echo

ok "fortune-app lab steps complete"

echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"