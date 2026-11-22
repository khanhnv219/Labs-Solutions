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

PROJECT_ID=$DEVSHELL_PROJECT_ID

gcloud services enable dataplex.googleapis.com bigqueryconnection.googleapis.com

bq mk --location=US --dataset ecommerce

bq mk --connection --location=US --project_id=$PROJECT_ID \
    --connection_type=CLOUD_RESOURCE customer_data_connection

CLOUD=$(bq show --format=prettyjson --connection $PROJECT_ID.US.customer_data_connection \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["cloudResource"]["serviceAccountId"])')

if [ -z "$CLOUD" ]; then
  echo "${RED}${BOLD}Failed to get connection service account${RESET}"
  exit 1
fi

gcloud projects add-iam-policy-binding $PROJECT_ID \
    --member="serviceAccount:$CLOUD" \
    --role="roles/storage.objectViewer" --quiet

sleep 15

bq mkdef --autodetect=true --source_format=CSV \
    --connection_id=$PROJECT_ID.US.customer_data_connection \
    gs://$PROJECT_ID-bucket/customer-online-sessions.csv > table_def.json

bq mk --location=US --table --external_table_definition=table_def.json \
    ecommerce.customer_online_sessions

cat > aspect_template.json << EOF
{
  "name": "sensitive_data_aspect",
  "type": "record",
  "recordFields": [
    {
      "name": "has_sensitive_data",
      "type": "bool",
      "index": 1,
      "annotations": { "displayName": "Has Sensitive Data" }
    },
    {
      "name": "sensitive_data_type",
      "type": "enum",
      "index": 2,
      "annotations": { "displayName": "Sensitive Data Type" },
      "enumValues": [
        { "name": "Location Info", "index": 1 },
        { "name": "Contact Info", "index": 2 },
        { "name": "None", "index": 3 }
      ]
    }
  ]
}
EOF

if ! gcloud dataplex aspect-types describe sensitive-data-aspect \
    --location=us --project=$PROJECT_ID >/dev/null 2>&1; then
  gcloud dataplex aspect-types create sensitive-data-aspect \
    --location=us \
    --display-name="Sensitive Data Aspect" \
    --metadata-template-file-name=aspect_template.json
fi

cat > aspect_file.json << EOF
{
  "$PROJECT_ID.us.sensitive-data-aspect": {
    "data": {
      "has_sensitive_data": true,
      "sensitive_data_type": "Location Info"
    }
  }
}
EOF

ENTRY_NAME="projects/$PROJECT_ID/locations/us/entryGroups/@bigquery/entries/bigquery.googleapis.com/projects/$PROJECT_ID/datasets/ecommerce/tables/customer_online_sessions"

APPLIED=false
for i in $(seq 1 6); do
  if gcloud dataplex entries update-aspects "$ENTRY_NAME" \
      --aspects=aspect_file.json --quiet; then
    APPLIED=true
    break
  fi
  echo "${YELLOW}Entry not ready, retrying ($i/6)...${RESET}"
  sleep 10
done

if [ "$APPLIED" != "true" ]; then
  echo "${RED}${BOLD}Failed to apply aspect to entry${RESET}"
  exit 1
fi

echo "${BG_RED}${BOLD}Congratulations For Completing The Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
