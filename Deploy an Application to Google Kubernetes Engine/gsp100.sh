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

# Task 1: Set default compute region and zone
# Prefer lab-provided ZONE env; fall back to active zone or a default
if [ -n "$ZONE" ]; then
  REGION="${ZONE%-*}"
elif [ -n "$(gcloud config get-value compute/zone 2>/dev/null)" ]; then
  ZONE=$(gcloud config get-value compute/zone 2>/dev/null)
  REGION="${ZONE%-*}"
else
  ZONE="us-central1-a"
  REGION="us-central1"
fi

echo "${CYAN}Region: $REGION | Zone: $ZONE${RESET}"
gcloud config set compute/region "$REGION"
gcloud config set compute/zone "$ZONE"

# Task 2: Create a GKE cluster (takes several minutes)
echo "${YELLOW}Creating GKE cluster lab-cluster (this takes a few minutes)...${RESET}"
gcloud container clusters create lab-cluster \
  --machine-type=e2-medium \
  --zone="$ZONE" \
  --quiet

# Task 3: Get authentication credentials
gcloud container clusters get-credentials lab-cluster --zone="$ZONE"

# Task 4: Deploy an application + Kubernetes Service
kubectl create deployment hello-server --image=gcr.io/google-samples/hello-app:1.0
kubectl expose deployment hello-server --type=LoadBalancer --port 8080

echo "${YELLOW}Waiting for external IP...${RESET}"
for i in $(seq 1 30); do
  EXT_IP=$(kubectl get service hello-server -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)
  if [ -n "$EXT_IP" ]; then
    echo "${GREEN}External IP: $EXT_IP${RESET}"
    echo "${CYAN}App URL: http://$EXT_IP:8080${RESET}"
    break
  fi
  sleep 10
done
kubectl get service hello-server

# Task 5: Delete the cluster
echo "${YELLOW}Deleting cluster lab-cluster...${RESET}"
gcloud container clusters delete lab-cluster --zone="$ZONE" --quiet

echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
