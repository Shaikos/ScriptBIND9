#!/bin/bash

###############################################################################
# Script d'installation et de configuration automatique de BIND9
# - Installe BIND9 et les outils nécessaires (dig, named-checkzone...)
# - Crée les fichiers de zone directe et inverse
# - Ajoute des enregistrements personnalisés (A + PTR)
# - Vérifie la configuration, restaure les sauvegardes en cas d'erreur
# - Active et redémarre BIND9, ajoute l'entrée principale dans /etc/hosts
# Auteur : Shaikos
# Date : 20/05/2025 - Mise à jour : 08/12/2026
###############################################################################

# === Vérification que le script est exécuté avec bash (avant tout le reste) ===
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

# === Vérification du système (Debian/Ubuntu) ===
if ! command -v apt-get >/dev/null 2>&1; then
  echo "❌ Ce script est prévu pour Debian/Ubuntu (apt-get introuvable)."
  exit 1
fi

BIND_DIR="/etc/bind"
OPTIONS_FILE="$BIND_DIR/named.conf.options"
LOCAL_FILE="$BIND_DIR/named.conf.local"
STAMP="$(date +%Y%m%d-%H%M%S)"
SERIAL="$(date +%Y%m%d)01"
TTL="86400"

# === Fonctions utilitaires ===
die() { echo "❌ $*" >&2; exit 1; }

# Supprime les espaces en début/fin et passe en minuscules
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

# Demande une valeur jusqu'à ce qu'elle soit valide : ask VAR "question" fonction_de_validation [défaut]
ask() {
  local __var=$1 prompt=$2 validator=$3 default=${4:-} answer
  while true; do
    if [[ -n $default ]]; then
      read -rp "$prompt [$default] : " answer
      answer=${answer:-$default}
    else
      read -rp "$prompt : " answer
    fi
    answer=$(normalize "$answer")
    if "$validator" "$answer"; then
      printf -v "$__var" '%s' "$answer"
      return 0
    fi
    echo "⚠️  Valeur invalide, veuillez réessayer."
  done
}

# Sauvegarde horodatée d'un fichier (s'il existe) et mémorisation pour restauration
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
  echo "↩️  Restauration de la configuration précédente..."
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

# === Collecte des informations utilisateur ===
ask DOMAIN   "➡️  Entrez le nom de domaine (ex: mondomaine.local)" valid_domain
ask NS_HOST  "➡️  Entrez le nom d'hôte principal (ex: srv-dns)" valid_label
DEFAULT_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
ask IP       "➡️  Entrez l'adresse IP associée (ex: 192.168.0.10)" valid_ipv4 "$DEFAULT_IP"

read -rp "➡️  Redirecteurs DNS (séparés par des espaces) [8.8.8.8 1.1.1.1] : " FWD_INPUT
FWD_INPUT=${FWD_INPUT:-"8.8.8.8 1.1.1.1"}
FORWARDERS=""
for fwd in $FWD_INPUT; do
  if valid_ipv4 "$fwd"; then
    FORWARDERS+="    $fwd;"$'\n'
  else
    echo "⚠️  Redirecteur $fwd invalide → ignoré."
  fi
done
[[ -n $FORWARDERS ]] || die "Aucun redirecteur valide."

if command -v ip >/dev/null 2>&1 && ! ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -qxF "$IP"; then
  echo "⚠️  L'adresse $IP n'est configurée sur aucune interface de cette machine."
  read -rp "   Continuer quand même ? [o/N] : " CONFIRM
  [[ ${CONFIRM,,} == o* || ${CONFIRM,,} == y* ]] || exit 1
fi

# === Déduction automatique de la zone inverse (/24) ===
IFS='.' read -r o1 o2 o3 o4 <<< "$IP"
REVERSE_ZONE="$o3.$o2.$o1.in-addr.arpa"
SUBNET="$o1.$o2.$o3"
FQDN="$NS_HOST.$DOMAIN"
ZONE_FILE="$BIND_DIR/db.$DOMAIN"
REVERSE_ZONE_FILE="$BIND_DIR/db.$o3.$o2.$o1"
echo "ℹ️  Zone inverse déduite automatiquement : $REVERSE_ZONE"

if [[ -f $LOCAL_FILE ]] && grep -qE '^[[:space:]]*zone[[:space:]]+"' "$LOCAL_FILE"; then
  echo "⚠️  $LOCAL_FILE contient déjà des zones : il sera remplacé (une sauvegarde sera créée)."
  read -rp "   Continuer ? [o/N] : " CONFIRM
  [[ ${CONFIRM,,} == o* || ${CONFIRM,,} == y* ]] || exit 1
fi

echo "🛠 Installation de BIND9 et configuration DNS pour le domaine $DOMAIN..."

# === Installation des paquets nécessaires ===
export DEBIAN_FRONTEND=noninteractive
apt-get update || die "Échec de apt-get update."
if apt-cache show bind9-utils >/dev/null 2>&1; then
  PKGS=(bind9 bind9-utils bind9-dnsutils)
else
  PKGS=(bind9 bind9utils dnsutils)   # anciennes versions (Debian 10)
fi
apt-get install -y "${PKGS[@]}" || die "Échec de l'installation de ${PKGS[*]}."

# === Nom du service (named sur les versions récentes, bind9 sur les anciennes) ===
if systemctl cat named.service >/dev/null 2>&1; then
  SERVICE="named"
else
  SERVICE="bind9"
fi

# === Sauvegarde des fichiers de configuration existants ===
for f in "$OPTIONS_FILE" "$LOCAL_FILE" "$ZONE_FILE" "$REVERSE_ZONE_FILE" /etc/hosts; do
  backup "$f"
done

# === Configuration globale de BIND9 ===
# La récursion est limitée au réseau local pour ne pas créer de résolveur ouvert.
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

# === Déclaration des zones DNS (directe et inverse) ===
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

# === En-tête SOA commun ===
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

# === Création du fichier de zone directe ===
{
  soa_header
  printf '%-12s IN  A     %s\n' "$NS_HOST" "$IP"
} > "$ZONE_FILE"

# === Création du fichier de zone inverse ===
{
  soa_header
  printf '%-12s IN  PTR   %s.\n' "$o4" "$FQDN"
} > "$REVERSE_ZONE_FILE"

# === Ajout d'enregistrements personnalisés (A et PTR) ===
echo
echo "📌 Ajout d'enregistrements supplémentaires (A + PTR) dans le réseau $SUBNET.x"
echo "   (laisser l'adresse IP vide pour terminer)"
declare -A USED_IPS=(["$IP"]=1)
declare -A USED_HOSTS=(["$NS_HOST"]=1)
i=1
while true; do
  read -rp "📝 [$i] Adresse IP : " EXTRA_IP
  EXTRA_IP=$(normalize "$EXTRA_IP")
  [[ -z $EXTRA_IP ]] && break

  if ! valid_ipv4 "$EXTRA_IP"; then
    echo "⚠️  Adresse IP invalide → ignorée."
    continue
  fi
  if [[ ${EXTRA_IP%.*} != "$SUBNET" ]]; then
    echo "⚠️  L'adresse IP $EXTRA_IP n'appartient pas au sous-réseau $SUBNET.x → ignorée."
    continue
  fi
  if [[ -n ${USED_IPS[$EXTRA_IP]:-} ]]; then
    echo "⚠️  L'adresse IP $EXTRA_IP est déjà utilisée → ignorée."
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
  if [[ -n ${USED_HOSTS[$EXTRA_HOST]:-} ]]; then
    echo "⚠️  Le nom $EXTRA_HOST est déjà utilisé → ignoré."
    continue
  fi

  printf '%-12s IN  A     %s\n' "$EXTRA_HOST" "$EXTRA_IP" >> "$ZONE_FILE"
  printf '%-12s IN  PTR   %s.\n' "${EXTRA_IP##*.}" "$EXTRA_HOST.$DOMAIN" >> "$REVERSE_ZONE_FILE"
  USED_IPS[$EXTRA_IP]=1
  USED_HOSTS[$EXTRA_HOST]=1
  echo "✅ Enregistrement $EXTRA_HOST.$DOMAIN → $EXTRA_IP ajouté."
  ((i++))
done

# BIND doit pouvoir lire les fichiers de zone
chown root:bind "$ZONE_FILE" "$REVERSE_ZONE_FILE" 2>/dev/null || true
chmod 644 "$ZONE_FILE" "$REVERSE_ZONE_FILE"

# === Vérification de la configuration BIND9 (restauration en cas d'erreur) ===
echo "🔍 Vérification de la configuration BIND..."
named-checkconf || fail_and_restore "Erreur dans la configuration named.conf"
named-checkzone "$DOMAIN" "$ZONE_FILE" || fail_and_restore "Erreur dans $ZONE_FILE"
named-checkzone "$REVERSE_ZONE" "$REVERSE_ZONE_FILE" || fail_and_restore "Erreur dans $REVERSE_ZONE_FILE"

# === Activation et redémarrage de BIND9 ===
systemctl enable "$SERVICE" >/dev/null 2>&1 || true
if ! systemctl restart "$SERVICE"; then
  journalctl -u "$SERVICE" -n 20 --no-pager 2>/dev/null
  fail_and_restore "Le service $SERVICE n'a pas pu redémarrer."
fi

# === Ajout automatique à /etc/hosts ===
if awk -v f="$FQDN" '{for (i = 2; i <= NF; i++) if ($i == f) found = 1} END {exit !found}' /etc/hosts; then
  echo "ℹ️  $FQDN est déjà présent dans /etc/hosts"
else
  printf '%s\t%s %s\n' "$IP" "$FQDN" "$NS_HOST" >> /etc/hosts
  echo "✅ Ajout de $FQDN à /etc/hosts"
fi

# === Test de résolution DNS avec dig ===
echo "🔎 Test de résolution DNS avec dig :"
RESULT=""
for _ in 1 2 3 4 5; do
  RESULT=$(dig @127.0.0.1 "$FQDN" A +short +time=2 +tries=1 2>/dev/null)
  [[ -n $RESULT ]] && break
  sleep 1
done
if [[ $RESULT == "$IP" ]]; then
  echo "   ✅ $FQDN → $RESULT"
else
  echo "   ⚠️  Résolution directe inattendue : '${RESULT:-aucune réponse}'"
fi
RESULT=$(dig @127.0.0.1 -x "$IP" +short +time=2 +tries=1 2>/dev/null)
if [[ $RESULT == "$FQDN." ]]; then
  echo "   ✅ $IP → $RESULT"
else
  echo "   ⚠️  Résolution inverse inattendue : '${RESULT:-aucune réponse}'"
fi

echo
echo "✅ Serveur DNS BIND9 configuré avec succès !"
echo "➡️  Domaine        : $DOMAIN"
echo "➡️  Hôte principal : $FQDN"
echo "➡️  IP             : $IP"
echo "➡️  Zone inverse   : $REVERSE_ZONE"
echo "➡️  Service        : $SERVICE"
echo "➡️  Sauvegardes    : *.bak.$STAMP"
