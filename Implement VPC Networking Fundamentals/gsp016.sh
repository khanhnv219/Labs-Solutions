#!/bin/bash
# Define color variables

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

echo "${BG_MAGENTA}${BOLD}Starting Execution${RESET}"

# Regions come from the lab form (subnet-us-central, subnet-europe-west, asia-test-01 pattern)
if [ -z "$REGION_1" ] || [ -z "$REGION_2" ] || [ -z "$REGION_3" ]; then
  echo "${RED}${BOLD}Set REGION_1, REGION_2, REGION_3 first (from lab text placeholders)${RESET}"
  exit 1
fi

# Task 2: Custom network + 3 subnets
if ! gcloud compute networks describe taw-custom-network >/dev/null 2>&1; then
  gcloud compute networks create taw-custom-network --subnet-mode custom
fi

create_subnet() {
  local name=$1 region=$2 range=$3
  if ! gcloud compute networks subnets describe "$name" --region="$region" >/dev/null 2>&1; then
    gcloud compute networks subnets create "$name" \
      --network taw-custom-network \
      --region "$region" \
      --range "$range"
  fi
}

create_subnet "subnet-$REGION_1" "$REGION_1" "10.0.0.0/16"
create_subnet "subnet-$REGION_2" "$REGION_2" "10.1.0.0/16"
create_subnet "subnet-$REGION_3" "$REGION_3" "10.2.0.0/16"

# Task 3: Firewall rules
create_fw() {
  local name=$1; shift
  if ! gcloud compute firewall-rules describe "$name" >/dev/null 2>&1; then
    gcloud compute firewall-rules create "$name" --network taw-custom-network "$@"
  fi
}

create_fw "nw101-allow-http" \
  --allow tcp:80 --source-ranges 0.0.0.0/0 --target-tags http

create_fw "nw101-allow-icmp" \
  --allow icmp --source-ranges 0.0.0.0/0 --target-tags rules

create_fw "nw101-allow-internal" \
  --allow tcp:0-65535,udp:0-65535,icmp \
  --source-ranges "10.0.0.0/16","10.1.0.0/16","10.2.0.0/16"

create_fw "nw101-allow-ssh" \
  --allow tcp:22 --source-ranges 0.0.0.0/0 --target-tags ssh

create_fw "nw101-allow-rdp" \
  --allow tcp:3389 --source-ranges 0.0.0.0/0

echo "${BG_RED}${BOLD}Congratulations For Completing The Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
