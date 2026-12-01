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

export ZONE=$(gcloud compute instances list alloydb-client --format 'csv[no-heading](zone)')
export REGION="${ZONE%-*}"
export PROJECT=$DEVSHELL_PROJECT_ID

echo "${CYAN}Creating cluster lab-cluster...${RESET}"
gcloud beta alloydb clusters create lab-cluster \
    --password=Change3Me \
    --network=peering-network \
    --region=$REGION \
    --project=$PROJECT

echo "${CYAN}Creating primary instance lab-instance...${RESET}"
gcloud beta alloydb instances create lab-instance \
    --instance-type=PRIMARY \
    --cpu-count=2 \
    --region=$REGION \
    --cluster=lab-cluster \
    --project=$PROJECT

ALLOYDB_IP=""
for i in $(seq 1 12); do
  ALLOYDB_IP=$(gcloud beta alloydb instances describe lab-instance \
      --cluster=lab-cluster --region=$REGION --project=$PROJECT \
      --format='value(ipAddress)' 2>/dev/null)
  [ -n "$ALLOYDB_IP" ] && break
  echo "${YELLOW}Waiting for instance IP... ($i/12)${RESET}"
  sleep 10
done

if [ -z "$ALLOYDB_IP" ]; then
  echo "${RED}${BOLD}Failed to get AlloyDB private IP${RESET}"
  exit 1
fi
echo "${GREEN}AlloyDB private IP: $ALLOYDB_IP${RESET}"

echo "${CYAN}Creating tables and loading data...${RESET}"
cat > /tmp/gsp395.sql <<'EOF_SQL'
DROP TABLE IF EXISTS departments;
DROP TABLE IF EXISTS countries;
DROP TABLE IF EXISTS regions;

CREATE TABLE regions (
    region_id bigint NOT NULL,
    region_name varchar(25)
);
ALTER TABLE regions ADD PRIMARY KEY (region_id);

CREATE TABLE countries (
    country_id char(2) NOT NULL,
    country_name varchar(40),
    region_id bigint
);
ALTER TABLE countries ADD PRIMARY KEY (country_id);

CREATE TABLE departments (
    department_id smallint NOT NULL,
    department_name varchar(30),
    manager_id integer,
    location_id smallint
);
ALTER TABLE departments ADD PRIMARY KEY (department_id);

INSERT INTO regions VALUES (1, 'Europe');
INSERT INTO regions VALUES (2, 'Americas');
INSERT INTO regions VALUES (3, 'Asia');
INSERT INTO regions VALUES (4, 'Middle East and Africa');

INSERT INTO countries VALUES ('IT', 'Italy', 1);
INSERT INTO countries VALUES ('JP', 'Japan', 3);
INSERT INTO countries VALUES ('US', 'United States of America', 2);
INSERT INTO countries VALUES ('CA', 'Canada', 2);
INSERT INTO countries VALUES ('CN', 'China', 3);
INSERT INTO countries VALUES ('IN', 'India', 3);
INSERT INTO countries VALUES ('AU', 'Australia', 3);
INSERT INTO countries VALUES ('ZW', 'Zimbabwe', 4);
INSERT INTO countries VALUES ('SG', 'Singapore', 3);

INSERT INTO departments VALUES (10, 'Administration', 200, 1700);
INSERT INTO departments VALUES (20, 'Marketing', 201, 1800);
INSERT INTO departments VALUES (30, 'Purchasing', 114, 1700);
INSERT INTO departments VALUES (40, 'Human Resources', 203, 2400);
INSERT INTO departments VALUES (50, 'Shipping', 121, 1500);
INSERT INTO departments VALUES (60, 'IT', 103, 1400);
EOF_SQL

gcloud compute scp /tmp/gsp395.sql alloydb-client:/tmp/gsp395.sql \
    --project=$PROJECT --zone=$ZONE --quiet

gcloud compute ssh alloydb-client --project=$PROJECT --zone=$ZONE --quiet \
    --command="export PGPASSWORD=Change3Me; echo '$ALLOYDB_IP' > alloydbip.txt; psql -h '$ALLOYDB_IP' -U postgres -v ON_ERROR_STOP=1 -f /tmp/gsp395.sql"

echo "${CYAN}Creating read pool instance lab-instance-rp1...${RESET}"
gcloud beta alloydb instances create lab-instance-rp1 \
    --instance-type=READ_POOL \
    --cpu-count=2 \
    --read-pool-node-count=2 \
    --region=$REGION \
    --cluster=lab-cluster \
    --project=$PROJECT

echo "${CYAN}Creating backup lab-backup...${RESET}"
gcloud beta alloydb backups create lab-backup \
    --cluster=lab-cluster \
    --region=$REGION \
    --project=$PROJECT

echo "${BG_RED}${BOLD}Congratulations For Completing The Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
