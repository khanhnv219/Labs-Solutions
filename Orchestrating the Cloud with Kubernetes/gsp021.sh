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

export PROJECT_ID=$(gcloud config get-value project 2>/dev/null)

# Prefer lab ZONE env; fall back to project default zone metadata / configured zone
if [ -z "$ZONE" ]; then
  ZONE=$(gcloud compute project-info describe \
    --format="value(commonInstanceMetadata.items[google-compute-default-zone])" 2>/dev/null)
fi
if [ -z "$ZONE" ]; then
  ZONE=$(gcloud config get-value compute/zone 2>/dev/null)
fi
if [ -z "$ZONE" ]; then
  ZONE="us-central1-a"
fi
echo "${CYAN}Zone: $ZONE${RESET}"
gcloud config set compute/zone "$ZONE"

gcloud services enable container.googleapis.com compute.googleapis.com

# Create cluster io + credentials
if gcloud container clusters describe io --zone="$ZONE" >/dev/null 2>&1; then
  echo "${CYAN}Cluster io already exists${RESET}"
else
  echo "${YELLOW}Creating GKE cluster io (this takes a few minutes)...${RESET}"
  gcloud container clusters create io --zone="$ZONE" --quiet
fi
gcloud container clusters get-credentials io --zone="$ZONE"

# Task 1: Sample code
cd ~
gcloud storage cp -r gs://spls/gsp021/* .
cd orchestrate-with-kubernetes/kubernetes

# Task 2: nginx demo (lab image: nginx:1.27.0)
kubectl create deployment nginx --image=nginx:1.27.0 \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl rollout status deployment/nginx --timeout=180s

# Expose nginx outside Kubernetes (required by checkpoint)
if ! kubectl get svc nginx >/dev/null 2>&1; then
  kubectl expose deployment nginx --port 80 --type LoadBalancer
fi
# Fallback if expose failed (e.g. race)
if ! kubectl get svc nginx >/dev/null 2>&1; then
  cat <<'EOF_SVC' | kubectl apply -f -
apiVersion: v1
kind: Service
metadata:
  name: nginx
spec:
  type: LoadBalancer
  selector:
    app: nginx
  ports:
  - port: 80
    targetPort: 80
EOF_SVC
fi
kubectl get svc nginx

echo "${YELLOW}Waiting for nginx external IP...${RESET}"
for i in $(seq 1 36); do
  NGINX_IP=$(kubectl get svc nginx -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)
  if [ -n "$NGINX_IP" ]; then
    echo "${GREEN}Nginx External IP: $NGINX_IP${RESET}"
    break
  fi
  sleep 5
done
if [ -n "$NGINX_IP" ]; then
  curl -sS --max-time 15 "http://${NGINX_IP}:80" | head -c 200 || true
  echo
  echo "${CYAN}curl http://${NGINX_IP}:80${RESET}"
fi

# Task 4: fortune-app pod
kubectl create -f pods/fortune-app.yaml \
  --dry-run=client -o yaml | kubectl apply -f -

# Task 7: secure fortune pod + service (checkpoint: fortune-app Pods and service)
kubectl create secret generic tls-certs --from-file tls/ \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl create configmap nginx-proxy-conf --from-file nginx/proxy.conf \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl create -f pods/secure-fortune.yaml \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl create -f services/fortune-app.yaml \
  --dry-run=client -o yaml | kubectl apply -f -

# Firewall for nodeport 31000
if ! gcloud compute firewall-rules describe allow-fortune-nodeport >/dev/null 2>&1; then
  gcloud compute firewall-rules create allow-fortune-nodeport --allow tcp:31000
fi

# Task 8: labels (checkpoint: Adding Labels to Pods)
kubectl label pods secure-fortune 'secure=enabled' --overwrite
kubectl get pods secure-fortune --show-labels
kubectl describe services fortune-app | grep Endpoints || true

# Task 10: microservices deployments (checkpoint: Auth, Hello and Frontend)
kubectl create -f deployments/auth.yaml \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl create -f services/auth.yaml \
  --dry-run=client -o yaml | kubectl apply -f -

# fortune-service is the current lab body; hello kept for checkpoint label compatibility
if [ -f deployments/fortune-service.yaml ]; then
  kubectl create -f deployments/fortune-service.yaml \
    --dry-run=client -o yaml | kubectl apply -f -
  kubectl create -f services/fortune-service.yaml \
    --dry-run=client -o yaml | kubectl apply -f -
fi
if [ -f deployments/hello.yaml ]; then
  kubectl create -f deployments/hello.yaml \
    --dry-run=client -o yaml | kubectl apply -f - || true
  kubectl create -f services/hello.yaml \
    --dry-run=client -o yaml | kubectl apply -f - || true
fi

kubectl create configmap nginx-frontend-conf --from-file=nginx/frontend.conf \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl create -f deployments/frontend.yaml \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl create -f services/frontend.yaml \
  --dry-run=client -o yaml | kubectl apply -f -

echo "${YELLOW}Waiting for frontend external IP...${RESET}"
for i in $(seq 1 30); do
  FRONTEND_IP=$(kubectl get service frontend -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)
  if [ -n "$FRONTEND_IP" ]; then
    echo "${GREEN}Frontend IP: $FRONTEND_IP${RESET}"
    echo "${CYAN}App URL: https://$FRONTEND_IP${RESET}"
    break
  fi
  sleep 10
done

kubectl get pods
kubectl get services
kubectl get deployments

echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
