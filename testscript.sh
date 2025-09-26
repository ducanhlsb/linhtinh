#!/bin/bash
# Auto installer for Splunk Universal Forwarder on RHEL 6/7/8/9
# Assumptions:
#  - All install files (splunkforwarder .tgz and audit.rules) are placed in /home/anhnd
#  - Optional first argument: <DEPLOY_HOST:PORT> (default 192.168.113.137:8089)
#  - Run as root (sudo)

set -euo pipefail

BASE_DIR="/home/anhnd"
DEPLOY_SERVER="${1:-192.168.113.137:8089}"
TMP_DIR="/tmp/install_agent_linux.$$"
SPLUNK_INSTALL_PATH="/opt/splunkforwarder"

# require root
if [[ $EUID -ne 0 ]]; then
  echo "This script must be run as root. Use sudo." >&2
  exit 1
fi

# parse deploy host and port
DEPLOY_HOST="${DEPLOY_SERVER%%:*}"
DEPLOY_PORT="${DEPLOY_SERVER##*:}"

echo "Installer starting - will use deployment server: $DEPLOY_SERVER"

# detect RHEL major version
if [[ -f /etc/redhat-release ]]; then
  redhat_version=$(awk '{print $(NF-1), $NF}' /etc/redhat-release | cut -d'.' -f1 | awk '{print $1}')
else
  echo "This installer is intended for RedHat-like systems (requires /etc/redhat-release)." >&2
  exit 1
fi

case "$redhat_version" in
  8|9)
    splunk_prefix="splunkforwarder-10.0.0"
    splunk_version="10.0.0"
    ;;
  7)
    splunk_prefix="splunkforwarder-9.2.4"
    splunk_version="9.2.4"
    ;;
  6)
    splunk_prefix="splunkforwarder-8.2.12"
    splunk_version="8.2.12"
    ;;
  *)
    echo "Unsupported RedHat version: $redhat_version" >&2
    exit 1
    ;;
esac

echo "Detected RedHat major version: $redhat_version  -> expecting Splunk UF prefix: $splunk_prefix"

# find the .tgz in BASE_DIR
shopt -s nullglob
tgz_candidates=("$BASE_DIR"/${splunk_prefix}*.tgz)
if [[ ${#tgz_candidates[@]} -eq 0 ]]; then
  echo "Cannot find any Splunk UF .tgz matching $splunk_prefix in $BASE_DIR" >&2
  echo "Please place the correct splunkforwarder .tgz file into $BASE_DIR and re-run." >&2
  exit 1
fi

SPLUNK_TGZ="${tgz_candidates[0]}"
echo "Using Splunk UF archive: $SPLUNK_TGZ"

# check connectivity to deployment server
echo -n "Checking TCP connection to $DEPLOY_HOST:$DEPLOY_PORT ... "
if timeout 5 bash -c "</dev/tcp/${DEPLOY_HOST}/${DEPLOY_PORT}" 2>/dev/null; then
  echo "OK"
else
  echo "FAILED"
  echo "Make sure deployment server is reachable and port is open. Exiting." >&2
  exit 1
fi

# prepare temp dir
mkdir -p "$TMP_DIR"
cp "$SPLUNK_TGZ" "$TMP_DIR/"

# copy audit.rules if exists
if [[ -f "$BASE_DIR/audit.rules" ]]; then
  mkdir -p "$TMP_DIR/Auditd"
  cp "$BASE_DIR/audit.rules" "$TMP_DIR/Auditd/"
  echo "Found audit.rules -> copied to temporary install tree"
else
  echo "No audit.rules found in $BASE_DIR; continuing without Auditd rules"
fi

# If Splunk already installed, check version
if [[ -d "$SPLUNK_INSTALL_PATH" ]]; then
  echo "Existing SplunkForwarder installation detected at $SPLUNK_INSTALL_PATH"
  current_version=$($SPLUNK_INSTALL_PATH/bin/splunk version 2>/dev/null || true)
  if [[ -n "$current_version" && "$current_version" == *"$splunk_version"* ]]; then
    echo "Installed Splunk UF version: $current_version matches required $splunk_version"
    echo "Will reconfigure deployment client and restart Splunk UF"
    # configure deployment client below
  else
    echo "Installed Splunk UF version: ${current_version:-unknown} - will remove and reinstall"
    systemctl stop splunk || true 2>/dev/null || $SPLUNK_INSTALL_PATH/bin/splunk stop 2>/dev/null || true
    rm -rf "$SPLUNK_INSTALL_PATH"
  fi
fi

# extract to /opt
echo "Extracting Splunk UF to /opt ..."
# some tarballs contain top-level 'splunkforwarder' folder. Extracting will create /opt/splunkforwarder
tar -xzf "$TMP_DIR/$(basename "$SPLUNK_TGZ")" -C /opt

# verify install
if [[ ! -x "/opt/splunkforwarder/bin/splunk" ]]; then
  echo "Extraction failed or splunk binary missing. /opt/splunkforwarder/bin/splunk not found" >&2
  exit 1
fi

# create admin user seed to skip interactive setup
cat > /opt/splunkforwarder/etc/system/local/user-seed.conf <<'EOF'
[user_info]
USERNAME = admin
PASSWORD = MBal@#2024$%
EOF

# start splunk (accept license)
/opt/splunkforwarder/bin/splunk start --accept-license --answer-yes || true
sleep 1
/opt/splunkforwarder/bin/splunk stop || true

# enable boot-start (use root)
/opt/splunkforwarder/bin/splunk enable boot-start -user root || true

# configure deploymentclient
DEPLOY_CONF="/opt/splunkforwarder/etc/system/local/deploymentclient.conf"
cat > "$DEPLOY_CONF" <<EOF
[deployment-client]
[target-broker:deploymentServer]
targetUri = $DEPLOY_SERVER
EOF

# start splunk forwarder
/opt/splunkforwarder/bin/splunk start
sleep 2

# copy audit rules if present in temp
if [[ -f "$TMP_DIR/Auditd/audit.rules" ]]; then
  echo "Copying audit.rules to /etc/audit/rules.d/"
  cp "$TMP_DIR/Auditd/audit.rules" /etc/audit/rules.d/ || true
  systemctl restart auditd || service auditd restart || true
fi

# final status
echo "----- Install finished -----"
/opt/splunkforwarder/bin/splunk status || true
/opt/splunkforwarder/bin/splunk version || true

# cleanup temp
rm -rf "$TMP_DIR"

echo "Note: this script does NOT remove itself. If you want to re-run, keep a backup copy."

exit 0
