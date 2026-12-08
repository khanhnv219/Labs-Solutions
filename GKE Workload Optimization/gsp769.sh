#!/bin/bash
# GSP769 - GKE Workload Optimization
# Setup: cluster + pod | CP: container-native ingress | probes | PDB

BLACK=`tput setaf 0`
RED=`tput setaf 1`
GREEN=`tput setaf 2`
YELLOW=`tput setaf 3`
BLUE=`tput setaf 4`
MAGENTA=`tput setaf 5`
CYAN=`tput setaf 6`
WHITE=`tput setaf 7`

BG_BLACK=`tput setab 0`
BG_RED=`tput setab 1`
BG_GREEN=`tput setab 2`
BG_YELLOW=`tput setab 3`
BG_BLUE=`tput setab 4`
BG_MAGENTA=`tput setab 5`
BG_CYAN=`tput setab 6`
BG_WHITE=`tput setab 7`

BOLD=`tput bold`
RESET=`tput sgr0`
#----------------------------------------------------start--------------------------------------------------#

echo "${YELLOW}${BOLD}Starting${RESET}" "${GREEN}${BOLD}Execution${RESET}"

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; }
info() { echo "${CYAN}[..]${RESET} $1"; }
skip() { echo "${YELLOW}[--]${RESET} $1"; }

export PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
export DEVSHELL_PROJECT_ID="${DEVSHELL_PROJECT_ID:-$PROJECT_ID}"
export GOOGLE_CLOUD_PROJECT="${GOOGLE_CLOUD_PROJECT:-$PROJECT_ID}"
info "PROJECT_ID=${PROJECT_ID}"

# ZONE from env or project metadata
export ZONE="${ZONE:-$(gcloud compute project-info describe \
  --format="value(commonInstanceMetadata.items[google-compute-default-zone])" 2>/dev/null)}"
if [ -z "${ZONE}" ] || [ "${ZONE}" = "(unset)" ]; then
  fail "ZONE not set. export ZONE=<lab-zone> then re-run"
  exit 1
fi
info "ZONE=${ZONE}"
gcloud config set compute/zone "${ZONE}" --quiet >/dev/null 2>&1 || true

CLUSTER="test-cluster"

# ---- Setup: cluster (idempotent) ----
if gcloud container clusters describe "${CLUSTER}" --zone="${ZONE}" >/dev/null 2>&1; then
  skip "cluster ${CLUSTER} exists"
else
  info "Creating ${CLUSTER} (3 nodes, --enable-ip-alias)..."
  gcloud container clusters create "${CLUSTER}" \
    --num-nodes=3 \
    --enable-ip-alias \
    --zone="${ZONE}" \
    && ok "cluster created" || { fail "create cluster"; exit 1; }
fi

info "Waiting cluster RUNNING..."
for i in $(seq 1 36); do
  STATUS=$(gcloud container clusters describe "${CLUSTER}" --zone="${ZONE}" \
    --format="value(status)" 2>/dev/null || true)
  [ "${STATUS}" = "RUNNING" ] && break
  sleep 10
done
info "cluster status=${STATUS:-unknown}"

gcloud container clusters get-credentials "${CLUSTER}" --zone="${ZONE}" \
  && ok "kubeconfig" || fail "get-credentials"
kubectl wait --for=condition=Ready nodes --all --timeout=180s >/dev/null 2>&1 || true

# ---- gb-frontend single Pod ----
cat <<'EOF' > gb_frontend_pod.yaml
apiVersion: v1
kind: Pod
metadata:
  labels:
    app: gb-frontend
  name: gb-frontend
spec:
  containers:
  - name: gb-frontend
    image: gcr.io/google-samples/gb-frontend-amd64:v5
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
    ports:
    - containerPort: 80
EOF

info "Applying gb-frontend pod..."
kubectl apply -f gb_frontend_pod.yaml && ok "pod applied" || fail "apply pod"
kubectl wait --for=condition=Ready pod/gb-frontend --timeout=300s \
  && ok "pod Ready" || fail "pod not Ready"
kubectl get pods

# ---- Task 1: Container-native LB via Ingress ----
cat <<'EOF' > gb_frontend_cluster_ip.yaml
apiVersion: v1
kind: Service
metadata:
  name: gb-frontend-svc
  annotations:
    cloud.google.com/neg: '{"ingress": true}'
spec:
  type: ClusterIP
  selector:
    app: gb-frontend
  ports:
  - port: 80
    protocol: TCP
    targetPort: 80
EOF

cat <<'EOF' > gb_frontend_ingress.yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: gb-frontend-ingress
spec:
  defaultBackend:
    service:
      name: gb-frontend-svc
      port:
        number: 80
EOF

info "Applying Service (NEG) + Ingress..."
kubectl apply -f gb_frontend_cluster_ip.yaml && ok "service gb-frontend-svc" || fail "service"
kubectl apply -f gb_frontend_ingress.yaml && ok "ingress gb-frontend-ingress" || fail "ingress"

info "Waiting for Ingress external IP (2-5 min)..."
INGRESS_IP=""
for i in $(seq 1 42); do
  INGRESS_IP=$(kubectl get ingress gb-frontend-ingress \
    -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
  [ -n "${INGRESS_IP}" ] && break
  sleep 10
done
if [ -n "${INGRESS_IP}" ]; then
  ok "Ingress IP=${INGRESS_IP}"
else
  fail "No ingress IP yet - wait then Check my progress (Task 1)"
fi

# Wait backend healthy
info "Waiting backend service healthy..."
BACKEND_SERVICE=$(gcloud compute backend-services list --format="value(name)" 2>/dev/null | head -1)
if [ -n "${BACKEND_SERVICE}" ]; then
  for i in $(seq 1 30); do
    HEALTH=$(gcloud compute backend-services get-health "${BACKEND_SERVICE}" --global \
      --format="value(healthStatus[].healthState)" 2>/dev/null || true)
    if echo "${HEALTH}" | grep -q HEALTHY; then
      ok "backend ${BACKEND_SERVICE} HEALTHY"
      break
    fi
    sleep 10
  done
fi
kubectl get ingress gb-frontend-ingress
ok "CP1 ready -> Check my progress (Container-native load balancing)"

# ---- Task 2: Locust load test (image + deploy; UI optional) ----
info "Building locust image (load test)..."
if gsutil -q stat "gs://spls/gsp769/locust-image/locustfile.py" 2>/dev/null \
   || gsutil -q ls "gs://spls/gsp769/locust-image/" >/dev/null 2>&1; then
  if [ ! -d locust-image ]; then
    gsutil -m cp -r gs://spls/gsp769/locust-image . || true
  fi
  if [ -d locust-image ]; then
    gcloud builds submit --tag "gcr.io/${GOOGLE_CLOUD_PROJECT}/locust-tasks:latest" locust-image \
      && ok "locust image built" || fail "build locust image"
  else
    fail "download locust-image"
  fi
else
  skip "gs://spls/gsp769/locust-image not accessible"
fi

if gsutil -q stat "gs://spls/gsp769/locust_deploy_v2.yaml" 2>/dev/null \
   || gsutil -q ls "gs://spls/gsp975" >/dev/null 2>&1; then
  gsutil cp gs://spls/gsp769/locust_deploy_v2.yaml . 2>/dev/null || true
fi
if [ -f locust_deploy_v2.yaml ]; then
  sed "s/\${GOOGLE_CLOUD_PROJECT}/${GOOGLE_CLOUD_PROJECT}/g" locust_deploy_v2.yaml | kubectl apply -f - \
    && ok "locust deploy applied" || fail "locust deploy"
  kubectl get svc locust-main 2>/dev/null || true
else
  skip "locust_deploy_v2.yaml not found"
fi

# ---- Task 3: Liveness + readiness probes ----
cat <<'EOF' > liveness-demo.yaml
apiVersion: v1
kind: Pod
metadata:
  labels:
    demo: liveness-probe
  name: liveness-demo-pod
spec:
  containers:
  - name: liveness-demo-pod
    image: centos
    args:
    - /bin/sh
    - -c
    - touch /tmp/alive; sleep infinity
    livenessProbe:
      exec:
        command:
        - cat
        - /tmp/alive
      initialDelaySeconds: 5
      periodSeconds: 10
EOF

info "Applying liveness demo..."
kubectl apply -f liveness-demo.yaml && ok "liveness pod" || fail "liveness apply"
kubectl wait --for=condition=Ready pod/liveness-demo-pod --timeout=180s >/dev/null 2>&1 || true
# Trigger liveness failure (lab demo)
kubectl exec liveness-demo-pod -- rm -f /tmp/alive 2>/dev/null || true
sleep 15
kubectl describe pod liveness-demo-pod 2>/dev/null | grep -E 'Liveness|Restart|Warning' | head -10 || true
ok "liveness probe exercised"

cat <<'EOF' > readiness-demo.yaml
apiVersion: v1
kind: Pod
metadata:
  labels:
    demo: readiness-probe
  name: readiness-demo-pod
spec:
  containers:
  - name: readiness-demo-pod
    image: nginx
    ports:
    - containerPort: 80
    readinessProbe:
      exec:
        command:
        - cat
        - /tmp/healthz
      initialDelaySeconds: 5
      periodSeconds: 5
---
apiVersion: v1
kind: Service
metadata:
  name: readiness-demo-svc
  labels:
    demo: readiness-probe
spec:
  type: LoadBalancer
  ports:
    - port: 80
      targetPort: 80
      protocol: TCP
  selector:
    demo: readiness-probe
EOF

info "Applying readiness demo..."
kubectl apply -f readiness-demo.yaml && ok "readiness pod+svc" || fail "readiness apply"
# Wait until not ready (healthz missing), then make ready
sleep 10
kubectl exec readiness-demo-pod -- touch /tmp/healthz 2>/dev/null || true
sleep 10
kubectl describe pod readiness-demo-pod 2>/dev/null | grep -A5 '^Conditions' || true
ok "readiness probe exercised"

# ---- Task 4: Pod Disruption Budget + Deployment (5 replicas) ----
info "Replacing single pod with Deployment (5 replicas)..."
kubectl delete pod gb-frontend --ignore-not-found=true --wait=true 2>/dev/null || true

cat <<'EOF' > gb_frontend_deployment.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: gb-frontend
  labels:
    run: gb-frontend
spec:
  replicas: 5
  selector:
    matchLabels:
      run: gb-frontend
  template:
    metadata:
      labels:
        run: gb-frontend
    spec:
      containers:
        - name: gb-frontend
          image: gcr.io/google-samples/gb-frontend-amd64:v5
          resources:
            requests:
              cpu: 100m
              memory: 128Mi
          ports:
            - containerPort: 80
              protocol: TCP
EOF

kubectl apply -f gb_frontend_deployment.yaml && ok "deployment 5 replicas" || fail "deployment"
kubectl rollout status deployment/gb-frontend --timeout=300s \
  && ok "rollout complete" || fail "rollout"

info "Creating PodDisruptionBudget min-available=4..."
if kubectl get poddisruptionbudget gb-pdb >/dev/null 2>&1; then
  skip "gb-pdb exists"
else
  kubectl create poddisruptionbudget gb-pdb \
    --selector=run=gb-frontend \
    --min-available=4 \
    && ok "gb-pdb" || fail "pdb create"
fi
kubectl get poddisruptionbudget gb-pdb
kubectl get deploy gb-frontend

echo
echo "${YELLOW}${BOLD}==== Status ====${RESET}"
echo "Cluster: $(gcloud container clusters describe ${CLUSTER} --zone=${ZONE} --format='value(status)' 2>/dev/null)"
echo "Ingress: ${INGRESS_IP:-pending}"
kubectl get ingress gb-frontend-ingress 2>/dev/null || true
kubectl get pods 2>/dev/null || true
kubectl get poddisruptionbudget 2>/dev/null || true
echo
echo "${GREEN}${BOLD}Check my progress: Task 1 ingress first.${RESET}"
echo "${YELLOW}Load test (Task 2): open locust-main LB IP, users=200 hatch=20 (lab UI).${RESET}"
echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
