#! /bin/bash
set -Eeuo pipefail
trap 'log "ERROR" "Command failed at line $LINENO (exit $?)"' ERR

LOGFILE="/var/log/vault-cloud-init.log"
SYSTEMD_DIR="${systemd_dir}"
VAULT_DIR_CONFIG="${vault_dir_config}"
VAULT_DIR_TLS="${vault_dir_config}/tls"
VAULT_DIR_DATA="${vault_dir_home}/data"
VAULT_DIR_LICENSE="${vault_dir_home}/license"
VAULT_DIR_PLUGINS="${vault_dir_home}/plugins"
VAULT_DIR_LOGS="${vault_dir_logs}"
VAULT_DIR_BIN="${vault_dir_bin}"
VAULT_USER="${vault_user_name}"
VAULT_GROUP="${vault_group_name}"
VM_DOMAIN_SUFFIX="${vm_domain_suffix}"
PRODUCT="vault"
VAULT_VERSION="${vault_version}"
VERSION=$VAULT_VERSION
REQUIRED_PACKAGES="unzip openssl"
ADDITIONAL_PACKAGES="${additional_package_names}"
VAULT_CLIENT_ID="${vault_azure_client_id}"

function log {
  local level="$1"
  local message="$2"
  local timestamp=$(date +"%Y-%m-%d %H:%M:%S")
  local log_entry="$timestamp [$level] - $message"

  echo "$log_entry" | tee -a "$LOGFILE"
}

function determine_os_distro {
  local os_distro_name=$(grep "^NAME=" /etc/os-release | cut -d"\"" -f2)

  case "$os_distro_name" in
    "Ubuntu"*)
      os_distro="ubuntu"
      ;;
    "CentOS Linux"*)
      os_distro="centos"
      ;;
    "Red Hat"*)
      os_distro="rhel"
      ;;
    *)
      log "ERROR" "'$os_distro_name' is not a supported Linux OS distro for BOUNDARY."
      exit_script 1
			;;
  esac

  echo "$os_distro"
}

function detect_architecture {
  local ARCHITECTURE=""
  local OS_ARCH_DETECTED=$(uname -m)

  case "$OS_ARCH_DETECTED" in
    "x86_64"*)
      ARCHITECTURE="linux_amd64"
      ;;
    "aarch64"*)
      ARCHITECTURE="linux_arm64"
      ;;
		"arm"*)
      ARCHITECTURE="linux_arm"
			;;
    *)
      log "ERROR" "Unsupported architecture detected: '$OS_ARCH_DETECTED'. "
		  exit_script 1
			;;
  esac

  echo "$ARCHITECTURE"

}


function install_azcli() {
  local OS_DISTRO="$1"
  local OS_MAJOR_VERSION=$(grep "^VERSION_ID=" /etc/os-release | cut -d"\"" -f2 | cut -d"." -f1)
	log "INFO" "Detected OS major version: $OS_MAJOR_VERSION"

  if command -v az > /dev/null; then
    log "INFO" "Detected 'az' (azure-cli) is already installed. Skipping."
  else
    if [[ "$OS_DISTRO" == "ubuntu" ]]; then
      log "INFO" "Installing Azure CLI for Ubuntu."
      curl -sL https://aka.ms/InstallAzureCLIDeb | bash
    elif [[ "$OS_DISTRO" == "rhel" || "$OS_DISTRO" == "centos" ]]; then
      log "INFO" "Installing Azure CLI for RHEL $OS_MAJOR_VERSION."
      rpm --import https://packages.microsoft.com/keys/microsoft.asc
      rpm -Uvh --quiet https://packages.microsoft.com/config/rhel/$OS_MAJOR_VERSION/packages-microsoft-prod.rpm
      dnf install -y --disablerepo='*rhui*' --nobest azure-cli
    fi
  fi
}

function prepare_disk() {
  local device_name="$1"
  log "DEBUG" "prepare_disk - device_name; $${device_name}"

  local device_mountpoint="$2"
  log "DEBUG" "prepare_disk - device_mountpoint; $${device_mountpoint}"

  local device_label="$3"
  log "DEBUG" "prepare_disk - device_label; $${device_label}"

	sleep 20
  # Azure presents managed data disks differently across VM families:
  # - SCSI path: /dev/disk/azure/scsi1/lunX
  # - NVMe path: /dev/disk/azure/data/by-lun/X
  # Support both so cloud-init works on older and newer SKUs.
  local lun_index="$${device_name#lun}"
  local candidate_paths=(
    "/dev/disk/azure/data/by-lun/$${lun_index}"
    "/dev/disk/azure/scsi1/lun$${lun_index}"
    "/dev/disk/azure/scsi1/$${device_name}"
  )
  local device_id=""

  for attempt in {1..12}; do
    udevadm settle --timeout=5 >/dev/null 2>&1 || true
    for candidate in "$${candidate_paths[@]}"; do
      if [[ -e "$${candidate}" ]]; then
        device_id=$(readlink -f "$${candidate}")
        if [[ -b "$${device_id}" ]]; then
          break 2
        fi
      fi
    done
    sleep 5
  done

  if [[ -z "$${device_id}" ]]; then
    log "DEBUG" "prepare_disk - Azure disk symlink not found, falling back to lsblk scan."
    # Two-pass scan:
    #   Pass 1: first disk with no mounts AND no existing filesystem (fresh data disk).
    #   Pass 2: first disk with no mounts but with a filesystem (handles previously-formatted
    #           data disks; avoids selecting the OS disk which always has mounts).
    # Root-on-LVM (common on RHEL 9) makes PKNAME lookups unreliable, so we use
    # mountpoint presence as the only OS-disk signal.
    local unmounted_formatted=""
    while read -r candidate; do
      [[ -z "$${candidate}" ]] && continue
      # Skip any disk that has mounted filesystems (catches OS disk regardless of LVM/plain).
      if lsblk -no MOUNTPOINT "$${candidate}" 2>/dev/null | grep -qv '^[[:space:]]*$'; then
        continue
      fi
      if ! blkid "$${candidate}" &>/dev/null; then
        # Unformatted, unmounted — ideal data disk candidate.
        device_id="$${candidate}"
        break
      fi
      # Formatted but unmounted — keep as fallback (temp disk may also match, so prefer above).
      [[ -z "$${unmounted_formatted}" ]] && unmounted_formatted="$${candidate}"
    done < <(lsblk -dpno NAME,TYPE | awk '$2 == "disk" { print $1 }')

    # Fall back to first formatted-but-unmounted disk if no unformatted disk was found.
    if [[ -z "$${device_id}" && -n "$${unmounted_formatted}" ]]; then
      device_id="$${unmounted_formatted}"
    fi
  fi

  log "DEBUG" "prepare_disk - device_id; $${device_id}"
	if [[ -z "$${device_id}" ]]; then
    log "ERROR" "No disk device found attached to device $${device_name}"
    exit_script 1
  fi

  mkdir $device_mountpoint

  # exclude quotes on device_label or formatting will fail
  mkfs.ext4 -m 0 -E lazy_itable_init=0,lazy_journal_init=0 -L $device_label $${device_id}

  echo "LABEL=$device_label $device_mountpoint ext4 defaults 0 2" >> /etc/fstab

  mount -a
}

function install_packages() {
  local os_distro="$1"

  if [[ "$os_distro" == "ubuntu" ]]; then
    apt-get update -y
    apt-get install -y $REQUIRED_PACKAGES $ADDITIONAL_PACKAGES
  elif [[ "$os_distro" == "centos" ]] || [[ "$os_distro" == "rhel" ]]; then
    dnf install -y $REQUIRED_PACKAGES $ADDITIONAL_PACKAGES
  else
    log "ERROR" "Unable to determine package manager"
  fi
}

# scrape_vm_info gets the required information needed from the cloud's API
function scrape_vm_info {
  # https://docs.microsoft.com/en-us/azure/virtual-machines/linux/instance-metadata-service?tabs=linux
  SUBSCRIPTION_ID=$(curl -s -H Metadata:true "http://169.254.169.254/metadata/instance/compute/subscriptionId?api-version=2021-02-01&format=text")
  SCALE_SET_NAME=$(curl -s -H Metadata:true "http://169.254.169.254/metadata/instance/compute/vmScaleSetName?api-version=2021-02-01&format=text")
  RESOURCE_GROUP_NAME=$(curl -s -H Metadata:true "http://169.254.169.254/metadata/instance/compute/resourceGroupName?api-version=2021-02-01&format=text")
  NODE_NAME=$(curl -s -H Metadata:true 'http://169.254.169.254/metadata/instance/compute/osProfile/computerName?api-version=2023-11-15&format=text')
  AVAILABILITY_ZONE=$(curl -s -H Metadata:true 'http://169.254.169.254/metadata/instance/compute/zone?api-version=2023-11-15&format=text')
}

# user_create creates a dedicated linux user for Vault
function user_group_create {
  # Create the dedicated as a system group
  sudo groupadd --system $VAULT_GROUP

  # Create a dedicated user as a system user
  sudo useradd --system -m -d $VAULT_DIR_CONFIG -g $VAULT_GROUP $VAULT_USER
}

# directory_creates creates the necessary directories for Vault
function directory_create {
  # Define all directories needed as an array
  directories=( $VAULT_DIR_CONFIG $VAULT_DIR_DATA $VAULT_DIR_PLUGINS $VAULT_DIR_TLS $VAULT_DIR_LICENSE $VAULT_DIR_LOGS )

  # Loop through each item in the array; create the directory and configure permissions
  for directory in "$${directories[@]}"; do
    mkdir -p $directory
    sudo chown $VAULT_USER:$VAULT_GROUP $directory
    sudo chmod 750 $directory
  done
}

function checksum_verify {
  local OS_ARCH="$1"

  # https://www.hashicorp.com/en/trust/security
  # checksum_verify downloads the $$PRODUCT binary and verifies its integrity
  log "INFO" "Verifying the integrity of the $${PRODUCT} binary."
  export GNUPGHOME=./.gnupg
  log "INFO" "Importing HashiCorp GPG key."
  sudo curl -s https://www.hashicorp.com/.well-known/pgp-key.txt | gpg --import

	log "INFO" "Downloading $${PRODUCT} binary"
  sudo curl -Os https://releases.hashicorp.com/"$${PRODUCT}"/"$${VERSION}"/"$${PRODUCT}"_"$${VERSION}"_"$${OS_ARCH}".zip
	log "INFO" "Downloading $${PRODUCT}  Enterprise binary checksum files"
  sudo curl -Os https://releases.hashicorp.com/"$${PRODUCT}"/"$${VERSION}"/"$${PRODUCT}"_"$${VERSION}"_SHA256SUMS
	log "INFO" "Downloading $${PRODUCT}  Enterprise binary checksum signature file"
  sudo curl -Os https://releases.hashicorp.com/"$${PRODUCT}"/"$${VERSION}"/"$${PRODUCT}"_"$${VERSION}"_SHA256SUMS.sig
  log "INFO" "Verifying the signature file is untampered."
  gpg --verify "$${PRODUCT}"_"$${VERSION}"_SHA256SUMS.sig "$${PRODUCT}"_"$${VERSION}"_SHA256SUMS
	if [[ $? -ne 0 ]]; then
		log "ERROR" "Gpg verification failed for SHA256SUMS."
		exit_script 1
	fi
  if [ -x "$(command -v sha256sum)" ]; then
		log "INFO" "Using sha256sum to verify the checksum of the $${PRODUCT} binary."
		sha256sum -c "$${PRODUCT}"_"$${VERSION}"_SHA256SUMS --ignore-missing
	else
		log "INFO" "Using shasum to verify the checksum of the $${PRODUCT} binary."
		shasum -a 256 -c "$${PRODUCT}"_"$${VERSION}"_SHA256SUMS --ignore-missing
	fi
	if [[ $? -ne 0 ]]; then
		log "ERROR" "Checksum verification failed for the $${PRODUCT} binary."
		exit_script 1
	fi

	log "INFO" "Checksum verification passed for the $${PRODUCT} binary."

	log "INFO" "Removing the downloaded files to clean up"
	sudo rm -f "$${PRODUCT}"_"$${VERSION}"_SHA256SUMS "$${PRODUCT}"_"$${VERSION}"_SHA256SUMS.sig

}

# install_vault_binary downloads the Vault binary and puts it in dedicated bin directory
function install_vault_binary {
  local OS_ARCH="$1"

  log "INFO" "Deploying Vault Enterprise binary to $VAULT_DIR_BIN unzip and set permissions"
  sudo unzip "$${PRODUCT}"_"$${VAULT_VERSION}"_"$${OS_ARCH}".zip  vault -d $VAULT_DIR_BIN
  sudo unzip "$${PRODUCT}"_"$${VAULT_VERSION}"_"$${OS_ARCH}".zip -x vault -d $VAULT_DIR_LICENSE
  sudo rm -f "$${PRODUCT}"_"$${VAULT_VERSION}"_"$${OS_ARCH}".zip

	log "INFO" "Deploying Vault $VAULT_DIR_BIN set permissions"
  sudo chmod 0755 $VAULT_DIR_BIN/vault
  sudo chown $VAULT_USER:$VAULT_GROUP $VAULT_DIR_BIN/vault

  log "INFO" "Deploying Vault create symlink "
  sudo ln -sf $VAULT_DIR_BIN/vault /usr/local/bin/vault

  log "INFO" "Vault binary installed successfully at $VAULT_DIR_BIN/vault"
}

function install_vault_plugins {
  %{ for p in vault_plugin_urls ~}
  sudo curl -s --output-dir $VAULT_DIR_PLUGINS -O ${p}
  sudo unzip -o $VAULT_DIR_PLUGINS/$(basename ${p}) -d $VAULT_DIR_PLUGINS
  rm $VAULT_DIR_PLUGINS/$(basename ${p})
  chown 0700 $VAULT_DIR_PLUGINS/$(basename ${p} | cut -d '_' -f 1)
  %{ endfor ~}

  chmod 0700 $VAULT_DIR_PLUGINS
  sudo chown -R $VAULT_USER:$VAULT_GROUP $VAULT_DIR_PLUGINS
}

# retrieve_tls_secret_from_kv streams a Key Vault secret into an owner-only (umask 077) file without
# holding the value in a shell variable. Secrets stored base64-encoded are decoded; plain PEM is
# written as-is. The caller hands ownership to the Vault user.
function retrieve_tls_secret_from_kv {
  local SECRET_ID="$1"
  local DESTINATION_PATH="$2"
  local RAW_PATH="$DESTINATION_PATH.raw"

  (
    umask 077
    az keyvault secret show --id "$SECRET_ID" --query value --output tsv > "$RAW_PATH"

    if base64 -d "$RAW_PATH" > "$DESTINATION_PATH" 2>/dev/null && grep -q -- "-----BEGIN " "$DESTINATION_PATH"; then
      rm -f "$RAW_PATH"
    else
      mv -f "$RAW_PATH" "$DESTINATION_PATH"
    fi
  )
}

function retrieve_certs_from_kv() {
  log "INFO" "Retrieving TLS certificate '${vault_tls_cert_keyvault_secret_id}' from Key Vault."
  retrieve_tls_secret_from_kv "${vault_tls_cert_keyvault_secret_id}" "$VAULT_DIR_TLS/cert.pem"
  echo $'\n' >> $VAULT_DIR_TLS/cert.pem

  log "INFO" "Retrieving TLS private key '${vault_tls_privkey_keyvault_secret_id}' from Key Vault."
  retrieve_tls_secret_from_kv "${vault_tls_privkey_keyvault_secret_id}" "$VAULT_DIR_TLS/key.pem"

%{ if vault_tls_ca_bundle_keyvault_secret_id != "NONE" ~}
  log "INFO" "Retrieving TLS CA bundle '${vault_tls_ca_bundle_keyvault_secret_id}' from Key Vault."
  retrieve_tls_secret_from_kv "${vault_tls_ca_bundle_keyvault_secret_id}" "$VAULT_DIR_TLS/ca.pem"
%{ endif ~}

  log "INFO" "Setting certificate file permissions and ownership"
  sudo chown $VAULT_USER:$VAULT_GROUP $VAULT_DIR_TLS/*
  sudo chmod 600 $VAULT_DIR_TLS/*.pem
}

# check_cert_algorithms logs the key algorithm, key size or curve, and signature algorithm of every
# certificate in a PEM file, and counts each one below CNSA 1.0 in TLS_FINDINGS. Only public
# certificate data is read.
function check_cert_algorithms {
  local PEM_PATH="$1"
  local LABEL="$2"
  local WORK_DIR CERT_FILE CERT_TEXT SUBJECT KEY_ALG KEY_BITS CURVE SIG_ALG
  local CERT_COUNT=0

  WORK_DIR=$(mktemp -d)
  awk -v dir="$WORK_DIR" '/-----BEGIN CERTIFICATE-----/ { n++; p = 1 } p { print > (dir "/cert-" n ".pem") } /-----END CERTIFICATE-----/ { p = 0 }' "$PEM_PATH"

  for CERT_FILE in "$WORK_DIR"/cert-*.pem; do
    [[ -e "$CERT_FILE" ]] || continue
    CERT_COUNT=$((CERT_COUNT + 1))
    CERT_TEXT="$CERT_FILE.txt"

    if ! openssl x509 -in "$CERT_FILE" -noout -text > "$CERT_TEXT" 2>/dev/null; then
      log "WARNING" "$LABEL: certificate $CERT_COUNT could not be parsed by openssl."
      TLS_FINDINGS=$((TLS_FINDINGS + 1))
      continue
    fi

    SUBJECT=$(openssl x509 -in "$CERT_FILE" -noout -subject)
    KEY_ALG=$(awk -F': ' '/Public Key Algorithm:/ && !f { print $2; f = 1 }' "$CERT_TEXT")
    KEY_BITS=$(awk -F'[()]' '/Public-Key:/ && !f { split($2, a, " "); print a[1]; f = 1 }' "$CERT_TEXT")
    CURVE=$(awk -F': ' '/ASN1 OID:/ && !f { print $2; f = 1 }' "$CERT_TEXT")
    SIG_ALG=$(awk -F': ' '/Signature Algorithm:/ && !f { print $2; f = 1 }' "$CERT_TEXT")
    log "INFO" "$LABEL: certificate $CERT_COUNT ($SUBJECT) key algorithm '$KEY_ALG', key size '$KEY_BITS', curve '$CURVE', signature algorithm '$SIG_ALG'."

    case "$KEY_ALG" in
      rsaEncryption|rsassaPss)
        if [[ ! "$KEY_BITS" =~ ^[0-9]+$ ]] || (( KEY_BITS < 3072 )); then
          log "WARNING" "$LABEL: certificate $CERT_COUNT uses an RSA key of $${KEY_BITS:-unknown} bits. CNSA 1.0 requires at least 3072 bits."
          TLS_FINDINGS=$((TLS_FINDINGS + 1))
        fi
        ;;
      id-ecPublicKey)
        if [[ "$CURVE" != "secp384r1" && "$CURVE" != "secp521r1" ]]; then
          log "WARNING" "$LABEL: certificate $CERT_COUNT uses EC curve '$CURVE'. CNSA 1.0 requires P-384 (secp384r1) or P-521 (secp521r1)."
          TLS_FINDINGS=$((TLS_FINDINGS + 1))
        fi
        ;;
      ED25519|ED448)
        log "WARNING" "$LABEL: certificate $CERT_COUNT uses an $KEY_ALG key. The NSA post-quantum advisory lists EdDSA for removal."
        TLS_FINDINGS=$((TLS_FINDINGS + 1))
        ;;
      *)
        log "INFO" "$LABEL: certificate $CERT_COUNT key algorithm '$KEY_ALG' is not evaluated by this check."
        ;;
    esac

    case "$${SIG_ALG,,}" in
      *sha1*|*md5*)
        log "WARNING" "$LABEL: certificate $CERT_COUNT is signed with '$SIG_ALG'. SHA-1 and MD5 signatures do not meet CNSA 1.0."
        TLS_FINDINGS=$((TLS_FINDINGS + 1))
        ;;
    esac
  done

  if [[ "$CERT_COUNT" -eq 0 ]]; then
    log "WARNING" "$LABEL: no PEM certificates found in '$PEM_PATH'."
    TLS_FINDINGS=$((TLS_FINDINGS + 1))
  fi

  rm -rf "$WORK_DIR"
}

# check_key_matches_cert compares SHA-256 digests of the certificate's public key and the public key
# derived from the private key. The private key itself is never printed.
function check_key_matches_cert {
  local CERT_PATH="$1"
  local KEY_PATH="$2"
  local CERT_PUB_DIGEST KEY_PUB_DIGEST

  if ! CERT_PUB_DIGEST=$(openssl x509 -in "$CERT_PATH" -noout -pubkey 2>/dev/null | openssl sha256) ||
    ! KEY_PUB_DIGEST=$(openssl pkey -in "$KEY_PATH" -passin pass: -pubout 2>/dev/null | openssl sha256); then
    log "WARNING" "Unable to compare the TLS private key with the TLS certificate."
    TLS_FINDINGS=$((TLS_FINDINGS + 1))
  elif [[ "$CERT_PUB_DIGEST" != "$KEY_PUB_DIGEST" ]]; then
    log "WARNING" "The TLS private key does not match the public key in the TLS certificate."
    TLS_FINDINGS=$((TLS_FINDINGS + 1))
  else
    log "INFO" "The TLS private key matches the TLS certificate."
  fi
}

# check_tls_material checks the TLS certificate, its chain and the CA bundle against CNSA 1.0 key and
# signature requirements. Findings are logged as warnings, or stop the script before Vault starts when
# vault_tls_enforce_strong_keys is true.
function check_tls_material {
  TLS_FINDINGS=0

  if [[ -z "$(command -v openssl)" ]]; then
    log "WARNING" "openssl is not installed. Unable to check TLS certificate algorithms."
    TLS_FINDINGS=1
  else
    check_cert_algorithms "$VAULT_DIR_TLS/cert.pem" "TLS certificate"
    check_key_matches_cert "$VAULT_DIR_TLS/cert.pem" "$VAULT_DIR_TLS/key.pem"
%{ if vault_tls_ca_bundle_keyvault_secret_id != "NONE" ~}
    check_cert_algorithms "$VAULT_DIR_TLS/ca.pem" "CA bundle"
%{ endif ~}
  fi

  if [[ "$TLS_FINDINGS" -eq 0 ]]; then
    log "INFO" "TLS certificate checks passed."
  else
%{ if vault_tls_enforce_strong_keys ~}
    log "ERROR" "TLS certificate checks found $TLS_FINDINGS issue(s) and vault_tls_enforce_strong_keys is true. Vault will not be started."
    exit_script 8
%{ else ~}
    log "WARNING" "TLS certificate checks found $TLS_FINDINGS issue(s). Set vault_tls_enforce_strong_keys = true to stop startup on these findings."
%{ endif ~}
  fi
}

function retrieve_license_from_kv() {
  log "INFO" "Retrieving Vault license '${vault_license_keyvault_secret_id}' from Key Vault."
  az keyvault secret download --id ${vault_license_keyvault_secret_id} --file $VAULT_DIR_LICENSE/license.hclic
  log "INFO" "Setting license file permissions and ownership"
  sudo chown $VAULT_USER:$VAULT_GROUP $VAULT_DIR_LICENSE/license.hclic
  sudo chmod 660 $VAULT_DIR_LICENSE/license.hclic
}

function generate_vault_config {
  if [[ "$VM_DOMAIN_SUFFIX" == "NONE" ]]; then
    FULL_HOSTNAME="$(hostname -f)"
  else
    FULL_HOSTNAME="$(hostname -s).$VM_DOMAIN_SUFFIX"
  fi

  sudo bash -c "cat > $VAULT_DIR_CONFIG/server.hcl" <<EOF
disable_mlock = ${vault_disable_mlock}
ui            = ${vault_enable_ui}

default_lease_ttl = "${vault_default_lease_ttl_duration}"
max_lease_ttl     = "${vault_max_lease_ttl_duration}"

listener "tcp" {
  address       = "[::]:${vault_port_api}"
  tls_cert_file = "$VAULT_DIR_TLS/cert.pem"
  tls_key_file  = "$VAULT_DIR_TLS/key.pem"

  tls_require_and_verify_client_cert = ${vault_tls_require_and_verify_client_cert}
  tls_disable_client_certs           = ${vault_tls_disable_client_certs}
%{ if vault_tls_min_version != "" ~}
  tls_min_version                    = "${vault_tls_min_version}"
%{ endif ~}
%{ if vault_tls_cipher_suites != "" ~}
  tls_cipher_suites                  = "${vault_tls_cipher_suites}"
%{ endif ~}
}

storage "raft" {
  path    = "$VAULT_DIR_DATA"
  node_id = "$NODE_NAME"

  performance_multiplier = ${vault_raft_performance_multiplier}

  autopilot_redundancy_zone = "zone-$AVAILABILITY_ZONE"

  retry_join {
    auto_join             = "provider=azure subscription_id=$SUBSCRIPTION_ID resource_group=$RESOURCE_GROUP_NAME vm_scale_set=$SCALE_SET_NAME"
    auto_join_scheme      = "https"
%{ if vault_tls_ca_bundle_keyvault_secret_id != "NONE" ~}
    leader_ca_cert_file   = "$VAULT_DIR_TLS/ca.pem"
%{ endif ~}
%{ if vault_leader_tls_servername != "" ~}
    leader_tls_servername = "${vault_leader_tls_servername}"
%{ else ~}
    leader_tls_servername = "$FULL_HOSTNAME"
%{ endif ~}
  }
}

license_path = "$VAULT_DIR_LICENSE/license.hclic"

%{ if vault_seal_type == "azurekeyvault" ~}
seal "azurekeyvault" {
  vault_name = "${vault_seal_azurekeyvault_vault_name}"
  key_name   = "${vault_seal_azurekeyvault_unseal_key_name}"
}
%{ endif ~}

api_addr      = "https://$FULL_HOSTNAME:${vault_port_api}"
cluster_addr  = "https://$FULL_HOSTNAME:${vault_port_cluster}"

plugin_directory = "$VAULT_DIR_PLUGINS"

%{ if length(vault_telemetry_config) > 0 ~}
telemetry {
%{ for key, value in vault_telemetry_config ~}
  ${key} = "${value}"
%{ endfor ~}
}
%{ endif ~}
EOF

  log "INFO" "Setting Vault server config file permissions and ownership"
  sudo chmod 600 $VAULT_DIR_CONFIG/server.hcl
  sudo chown $VAULT_USER:$VAULT_GROUP $VAULT_DIR_CONFIG/server.hcl
}

function generate_vault_systemd_unit_file {
  local kill_cmd=$(which kill)
  sudo bash -c "cat > $SYSTEMD_DIR/vault.service" <<EOF
[Unit]
Description="HashiCorp Vault - A tool for managing secrets"
Documentation=https://www.vaultproject.io/docs/
Requires=network-online.target
After=network-online.target
ConditionFileNotEmpty=$VAULT_DIR_CONFIG/server.hcl
StartLimitIntervalSec=60
StartLimitBurst=3

[Service]
User=$VAULT_USER
Group=$VAULT_GROUP
ProtectSystem=full
ProtectHome=read-only
PrivateTmp=yes
PrivateDevices=yes
SecureBits=keep-caps
AmbientCapabilities=CAP_IPC_LOCK
CapabilityBoundingSet=CAP_SYSLOG CAP_IPC_LOCK
NoNewPrivileges=yes
ExecStart=$VAULT_DIR_BIN/vault server -config=$VAULT_DIR_CONFIG/server.hcl
ExecReload=$${kill_cmd} --signal HUP \$MAINPID
KillMode=process
KillSignal=SIGINT
Restart=on-failure
RestartSec=5
TimeoutStopSec=30
LimitNOFILE=65536
LimitMEMLOCK=infinity

[Install]
WantedBy=multi-user.target
EOF

  sudo chmod 644 $SYSTEMD_DIR/vault.service

  sudo mkdir /etc/systemd/system/vault.service.d
  sudo bash -c "cat > /etc/systemd/system/vault.service.d/override.conf" <<EOF
[Service]
Environment="VAULT_ENABLE_FILE_PERMISSIONS_CHECK=true"
EOF
  sudo chmod 0600 /etc/systemd/system/vault.service.d/override.conf
}

function generate_vault_logrotate {
  sudo bash -c "cat > /etc/logrotate.d/vault" <<-EOF
  /var/log/vault/*.log {
    daily
    size 100M
    rotate 32
    dateext
    dateformat .%Y%m%d_%H%M%S
    missingok
    notifempty
    nocreate
    compress
    delaycompress
    sharedscripts
    postrotate
      systemctl reload vault > /dev/null 2>&1 || true
    endscript
  }
EOF
}

function configure_firewalld {
  if sudo systemctl is-active --quiet firewalld; then
    log "INFO" "firewalld is running. Opening Vault ports ${vault_port_api}/tcp and ${vault_port_cluster}/tcp via firewall-offline-cmd."
    # Use firewall-offline-cmd to avoid D-Bus deadlock in cloud-init context.
    # firewall-cmd hangs when called from cloud-init due to D-Bus communication
    # issues with the firewalld daemon, but offline-cmd edits the config files directly.
    sudo firewall-offline-cmd --add-port=${vault_port_api}/tcp
    sudo firewall-offline-cmd --add-port=${vault_port_cluster}/tcp
    log "DEBUG" "Reloading firewalld to apply changes."
    sudo systemctl reload firewalld
    log "DEBUG" "firewalld configuration complete."
  else
    log "INFO" "firewalld is not running. Skipping firewall configuration."
  fi
}

function start_enable_vault {
  sudo systemctl daemon-reload
  sudo systemctl enable vault
  sudo systemctl start vault
}

function configure_vault_cli {
  sudo bash -c "cat > /etc/profile.d/99-vault-cli-config.sh" <<EOF
export VAULT_ADDR=https://127.0.0.1:8200
%{ if vault_leader_tls_servername != "" ~}
export VAULT_TLS_SERVER_NAME="${vault_leader_tls_servername}"
%{ endif ~}
%{ if vault_tls_ca_bundle_keyvault_secret_id != "NONE" ~}
if [ -r "$VAULT_DIR_TLS/ca.pem" ]; then
  export VAULT_CACERT="$VAULT_DIR_TLS/ca.pem"
fi
%{ endif ~}
complete -C $VAULT_DIR_BIN/vault vault
EOF
}

function exit_script {
  if [[ "$1" == 0 ]]; then
    log "INFO" "Vault custom_data script finished successfully!"
  else
    log "ERROR" "Vault custom_data script finished with error code $1."
  fi

  exit "$1"
}

main() {
  log "INFO" "Beginning custom_data script."
  OS_DISTRO=$(determine_os_distro)
  log "INFO" "Detected OS distro is '$OS_DISTRO'."

  OS_ARCH=$(detect_architecture)
  log "INFO" "Detected system architecture is '$OS_ARCH'."

  log "INFO" "Scraping VM metadata required for Vault configuration"
  scrape_vm_info

  log "INFO" "Installing software dependencies"
  install_azcli "$OS_DISTRO"

  if [[ "${is_govcloud_region}" == "true" ]]; then
    log "INFO" "Setting azure-cli context to AzureUSGovernment environment."
    az cloud set --name AzureUSGovernment
  fi

  log "INFO" "Running 'az login'"
  az login --identity --client-id "$VAULT_CLIENT_ID" --allow-no-subscriptions


  log "INFO" "Preparing Vault data disk"
  prepare_disk "lun0" "/opt/vault" "vault-data"

  log "INFO" "Installing $REQUIRED_PACKAGES $ADDITIONAL_PACKAGES"
  install_packages "$OS_DISTRO"

  log "INFO" "Creating Vault system user and group"
  user_group_create

  log "INFO" "Creating directories for Vault config and data"
  directory_create

  checksum_verify $OS_ARCH
  log "INFO" "Checksum verification completed for Vault binary."

  log "INFO" "Installing Vault"
  install_vault_binary $OS_ARCH

  log "INFO" "Installing Vault plugins"
  install_vault_plugins

  log "INFO" "Retrieving Vault license file from Key Vault"
  retrieve_license_from_kv

  log "INFO" "Retrieving Vault API TLS certificates from Key Vault"
  retrieve_certs_from_kv

  log "INFO" "Checking TLS certificate and key algorithms"
  check_tls_material

  log "INFO" "Generating Vault server configuration file"
  generate_vault_config

  log "INFO" "Generating Vault systemd unit file and overrides.conf"
  generate_vault_systemd_unit_file

  log "INFO" "Generating audit log rotation script"
  generate_vault_logrotate

  log "INFO" "Configuring firewalld for Vault ports"
  configure_firewalld

  log "INFO" "Starting Vault"
  start_enable_vault

  log "INFO" "Configuring Vault CLI"
  configure_vault_cli

  exit_script 0
}

main "$@"
