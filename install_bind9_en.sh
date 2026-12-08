#!/bin/bash

###############################################################################
# Automatic BIND9 installation and configuration script
# - Installs BIND9 and the required tools (dig, named-checkzone...)
# - Creates forward and reverse zone files
# - Adds custom records (A + PTR)
# - Checks the configuration, restores backups on error
# - Enables and restarts BIND9, adds the main entry to /etc/hosts
# Author: Shaikos
# Date: 20/05/2025 - Updated: 08/12/2026
###############################################################################

# === Make sure the script runs under bash (before anything else) ===
if [ -z "${BASH_VERSION:-}" ]; then
  echo "❌ This script must be run with bash, not sh."
  exit 1
fi

set -uo pipefail

# === Root privilege check ===
if [[ $EUID -ne 0 ]]; then
  echo "❌ This script must be run as root (sudo)."
  exit 1
fi

# === System check (Debian/Ubuntu) ===
if ! command -v apt-get >/dev/null 2>&1; then
  echo "❌ This script is meant for Debian/Ubuntu (apt-get not found)."
  exit 1
fi

BIND_DIR="/etc/bind"
OPTIONS_FILE="$BIND_DIR/named.conf.options"
LOCAL_FILE="$BIND_DIR/named.conf.local"
STAMP="$(date +%Y%m%d-%H%M%S)"
SERIAL="$(date +%Y%m%d)01"
TTL="86400"

# === Helper functions ===
die() { echo "❌ $*" >&2; exit 1; }

# Trim leading/trailing spaces and convert to lowercase
normalize() {
  local s=$1
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "${s,,}"
}

valid_ipv4() {
  local ip=$1 o
  [[ $ip =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for o in "${BASH_REMATCH[@]:1}"; do
    [[ $o =~ ^(0|[1-9][0-9]*)$ ]] && (( o <= 255 )) || return 1
  done
}

valid_label() {
  [[ $1 =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]
}

valid_domain() {
  local d=$1 label
  [[ ${#d} -le 253 && $d == *.* && $d != .* && $d != *. && $d != *..* ]] || return 1
  IFS='.' read -ra parts <<< "$d"
  for label in "${parts[@]}"; do
    valid_label "$label" || return 1
  done
}

# Prompt until the value is valid: ask VAR "question" validation_function [default]
ask() {
  local __var=$1 prompt=$2 validator=$3 default=${4:-} answer
  while true; do
    if [[ -n $default ]]; then
      read -rp "$prompt [$default]: " answer
      answer=${answer:-$default}
    else
      read -rp "$prompt: " answer
    fi
    answer=$(normalize "$answer")
    if "$validator" "$answer"; then
      printf -v "$__var" '%s' "$answer"
      return 0
    fi
    echo "⚠️  Invalid value, please try again."
  done
}

# Timestamped backup of a file (if it exists), remembered for restoration
BACKUPS=()
CREATED=()
backup() {
  local f=$1
  if [[ -f $f ]]; then
    cp -a "$f" "$f.bak.$STAMP"
    BACKUPS+=("$f")
  else
    CREATED+=("$f")
  fi
}

restore_all() {
  local f
  echo "↩️  Restoring previous configuration..."
  for f in "${BACKUPS[@]}"; do
    cp -a "$f.bak.$STAMP" "$f"
  done
  for f in "${CREATED[@]}"; do
    rm -f "$f"
  done
}

fail_and_restore() {
  echo "❌ $*" >&2
  restore_all
  exit 1
}

# === Collect user input ===
ask DOMAIN   "➡️  Enter the domain name (e.g., mydomain.local)" valid_domain
ask NS_HOST  "➡️  Enter the main hostname (e.g., srv-dns)" valid_label
DEFAULT_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
ask IP       "➡️  Enter the associated IP address (e.g., 192.168.0.10)" valid_ipv4 "$DEFAULT_IP"

read -rp "➡️  DNS forwarders (space separated) [8.8.8.8 1.1.1.1]: " FWD_INPUT
FWD_INPUT=${FWD_INPUT:-"8.8.8.8 1.1.1.1"}
FORWARDERS=""
for fwd in $FWD_INPUT; do
  if valid_ipv4 "$fwd"; then
    FORWARDERS+="    $fwd;"$'\n'
  else
    echo "⚠️  Invalid forwarder $fwd → skipped."
  fi
done
[[ -n $FORWARDERS ]] || die "No valid forwarder."

if command -v ip >/dev/null 2>&1 && ! ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -qxF "$IP"; then
  echo "⚠️  Address $IP is not configured on any interface of this machine."
  read -rp "   Continue anyway? [y/N]: " CONFIRM
  [[ ${CONFIRM,,} == o* || ${CONFIRM,,} == y* ]] || exit 1
fi

# === Automatic reverse zone deduction (/24) ===
IFS='.' read -r o1 o2 o3 o4 <<< "$IP"
REVERSE_ZONE="$o3.$o2.$o1.in-addr.arpa"
SUBNET="$o1.$o2.$o3"
FQDN="$NS_HOST.$DOMAIN"
ZONE_FILE="$BIND_DIR/db.$DOMAIN"
REVERSE_ZONE_FILE="$BIND_DIR/db.$o3.$o2.$o1"
echo "ℹ️  Automatically deduced reverse zone: $REVERSE_ZONE"

if [[ -f $LOCAL_FILE ]] && grep -qE '^[[:space:]]*zone[[:space:]]+"' "$LOCAL_FILE"; then
  echo "⚠️  $LOCAL_FILE already contains zones: it will be replaced (a backup will be created)."
  read -rp "   Continue? [y/N]: " CONFIRM
  [[ ${CONFIRM,,} == o* || ${CONFIRM,,} == y* ]] || exit 1
fi

echo "🛠 Installing BIND9 and setting up DNS for domain $DOMAIN..."

# === Install required packages ===
export DEBIAN_FRONTEND=noninteractive
apt-get update || die "apt-get update failed."
if apt-cache show bind9-utils >/dev/null 2>&1; then
  PKGS=(bind9 bind9-utils bind9-dnsutils)
else
  PKGS=(bind9 bind9utils dnsutils)   # older releases (Debian 10)
fi
apt-get install -y "${PKGS[@]}" || die "Failed to install ${PKGS[*]}."

# === Service name (named on recent releases, bind9 on older ones) ===
if systemctl cat named.service >/dev/null 2>&1; then
  SERVICE="named"
else
  SERVICE="bind9"
fi

# === Back up existing configuration files ===
for f in "$OPTIONS_FILE" "$LOCAL_FILE" "$ZONE_FILE" "$REVERSE_ZONE_FILE" /etc/hosts; do
  backup "$f"
done

# === Global BIND9 configuration ===
# Recursion is limited to the local network to avoid running an open resolver.
cat > "$OPTIONS_FILE" <<EOF
acl "trusted" {
  localhost;
  localnets;
};

options {
  directory "/var/cache/bind";

  recursion yes;
  allow-query { trusted; };
  allow-recursion { trusted; };
  allow-transfer { none; };

  forwarders {
$FORWARDERS  };

  dnssec-validation auto;
  listen-on { any; };
  listen-on-v6 { any; };
};
EOF

# === DNS zone declarations (forward and reverse) ===
cat > "$LOCAL_FILE" <<EOF
zone "$DOMAIN" {
  type master;
  file "$ZONE_FILE";
};

zone "$REVERSE_ZONE" {
  type master;
  file "$REVERSE_ZONE_FILE";
};
EOF

# === Common SOA header ===
soa_header() {
  cat <<EOF
\$TTL $TTL
@   IN  SOA $FQDN. admin.$DOMAIN. (
        $SERIAL  ; Serial
           3600  ; Refresh
            900  ; Retry
        1209600  ; Expire
          86400 ); Negative Cache TTL
;
@           IN  NS    $FQDN.
EOF
}

# === Create forward zone file ===
{
  soa_header
  printf '%-12s IN  A     %s\n' "$NS_HOST" "$IP"
} > "$ZONE_FILE"

# === Create reverse zone file ===
{
  soa_header
  printf '%-12s IN  PTR   %s.\n' "$o4" "$FQDN"
} > "$REVERSE_ZONE_FILE"

# === Add custom records (A and PTR) ===
echo
echo "📌 Adding additional records (A + PTR) in network $SUBNET.x"
echo "   (leave the IP address empty to finish)"
declare -A USED_IPS=(["$IP"]=1)
declare -A USED_HOSTS=(["$NS_HOST"]=1)
i=1
while true; do
  read -rp "📝 [$i] IP address: " EXTRA_IP
  EXTRA_IP=$(normalize "$EXTRA_IP")
  [[ -z $EXTRA_IP ]] && break

  if ! valid_ipv4 "$EXTRA_IP"; then
    echo "⚠️  Invalid IP address → skipped."
    continue
  fi
  if [[ ${EXTRA_IP%.*} != "$SUBNET" ]]; then
    echo "⚠️  IP address $EXTRA_IP does not belong to subnet $SUBNET.x → skipped."
    continue
  fi
  if [[ -n ${USED_IPS[$EXTRA_IP]:-} ]]; then
    echo "⚠️  IP address $EXTRA_IP is already used → skipped."
    continue
  fi

  read -rp "➡️  Hostname or FQDN (e.g., web or web.$DOMAIN): " EXTRA_NAME
  EXTRA_NAME=$(normalize "$EXTRA_NAME")
  EXTRA_NAME=${EXTRA_NAME%.}
  EXTRA_HOST=${EXTRA_NAME%".$DOMAIN"}
  if ! valid_label "$EXTRA_HOST"; then
    echo "⚠️  Invalid name (must be a short name or end with .$DOMAIN) → skipped."
    continue
  fi
  if [[ -n ${USED_HOSTS[$EXTRA_HOST]:-} ]]; then
    echo "⚠️  Name $EXTRA_HOST is already used → skipped."
    continue
  fi

  printf '%-12s IN  A     %s\n' "$EXTRA_HOST" "$EXTRA_IP" >> "$ZONE_FILE"
  printf '%-12s IN  PTR   %s.\n' "${EXTRA_IP##*.}" "$EXTRA_HOST.$DOMAIN" >> "$REVERSE_ZONE_FILE"
  USED_IPS[$EXTRA_IP]=1
  USED_HOSTS[$EXTRA_HOST]=1
  echo "✅ Record $EXTRA_HOST.$DOMAIN → $EXTRA_IP added."
  ((i++))
done

# BIND must be able to read the zone files
chown root:bind "$ZONE_FILE" "$REVERSE_ZONE_FILE" 2>/dev/null || true
chmod 644 "$ZONE_FILE" "$REVERSE_ZONE_FILE"

# === Check BIND9 configuration (restore on error) ===
echo "🔍 Checking BIND configuration..."
named-checkconf || fail_and_restore "Error in named.conf configuration"
named-checkzone "$DOMAIN" "$ZONE_FILE" || fail_and_restore "Error in $ZONE_FILE"
named-checkzone "$REVERSE_ZONE" "$REVERSE_ZONE_FILE" || fail_and_restore "Error in $REVERSE_ZONE_FILE"

# === Enable and restart BIND9 ===
systemctl enable "$SERVICE" >/dev/null 2>&1 || true
if ! systemctl restart "$SERVICE"; then
  journalctl -u "$SERVICE" -n 20 --no-pager 2>/dev/null
  fail_and_restore "Service $SERVICE failed to restart."
fi

# === Automatic /etc/hosts entry ===
if awk -v f="$FQDN" '{for (i = 2; i <= NF; i++) if ($i == f) found = 1} END {exit !found}' /etc/hosts; then
  echo "ℹ️  $FQDN is already present in /etc/hosts"
else
  printf '%s\t%s %s\n' "$IP" "$FQDN" "$NS_HOST" >> /etc/hosts
  echo "✅ Added $FQDN to /etc/hosts"
fi

# === DNS resolution test with dig ===
echo "🔎 Testing DNS resolution with dig:"
RESULT=""
for _ in 1 2 3 4 5; do
  RESULT=$(dig @127.0.0.1 "$FQDN" A +short +time=2 +tries=1 2>/dev/null)
  [[ -n $RESULT ]] && break
  sleep 1
done
if [[ $RESULT == "$IP" ]]; then
  echo "   ✅ $FQDN → $RESULT"
else
  echo "   ⚠️  Unexpected forward resolution: '${RESULT:-no answer}'"
fi
RESULT=$(dig @127.0.0.1 -x "$IP" +short +time=2 +tries=1 2>/dev/null)
if [[ $RESULT == "$FQDN." ]]; then
  echo "   ✅ $IP → $RESULT"
else
  echo "   ⚠️  Unexpected reverse resolution: '${RESULT:-no answer}'"
fi

echo
echo "✅ BIND9 DNS server successfully configured!"
echo "➡️  Domain       : $DOMAIN"
echo "➡️  Main host    : $FQDN"
echo "➡️  IP           : $IP"
echo "➡️  Reverse zone : $REVERSE_ZONE"
echo "➡️  Service      : $SERVICE"
echo "➡️  Backups      : *.bak.$STAMP"
