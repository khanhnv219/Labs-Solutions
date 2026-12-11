#!/bin/bash
# GSP004 - Creating a Persistent Disk

BLACK=$(tput setaf 0); RED=$(tput setaf 1); GREEN=$(tput setaf 2)
YELLOW=$(tput setaf 3); CYAN=$(tput setaf 6); WHITE=$(tput setaf 7)
BOLD=$(tput bold); RESET=$(tput sgr0)

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
info() { echo "${CYAN}[..]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; exit 1; }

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

echo "${YELLOW}${BOLD}Starting${RESET}" "${GREEN}${BOLD}GSP004${RESET}"

export PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
export DEVSHELL_PROJECT_ID="${DEVSHELL_PROJECT_ID:-$PROJECT_ID}"
echo
echo "${YELLOW}${BOLD}Enter value from lab connection details:${RESET}"
prompt_if_empty ZONE "${CYAN}${BOLD}ZONE${RESET}" "us-central1-a"
export REGION="${REGION:-${ZONE%-*}}"

gcloud config set compute/zone "${ZONE}" --quiet
gcloud config set compute/region "${REGION}" --quiet
info "ZONE=${ZONE}"

if ! gcloud compute instances describe gcelab --zone="${ZONE}" >/dev/null 2>&1; then
  gcloud compute instances create gcelab \
    --zone="${ZONE}" \
    --machine-type=e2-standard-2 \
    --image-family=debian-12 \
    --image-project=debian-cloud \
    && ok "gcelab" || exit 1
else
  info "gcelab exists"
fi

if ! gcloud compute disks describe mydisk --zone="${ZONE}" >/dev/null 2>&1; then
  gcloud compute disks create mydisk --size=200GB --zone="${ZONE}" \
    && ok "mydisk" || exit 1
else
  info "mydisk exists"
fi

gcloud compute instances attach-disk gcelab --disk mydisk --zone="${ZONE}" --quiet 2>/dev/null || true

cat > /tmp/prepare_disk_gsp004.sh <<'EOF'
set -e
DISK=/dev/disk/by-id/google-persistent-disk-1
if [ ! -e "$DISK" ]; then
  DISK=/dev/disk/by-id/scsi-0Google_PersistentDisk_persistent-disk-1
fi
sudo mkdir -p /mnt/mydisk
if ! sudo blkid "$DISK" >/dev/null 2>&1; then
  sudo mkfs.ext4 -F -E lazy_itable_init=0,lazy_journal_init=0,discard "$DISK"
fi
sudo mount -o discard,defaults "$DISK" /mnt/mydisk
FSTAB_LINE="$DISK /mnt/mydisk ext4 defaults 1 1"
if ! grep -qF "$DISK" /etc/fstab 2>/dev/null; then
  echo "$FSTAB_LINE" | sudo tee -a /etc/fstab >/dev/null
fi
ls -l /dev/disk/by-id/ | head -20
df -h /mnt/mydisk
EOF

gcloud compute scp /tmp/prepare_disk_gsp004.sh gcelab:/tmp/prepare_disk.sh \
  --zone="${ZONE}" --quiet

gcloud compute ssh gcelab --zone="${ZONE}" --quiet \
  --command="bash /tmp/prepare_disk.sh" \
  && ok "disk mounted and fstab updated" || exit 1

echo "${GREEN}${BOLD}Congratulations For Completing The Lab !!!${RESET}"