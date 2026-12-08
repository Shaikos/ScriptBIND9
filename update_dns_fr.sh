#!/bin/bash

###############################################################################
# Script d'ajout automatique d'enregistrements DNS (A et PTR) dans BIND9
# - Détecte les zones directes et inverses déclarées dans named.conf.local
# - Ajoute des enregistrements A (+ PTR si la zone inverse existe)
# - Incrémente le numéro de série des zones modifiées
# - Vérifie la configuration, restaure les sauvegardes en cas d'erreur
# - Recharge BIND9 (rndc reload, ou redémarrage du service)
# Auteur : Shaikos
# Date : 20/05/2025 - Mise à jour : 08/12/2026
###############################################################################

# === Vérification que le script est exécuté avec bash ===
if [ -z "${BASH_VERSION:-}" ]; then
  echo "❌ Ce script doit être exécuté avec bash, pas sh."
  exit 1
fi

set -uo pipefail

# === Vérification des privilèges root ===
if [[ $EUID -ne 0 ]]; then
  echo "❌ Ce script doit être exécuté en tant que root (sudo)."
  exit 1
fi

LOCAL_FILE="/etc/bind/named.conf.local"
BIND_WORKDIR="/var/cache/bind"
STAMP="$(date +%Y%m%d-%H%M%S)"

[[ -f $LOCAL_FILE ]] || { echo "❌ $LOCAL_FILE introuvable. BIND9 est-il installé ?"; exit 1; }

# === Fonctions utilitaires ===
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
  read -rp "$1 [o/N] : " answer
  [[ ${answer,,} == o* || ${answer,,} == y* ]]
}

# Indique si un nom possède déjà un enregistrement d'un type donné : has_record fichier nom type [valeur]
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

# Incrémente le numéro de série SOA (format AAAAMMJJNN conservé si possible)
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
  echo "↩️  Restauration des fichiers de zone..."
  for f in "${BACKED_UP[@]}"; do
    cp -a "$f.bak.$STAMP" "$f"
  done
}

# === Lecture des zones déclarées (nom + fichier) ===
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
  echo "❌ Aucun domaine direct trouvé dans $LOCAL_FILE"
  exit 1
fi

# === Choix du domaine ===
if [[ ${#zones[@]} -eq 1 ]]; then
  DOMAIN=${zones[0]}
  echo "✅ Domaine : $DOMAIN"
else
  echo "🌐 Domaines directs disponibles :"
  PS3="➡️  Votre choix : "
  select DOMAIN in "${zones[@]}"; do
    [[ -n $DOMAIN ]] && break
    echo "❌ Choix invalide."
  done
  echo "✅ Domaine sélectionné : $DOMAIN"
fi

ZONE_FILE=${FWD_FILES[$DOMAIN]}
[[ -f $ZONE_FILE ]] || { echo "❌ Le fichier $ZONE_FILE n'existe pas."; exit 1; }
echo "ℹ️  Fichier de zone directe : $ZONE_FILE"
if [[ ${#REV_FILES[@]} -gt 0 ]]; then
  echo "ℹ️  Zones inverses disponibles : ${!REV_FILES[*]}"
else
  echo "⚠️  Aucune zone inverse déclarée : seuls des enregistrements A seront ajoutés."
fi

echo
echo "=== Ajout des enregistrements pour le domaine $DOMAIN ==="

# === Boucle interactive d'ajout d'enregistrements ===
declare -A MODIFIED=()     # fichier -> zone
ADDED=()
while true; do
  echo
  echo "➕ Nouvel enregistrement (laisser l'IP vide pour terminer)"
  read -rp "📝 Adresse IP : " EXTRA_IP
  EXTRA_IP=$(normalize "$EXTRA_IP")
  [[ -z $EXTRA_IP ]] && break

  if ! valid_ipv4 "$EXTRA_IP"; then
    echo "⚠️  Adresse IP invalide → ignorée."
    continue
  fi

  read -rp "➡️  Nom d'hôte ou FQDN (ex: web ou web.$DOMAIN) : " EXTRA_NAME
  EXTRA_NAME=$(normalize "$EXTRA_NAME")
  EXTRA_NAME=${EXTRA_NAME%.}
  EXTRA_HOST=${EXTRA_NAME%".$DOMAIN"}
  if ! valid_label "$EXTRA_HOST"; then
    echo "⚠️  Nom invalide (doit être un nom simple ou se terminer par .$DOMAIN) → ignoré."
    continue
  fi
  EXTRA_FQDN="$EXTRA_HOST.$DOMAIN"

  # --- Enregistrement A ---
  if has_record "$ZONE_FILE" "$EXTRA_HOST" A "$EXTRA_IP"; then
    echo "ℹ️  L'enregistrement A $EXTRA_FQDN → $EXTRA_IP existe déjà."
    ADD_A=0
  elif has_record "$ZONE_FILE" "$EXTRA_HOST" A || has_record "$ZONE_FILE" "$EXTRA_HOST" CNAME; then
    echo "⚠️  $EXTRA_FQDN possède déjà un enregistrement A ou CNAME."
    if confirm "   Ajouter quand même $EXTRA_IP ?"; then ADD_A=1; else continue; fi
  else
    ADD_A=1
  fi

  # --- Enregistrement PTR ---
  IFS='.' read -r o1 o2 o3 o4 <<< "$EXTRA_IP"
  REV_ZONE="$o3.$o2.$o1.in-addr.arpa"
  REV_FILE=${REV_FILES[$REV_ZONE]:-}
  ADD_PTR=0
  if [[ -z $REV_FILE ]]; then
    echo "⚠️  Pas de zone inverse $REV_ZONE : aucun PTR ne sera créé."
  elif [[ ! -f $REV_FILE ]]; then
    echo "⚠️  Le fichier $REV_FILE n'existe pas : aucun PTR ne sera créé."
  elif has_record "$REV_FILE" "$o4" PTR "$EXTRA_FQDN."; then
    echo "ℹ️  Le PTR $EXTRA_IP → $EXTRA_FQDN existe déjà."
  elif has_record "$REV_FILE" "$o4" PTR; then
    echo "⚠️  $EXTRA_IP possède déjà un PTR vers un autre nom → PTR non ajouté."
  else
    ADD_PTR=1
  fi

  if (( ADD_A == 0 && ADD_PTR == 0 )); then
    echo "ℹ️  Rien à ajouter."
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
  echo "ℹ️  Aucune modification effectuée."
  exit 0
fi

# === Incrément du numéro de série des zones modifiées ===
for file in "${!MODIFIED[@]}"; do
  if ! bump_serial "$file"; then
    echo "⚠️  Numéro de série introuvable dans $file : pensez à l'incrémenter manuellement."
  fi
done

# === Vérification de la configuration BIND (restauration en cas d'erreur) ===
echo
echo "🔍 Vérification de la configuration BIND..."
if ! named-checkconf; then
  restore_all; echo "❌ Erreur de configuration générale."; exit 1
fi
for file in "${!MODIFIED[@]}"; do
  if ! named-checkzone "${MODIFIED[$file]}" "$file"; then
    restore_all; echo "❌ Erreur dans $file"; exit 1
  fi
done

# === Rechargement de BIND9 ===
if rndc status >/dev/null 2>&1 && rndc reload >/dev/null 2>&1; then
  echo "✅ Zones rechargées (rndc reload)."
else
  if systemctl cat named.service >/dev/null 2>&1; then SERVICE="named"; else SERVICE="bind9"; fi
  systemctl restart "$SERVICE" || { restore_all; echo "❌ Échec du redémarrage de $SERVICE"; exit 1; }
  echo "✅ Service $SERVICE redémarré."
fi

# === Test de résolution des enregistrements ajoutés ===
if command -v dig >/dev/null 2>&1; then
  echo
  echo "🔎 Vérification avec dig :"
  sleep 1
  for entry in "${ADDED[@]}"; do
    name=${entry%%|*}; ip=${entry##*|}
    if dig @127.0.0.1 "$name" A +short +time=2 +tries=1 2>/dev/null | grep -qxF "$ip"; then
      echo "   ✅ $name → $ip"
    else
      echo "   ⚠️  $name ne résout pas (encore) vers $ip"
    fi
  done
fi

echo
echo "✅ Tous les enregistrements ont été traités (sauvegardes : *.bak.$STAMP)."
