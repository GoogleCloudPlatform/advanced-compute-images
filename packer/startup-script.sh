#!/bin/bash
# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

set -e
set -o pipefail


DEBUG_LOG="/var/log/packer-setup-debug.log"
# Main setup log for "non-noisy" output (clean logs + ansible)
MAIN_LOG="/var/log/packer-setup.log"

OS_ID=$(awk -F= '$1 == "ID" { gsub(/^"|"$/, "", $2); print $2 }' /etc/os-release)
OS_VERSION_ID=$(awk -F= '$1 == "VERSION_ID" { gsub(/^"|"$/, "", $2); print $2 }' /etc/os-release | cut -d. -f1)
echo "The OS ID is: ${OS_ID} (${OS_VERSION_ID})"

# Version Pinning & Path Configurations
if [[ "${OS_ID}" == "rocky" && "${OS_VERSION_ID}" == "8" ]]; then
  # Rocky 8 uses Python 3.6 as system python, requiring Ansible 4.10.0 pinned to python3.6
  ANSIBLE_VERSION="4.10.0"
  PYTHON_CMD="python3.6"
elif [[ "${OS_ID}" == "rocky" && "${OS_VERSION_ID}" == "9" ]]; then
  ANSIBLE_VERSION="12.2.0"
  PYTHON_CMD="python3.11"
elif [[ "${OS_ID}" == "ubuntu" && "${OS_VERSION_ID}" == "22" ]]; then
  # Ubuntu 22.04 ships Python 3.10 as system python3, while Ansible 12.2.0
  # (ansible-core >= 2.19) requires Python >= 3.11 on the controller.
  ANSIBLE_VERSION="12.2.0"
  PYTHON_CMD="python3.11"
elif [[ "${OS_ID}" == "ubuntu" && "${OS_VERSION_ID}" == "24" ]]; then
  ANSIBLE_VERSION="12.2.0"
  PYTHON_CMD="python3"
else
  ANSIBLE_VERSION="8.7.0"
  PYTHON_CMD="python3"
fi
echo "Pinned Ansible version: ${ANSIBLE_VERSION}"
ANSIBLE_VENV_DIR="/opt/ansible-venv"

# Helper function to print clean, tagged logs to the console AND main log file
function log_setup() {
  local msg="[PACKER-SETUP] $1"
  echo "$msg"
  echo "$msg" >> "$MAIN_LOG"
}

function update_metadata_status() {
  local status="$1"
  local zone
  zone=$(curl -H "Metadata-Flavor: Google" "http://metadata.google.internal/computeMetadata/v1/instance/zone" -s | awk -F/ '{print $NF}')
  local name
  name=$(hostname)
  gcloud compute instances add-metadata "$name" --zone="$zone" --metadata=startup-script-status="$status" >/dev/null 2>&1 || log_setup "Warning: Failed to update metadata status to '$status'."
}

function signal_packer_completion() {
  log_setup "Signaling completion to Packer..."
  update_metadata_status "done"
}

# --- Wait for Apt Locks ---
function wait_for_apt_locks() {
  log_setup "Checking for system apt/dpkg locks..."
  while fuser /var/lib/dpkg/lock >/dev/null 2>&1 || \
        fuser /var/lib/apt/lists/lock >/dev/null 2>&1 || \
        fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; do
    log_setup "Locked: Waiting for other system apt processes to finish..."
    sleep 5
  done
  log_setup "Locks acquired. Proceeding."
}
# --- Wait for Dnf Locks ----
function wait_for_dnf_locks() {
  # Check for common DNF/YUM/RPM lock files. fuser will exit 0 if files are locked.
  while fuser /var/lib/dnf/* >/dev/null 2>&1 || \
        fuser /var/lib/rpm/* >/dev/null 2>&1; do
    log_setup "Locked: Waiting for other system dnf/rpm processes to finish..."
    sleep 5
  done
  log_setup "Locks released. Proceeding."
}

# --- Apt Install Ansible ---
function install_ansible_using_apt(){
  local apt_pkgs=(software-properties-common python3-pip python3-venv python3-full)
  if [[ "${OS_ID}" == "ubuntu" && "${OS_VERSION_ID}" == "22" ]]; then
    apt_pkgs+=(python3.11 python3.11-venv)
  fi
  dpkg --configure -a || true
  apt-get update && \
  apt-get install -f -y && \
  apt-get install -y "${apt_pkgs[@]}" && \
  ${PYTHON_CMD} -m venv "${ANSIBLE_VENV_DIR}" && \
  "${ANSIBLE_VENV_DIR}/bin/pip" install --upgrade pip setuptools wheel && \
  "${ANSIBLE_VENV_DIR}/bin/pip" install "ansible==${ANSIBLE_VERSION}"
}

# -- Dnf Install Ansible ---
function install_ansible_using_dnf(){
  local dnf_pkgs=(epel-release python3 python3-pip perl-devel gcc make libffi-devel)
  if [[ "${OS_ID}" == "rocky" && "${OS_VERSION_ID}" == "9" ]]; then
    dnf_pkgs+=(python3.11 python3.11-pip)
  fi
  if [[ "${OS_ID}" == "rocky" ]]; then
    # gcc pulls in glibc-devel -> kernel-headers; name the running base kernel's headers so dnf
    # does not install a newer kernel-headers.
    dnf_pkgs+=("kernel-headers-$(uname -r)")
  fi
  rm -f /etc/yum.repos.d/parallelstore*.repo >> "$DEBUG_LOG" 2>&1 || true
  dnf clean all >> "$DEBUG_LOG" 2>&1 && \
  dnf makecache --refresh >> "$DEBUG_LOG" 2>&1 && \
  dnf install -y "${dnf_pkgs[@]}" >> "$DEBUG_LOG" 2>&1 && \
  ${PYTHON_CMD} -m venv "${ANSIBLE_VENV_DIR}" >> "$DEBUG_LOG" 2>&1 && \
  "${ANSIBLE_VENV_DIR}/bin/pip" install --upgrade pip setuptools wheel >> "$DEBUG_LOG" 2>&1 && \
  "${ANSIBLE_VENV_DIR}/bin/pip" install "ansible==${ANSIBLE_VERSION}" >> "$DEBUG_LOG" 2>&1
}

log_setup "--- STARTING PACKER SETUP ---"

# 1. Wait for apt lock / cloud-init if available
if [[ -x "/usr/bin/cloud-init" ]]; then
  /usr/bin/cloud-init status --wait > "$DEBUG_LOG" 2>&1
fi

log_setup "Installing Ansible and dependencies (this may take a moment)..."

# 1. Wait for locks and install Ansible and its dependencies
if ! (
  if [[ "${OS_ID}" == "ubuntu" ]]; then
    wait_for_apt_locks
    export DEBIAN_FRONTEND=noninteractive
    install_ansible_using_apt
  else
    wait_for_dnf_locks
    install_ansible_using_dnf
  fi
) >> "$DEBUG_LOG" 2>&1; then
  log_setup "CRITICAL ERROR: Installation failed."
  log_setup "Dumping the last 50 lines of the debug log for troubleshooting:"
  echo "------------------ DEBUG LOG START ------------------"
  tail -n 50 "$DEBUG_LOG"
  echo "------------------ DEBUG LOG END ------------------"
  # Signal failure to GCE metadata
  update_metadata_status "failed"
  echo "PACKER_BUILD_FAILURE"
  exit 1
fi

# 2. Retrieve and Extract Ansible Bundle
log_setup "Retrieving and extracting Ansible bundle..."
mkdir /tmp/ansible
if ! curl -H "Metadata-Flavor: Google" "http://metadata.google.internal/computeMetadata/v1/instance/attributes/ansible-bundle-base64" -s -f | base64 -d | tar -xzf - -C /tmp/ansible; then
  log_setup "CRITICAL ERROR: Failed to decode or extract Ansible bundle."
  update_metadata_status "failed"
  echo "PACKER_BUILD_FAILURE"
  exit 1
fi
curl -H "Metadata-Flavor: Google" "http://metadata.google.internal/computeMetadata/v1/instance/attributes/extra-vars-content" > /tmp/extra-vars.json
# log_setup "Listing extracted files in /tmp/ansible:"
# ls -R /tmp/ansible | tee -a "$MAIN_LOG"

# 3. Run Ansible
log_setup "--- RUNNING ANSIBLE ---"
ANSIBLE_START_TIME=$(date +%s)
ln -sf "${ANSIBLE_VENV_DIR}/bin/ansible" /usr/bin/ansible
ln -sf "${ANSIBLE_VENV_DIR}/bin/ansible-playbook" /usr/bin/ansible-playbook
ln -sf "${ANSIBLE_VENV_DIR}/bin/ansible-galaxy" /usr/bin/ansible-galaxy
pushd /tmp/ansible
ANSIBLE_EXIT_CODE=0
"${ANSIBLE_VENV_DIR}/bin/ansible-playbook" -i 'localhost,' -c local playbook.yaml --extra-vars "@/tmp/extra-vars.json" || ANSIBLE_EXIT_CODE=$?
popd
ANSIBLE_END_TIME=$(date +%s)
log_setup "Ansible finished in $((ANSIBLE_END_TIME - ANSIBLE_START_TIME)) seconds."

function run_cleanup() {
  log_setup "--- Running Final Cleanup Script ---"
  local build_user="packer"
  # Scope removal of the build virtual environment and symlinks strictly to Rocky 8.
  # On Rocky 8, leaving /usr/bin/ansible-playbook symlinked to /opt/ansible-venv
  # (Ansible 4.10.0 on Python 3.6) causes Cluster Toolkit's install_ansible.sh
  # to skip updating the symlink while setting interpreter_python to Python 3.12,
  # breaking configure-ssh.yml. Other OSes retain /opt/ansible-venv on the image.
  if [[ "${OS_ID}" == "rocky" && "${OS_VERSION_ID}" == "8" ]]; then
    if [[ -d "${ANSIBLE_VENV_DIR}" ]]; then
      log_setup "Removing virtual environment ${ANSIBLE_VENV_DIR}..."
      rm -rf "${ANSIBLE_VENV_DIR}"
      rm -f /usr/bin/ansible /usr/bin/ansible-playbook /usr/bin/ansible-galaxy
    fi
  fi
  # Truncate major logs
  truncate -s 0 /var/log/syslog
  truncate -s 0 /var/log/auth.log
  # Remove other log files
  find /var/log -type f \( -name "*.log" -o -name "*.1" -o -name "*.gz" \) -delete
  # Remove bash history
  find / -xdev -type f -name ".bash_history" -delete 2>/dev/null || true
  # Remove SSH keys
  rm -f /root/.ssh/authorized_keys
  rm -f "/home/${build_user}/.ssh/authorized_keys"
  # Clean temp directories, leaving Ansible's own temp files untouched for now
  find /tmp /var/tmp -mindepth 1 ! -name 'ansible_*' -delete
  sync
  log_setup "--- Cleanup Complete ---"
}

# 4. Signal Completion
if [ $ANSIBLE_EXIT_CODE -eq 0 ]; then
  log_setup "Packer build steps completed successfully."
  echo "PACKER_BUILD_SUCCESS"
  run_cleanup
  signal_packer_completion
else
  log_setup "Packer build steps completed unsuccessfully."
  # Signal failure to GCE metadata
  update_metadata_status "failed"
  echo "PACKER_BUILD_FAILURE"
fi
