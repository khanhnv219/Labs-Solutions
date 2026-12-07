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

# Prefer lab-provided ZONE; fall back to configured zone or a default
if [ -n "$ZONE" ]; then
  :
elif [ -n "$(gcloud config get-value compute/zone 2>/dev/null)" ]; then
  ZONE=$(gcloud config get-value compute/zone 2>/dev/null)
else
  ZONE="us-central1-a"
fi
REGION="${ZONE%-*}"
echo "${CYAN}Region: $REGION | Zone: $ZONE${RESET}"
gcloud config set compute/region "$REGION"
gcloud config set compute/zone "$ZONE"

# Task 1: Enable APIs + create cluster hello-world
gcloud services enable container.googleapis.com compute.googleapis.com

echo "${YELLOW}Creating GKE cluster hello-world (this takes a few minutes)...${RESET}"
if gcloud container clusters describe hello-world --zone="$ZONE" >/dev/null 2>&1; then
  echo "${CYAN}Cluster hello-world already exists${RESET}"
else
  gcloud container clusters create hello-world \
    --zone="$ZONE" \
    --num-nodes=3 \
    --machine-type=e2-medium \
    --quiet
fi
gcloud container clusters get-credentials hello-world --zone="$ZONE"

# Task 2-3: Get sample code + build + publish container
cd ~
if [ -d kubernetes-engine-samples ]; then
  rm -rf kubernetes-engine-samples
fi
git clone --depth 1 https://github.com/GoogleCloudPlatform/kubernetes-engine-samples
cd kubernetes-engine-samples/quickstarts/hello-app

# gcloud docker -- push was removed; configure docker auth then docker push
gcloud auth configure-docker gcr.io --quiet

docker build -t "gcr.io/${PROJECT_ID}/hello-app:1.0" .
docker push "gcr.io/${PROJECT_ID}/hello-app:1.0"

# Task 4: Deploy + expose
kubectl create deployment hello-app --image="gcr.io/${PROJECT_ID}/hello-app:1.0" \
  --dry-run=client -o yaml | kubectl apply -f -

kubectl expose deployment hello-app --name=hello-app --type=LoadBalancer --port=80 --target-port=8080 \
  --dry-run=client -o yaml | kubectl apply -f -

echo "${YELLOW}Waiting for external IP...${RESET}"
for i in $(seq 1 36); do
  EXT_IP=$(kubectl get svc hello-app -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)
  if [ -n "$EXT_IP" ]; then
    echo "${GREEN}External IP: $EXT_IP${RESET}"
    echo "${CYAN}App URL: http://$EXT_IP${RESET}"
    break
  fi
  sleep 10
done

kubectl get deployments
kubectl get pods
kubectl get svc hello-app

echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
