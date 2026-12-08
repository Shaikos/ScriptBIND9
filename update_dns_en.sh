#!/bin/bash

###############################################################################
# Script for automatic addition of DNS records (A and PTR) in BIND9
# - Detects forward and reverse zones declared in named.conf.local
# - Adds A records (+ PTR when the reverse zone exists)
# - Increments the serial number of modified zones
# - Checks the configuration, restores backups on error
# - Reloads BIND9 (rndc reload, or service restart)
# Author: Shaikos
# Date: 20/05/2025 - Updated: 08/12/2026
###############################################################################

# === Make sure the script runs under bash ===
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

LOCAL_FILE="/etc/bind/named.conf.local"
BIND_WORKDIR="/var/cache/bind"
STAMP="$(date +%Y%m%d-%H%M%S)"

[[ -f $LOCAL_FILE ]] || { echo "❌ $LOCAL_FILE not found. Is BIND9 installed?"; exit 1; }

# === Helper functions ===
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

confirm() {
  local answer
  read -rp "$1 [y/N]: " answer
  [[ ${answer,,} == y* || ${answer,,} == o* ]]
}

# Tell whether a name already has a record of a given type: has_record file name type [value]
has_record() {
  awk -v name="$2" -v type="$3" -v value="${4:-}" '
    { sub(/;.*/, "") }
    NF == 0 || $0 ~ /^[[:space:]]/ { next }
    tolower($1) == name {
      for (i = 2; i <= NF; i++) if (toupper($i) == type) {
        v = tolower($(i + 1))
        if (value == "" || v == value) found = 1
      }
    }
    END { exit !found }
  ' "$1"
}

# Increment the SOA serial (keeps the YYYYMMDDNN format when possible)
bump_serial() {
  local file=$1 today tmp
  today="$(date +%Y%m%d)00"
  tmp=$(mktemp)
  awk -v today="$today" '
    !done && !insoa && /[[:space:]]SOA[[:space:]]/ { insoa = 1 }
    !done && insoa {
      code = $0; comment = ""
      c = index(code, ";")
      if (c > 0) { comment = substr(code, c); code = substr(code, 1, c - 1) }
      pre = ""
      if (!paren) {
        p = index(code, "(")
        if (p > 0) { paren = 1; pre = substr(code, 1, p); code = substr(code, p + 1) }
        else { pre = code; code = "" }
      }
      if (paren && match(code, /[0-9]+/)) {
        old = substr(code, RSTART, RLENGTH) + 0
        new = (old >= today) ? old + 1 : today + 1
        code = substr(code, 1, RSTART - 1) sprintf("%.0f", new) substr(code, RSTART + RLENGTH)
        done = 1
      }
      $0 = pre code comment
    }
    { print }
    END { exit !done }
  ' "$file" > "$tmp" && cat "$tmp" > "$file"
  local rc=$?
  rm -f "$tmp"
  return $rc
}

BACKED_UP=()
declare -A IS_BACKED_UP=()
backup_once() {
  local f=$1
  [[ -n ${IS_BACKED_UP[$f]:-} ]] && return
  cp -a "$f" "$f.bak.$STAMP"
  IS_BACKED_UP[$f]=1
  BACKED_UP+=("$f")
}

restore_all() {
  local f
  echo "↩️  Restoring zone files..."
  for f in "${BACKED_UP[@]}"; do
    cp -a "$f.bak.$STAMP" "$f"
  done
}

# === Read declared zones (name + file) ===
declare -A FWD_FILES=() REV_FILES=()
while read -r zone file; do
  [[ -z $zone || -z $file ]] && continue
  [[ $file != /* ]] && file="$BIND_WORKDIR/$file"
  zone=${zone,,}
  if [[ $zone == *.in-addr.arpa ]]; then
    REV_FILES[$zone]=$file
  else
    FWD_FILES[$zone]=$file
  fi
done < <(awk '
  { sub(/\/\/.*/, ""); sub(/#.*/, "") }
  /^[[:space:]]*zone[[:space:]]+"/ { match($0, /"[^"]+"/); zone = substr($0, RSTART + 1, RLENGTH - 2) }
  zone != "" && /file[[:space:]]+"/ {
    match($0, /file[[:space:]]+"[^"]+"/); f = substr($0, RSTART, RLENGTH)
    sub(/^file[[:space:]]+"/, "", f); sub(/"$/, "", f)
    print zone, f; zone = ""
  }
' "$LOCAL_FILE")

mapfile -t zones < <(printf '%s\n' "${!FWD_FILES[@]}" | sed '/^$/d' | sort)
if [[ ${#zones[@]} -eq 0 ]]; then
  echo "❌ No forward zone found in $LOCAL_FILE"
  exit 1
fi

# === Domain selection ===
if [[ ${#zones[@]} -eq 1 ]]; then
  DOMAIN=${zones[0]}
  echo "✅ Domain: $DOMAIN"
else
  echo "🌐 Available forward zones:"
  PS3="➡️  Your choice: "
  select DOMAIN in "${zones[@]}"; do
    [[ -n $DOMAIN ]] && break
    echo "❌ Invalid choice."
  done
  echo "✅ Selected domain: $DOMAIN"
fi

ZONE_FILE=${FWD_FILES[$DOMAIN]}
[[ -f $ZONE_FILE ]] || { echo "❌ File $ZONE_FILE does not exist."; exit 1; }
echo "ℹ️  Forward zone file: $ZONE_FILE"
if [[ ${#REV_FILES[@]} -gt 0 ]]; then
  echo "ℹ️  Available reverse zones: ${!REV_FILES[*]}"
else
  echo "⚠️  No reverse zone declared: only A records will be added."
fi

echo
echo "=== Adding records for domain $DOMAIN ==="

# === Interactive record loop ===
declare -A MODIFIED=()     # file -> zone
ADDED=()
while true; do
  echo
  echo "➕ New record (leave the IP empty to finish)"
  read -rp "📝 IP address: " EXTRA_IP
  EXTRA_IP=$(normalize "$EXTRA_IP")
  [[ -z $EXTRA_IP ]] && break

  if ! valid_ipv4 "$EXTRA_IP"; then
    echo "⚠️  Invalid IP address → skipped."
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
  EXTRA_FQDN="$EXTRA_HOST.$DOMAIN"

  # --- A record ---
  if has_record "$ZONE_FILE" "$EXTRA_HOST" A "$EXTRA_IP"; then
    echo "ℹ️  A record $EXTRA_FQDN → $EXTRA_IP already exists."
    ADD_A=0
  elif has_record "$ZONE_FILE" "$EXTRA_HOST" A || has_record "$ZONE_FILE" "$EXTRA_HOST" CNAME; then
    echo "⚠️  $EXTRA_FQDN already has an A or CNAME record."
    if confirm "   Add $EXTRA_IP anyway?"; then ADD_A=1; else continue; fi
  else
    ADD_A=1
  fi

  # --- PTR record ---
  IFS='.' read -r o1 o2 o3 o4 <<< "$EXTRA_IP"
  REV_ZONE="$o3.$o2.$o1.in-addr.arpa"
  REV_FILE=${REV_FILES[$REV_ZONE]:-}
  ADD_PTR=0
  if [[ -z $REV_FILE ]]; then
    echo "⚠️  No reverse zone $REV_ZONE: no PTR will be created."
  elif [[ ! -f $REV_FILE ]]; then
    echo "⚠️  File $REV_FILE does not exist: no PTR will be created."
  elif has_record "$REV_FILE" "$o4" PTR "$EXTRA_FQDN."; then
    echo "ℹ️  PTR $EXTRA_IP → $EXTRA_FQDN already exists."
  elif has_record "$REV_FILE" "$o4" PTR; then
    echo "⚠️  $EXTRA_IP already has a PTR to another name → PTR not added."
  else
    ADD_PTR=1
  fi

  if (( ADD_A == 0 && ADD_PTR == 0 )); then
    echo "ℹ️  Nothing to add."
    continue
  fi

  if (( ADD_A )); then
    backup_once "$ZONE_FILE"
    printf '%-12s IN  A     %s\n' "$EXTRA_HOST" "$EXTRA_IP" >> "$ZONE_FILE"
    MODIFIED[$ZONE_FILE]=$DOMAIN
    echo "✅ A   : $EXTRA_FQDN → $EXTRA_IP"
  fi
  if (( ADD_PTR )); then
    backup_once "$REV_FILE"
    printf '%-12s IN  PTR   %s.\n' "$o4" "$EXTRA_FQDN" >> "$REV_FILE"
    MODIFIED[$REV_FILE]=$REV_ZONE
    echo "✅ PTR : $EXTRA_IP → $EXTRA_FQDN"
  fi
  ADDED+=("$EXTRA_FQDN|$EXTRA_IP")
done

if [[ ${#MODIFIED[@]} -eq 0 ]]; then
  echo
  echo "ℹ️  No changes made."
  exit 0
fi

# === Increment serial of modified zones ===
for file in "${!MODIFIED[@]}"; do
  if ! bump_serial "$file"; then
    echo "⚠️  Serial number not found in $file: remember to increment it manually."
  fi
done

# === Check BIND configuration (restore on error) ===
echo
echo "🔍 Checking BIND configuration..."
if ! named-checkconf; then
  restore_all; echo "❌ General configuration error."; exit 1
fi
for file in "${!MODIFIED[@]}"; do
  if ! named-checkzone "${MODIFIED[$file]}" "$file"; then
    restore_all; echo "❌ Error in $file"; exit 1
  fi
done

# === Reload BIND9 ===
if rndc status >/dev/null 2>&1 && rndc reload >/dev/null 2>&1; then
  echo "✅ Zones reloaded (rndc reload)."
else
  if systemctl cat named.service >/dev/null 2>&1; then SERVICE="named"; else SERVICE="bind9"; fi
  systemctl restart "$SERVICE" || { restore_all; echo "❌ Failed to restart $SERVICE"; exit 1; }
  echo "✅ Service $SERVICE restarted."
fi

# === Resolution test of added records ===
if command -v dig >/dev/null 2>&1; then
  echo
  echo "🔎 Checking with dig:"
  sleep 1
  for entry in "${ADDED[@]}"; do
    name=${entry%%|*}; ip=${entry##*|}
    if dig @127.0.0.1 "$name" A +short +time=2 +tries=1 2>/dev/null | grep -qxF "$ip"; then
      echo "   ✅ $name → $ip"
    else
      echo "   ⚠️  $name does not resolve to $ip (yet)"
    fi
  done
fi

echo
echo "✅ All records have been processed (backups: *.bak.$STAMP)."
