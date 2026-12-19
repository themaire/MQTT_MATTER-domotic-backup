#!/usr/bin/env bash
# =============================================================================
# backup.sh — sauvegarde quotidienne de la configuration Zigbee2MQTT (plugin
# Jeedom JeeZigbee) et Matterbridge vers un NAS, par SSH/rsync.
#
# Réglages : .env à côté du script (voir .env.example) ; une variable
# d'environnement déjà définie l'emporte. Restauration : restore.sh / README.md.
#
# Archive <ARCHIVE_PREFIX>-AAAA-MM-JJ.tar.gz (chemins relatifs à /) :
#   <Z2M_DATA>/                     données Z2M (clé réseau !), sans log/
#   <home MB_USER>/.matterbridge/   config, plugins, appairage Matter
#   <home MB_USER>/Matterbridge/    répertoire de travail
#   <EXTRA_PATHS>                   ex. unités systemd
#   _meta/MANIFEST.txt              date, versions, sha256
#
# Cohérence : on demande d'abord à Z2M une sauvegarde par MQTT
# (bridge/request/backup) : il relit l'adaptateur et réécrit
# coordinator_backup.json. Le zip qu'il renvoie n'est PAS conservé : sous
# JeeZigbee, ZIGBEE2MQTT_DATA contient « core/class/../../ » et Z2M tronque les
# noms de fichiers du zip (configuration.yaml → « l »).
# On copie ensuite à chaud, sans arrêter aucun service : Z2M et Matterbridge
# écrivent par remplacement atomique et ces fichiers changent peu.
# Sans réponse de Z2M, la sauvegarde continue (copie à chaud seule, WARN).
#
# NAS éteint : si NAS_PING=1 et que le NAS ne répond pas au ping (NAS_PING_TRIES
# essais espacés de NAS_PING_WAIT s), la sauvegarde est sautée : [SAUTÉE], code 0.
#
# Sécurité : umask 077, archive 600, dossier distant 700, dossier de travail
# supprimé en sortie, identifiants MQTT jamais sur une ligne de commande.
# Code de retour non nul en cas d'échec ; journal dans LOG_FILE et journald.
# =============================================================================
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

# Charge KEY=valeur depuis un fichier sans l'exécuter ; l'environnement gagne.
load_env() {
    local f="$1" line k v
    [[ -r "$f" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
        k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"
        v="${v%"${v##*[![:space:]]}"}"
        [[ "$v" =~ ^\"(.*)\"$ || "$v" =~ ^\'(.*)\'$ ]] && v="${BASH_REMATCH[1]}"
        [[ -v "$k" ]] || printf -v "$k" '%s' "$v"
    done <"$f"
}
load_env "${ENV_FILE:-$SCRIPT_DIR/.env}"

: "${NAS_HOST:=dn}"
: "${NAS_DIR:=/volume1/raspberrypi/jeedom_bkp/backup_MQTT_MATTERBRIDGE}"
: "${KEEP:=30}"
: "${ARCHIVE_PREFIX:=jeedom-config}"
: "${UPLOAD_DOCS:=1}"
: "${NAS_PING:=1}"
: "${NAS_PING_TRIES:=3}"
: "${NAS_PING_WAIT:=20}"
: "${Z2M_DATA:=/var/www/html/plugins/z2m/data}"
: "${MQTT_TIMEOUT:=120}"
: "${MB_USER:=}"
: "${EXTRA_PATHS=/etc/systemd/system/matterbridge.service /etc/systemd/system/theengs.service}"
: "${LOG_FILE:=}"
: "${LOCAL_ONLY:=0}"          # 1 = fabrique l'archive dans ~/backup-test sans l'envoyer
: "${WORK_PARENT:=/var/tmp}"

MB_USER="${MB_USER:-$(id -un)}"
MB_HOME="$(getent passwd "$MB_USER" | cut -d: -f6)"
LOG_FILE="${LOG_FILE:-$HOME/.local/state/jeedom-config-backup.log}"
NAME="${ARCHIVE_PREFIX}-$(date +%F).tar.gz"
SSH_OPTS=(-o BatchMode=yes)

mkdir -p "$(dirname "$LOG_FILE")"
log() {
    local msg
    msg="$(date '+%F %T') [$1] $2"
    echo "$msg" >&2
    echo "$msg" >>"$LOG_FILE"
    # Sous systemd, stderr va déjà dans le journal : pas de doublon via logger.
    [[ -n "${INVOCATION_ID:-}" ]] || logger -t jeedom-config-backup -- "[$1] $2" 2>/dev/null || true
}

WORK=""; SKIPPED=0
on_exit() {
    local rc=$?
    [[ -n "$WORK" && -d "$WORK" ]] && rm -rf -- "$WORK"
    if ((SKIPPED)); then :
    elif ((rc == 0)); then log OK "sauvegarde $NAME terminée"; else log ÉCHEC "code $rc (ligne ${FAIL_LINE:-?})"; fi
    exit "$rc"
}
trap 'FAIL_LINE=$LINENO' ERR
trap on_exit EXIT

exec 9>"${XDG_RUNTIME_DIR:-/tmp}/jeedom-config-backup.lock"
flock -n 9 || { log ÉCHEC "une sauvegarde est déjà en cours"; exit 75; }
sudo -n true || { log ÉCHEC "sudo sans mot de passe indisponible"; exit 77; }

# ---- 0. Le NAS est-il allumé ? -------------------------------------------------
if [[ "$NAS_PING" == 1 && "$LOCAL_ONLY" != 1 ]]; then
    NAS_ADDR="$(ssh -G "$NAS_HOST" 2>/dev/null | awk '$1 == "hostname" { print $2; exit }')"
    NAS_ADDR="${NAS_ADDR:-$NAS_HOST}"
    for ((i = 1; ; i++)); do
        ping -c 1 -W 3 "$NAS_ADDR" >/dev/null 2>&1 && break
        if ((i >= NAS_PING_TRIES)); then
            SKIPPED=1
            log SAUTÉE "le NAS ($NAS_ADDR) ne répond pas au ping après $i essais : pas de sauvegarde aujourd'hui"
            exit 0
        fi
        sleep "$NAS_PING_WAIT"
    done
fi

WORK="$(mktemp -d "$WORK_PARENT/jeedom-backup.XXXXXX")"
mkdir -m 700 "$WORK/_meta" "$WORK/xdg"
log INFO "début → $NAS_HOST:$NAS_DIR/$NAME"

# ---- 1. Demande de sauvegarde à Zigbee2MQTT ---------------------------------
Z2M_CONF=""
yaml_get() { # bloc clé  (YAML simple, bloc de premier niveau)
    awk -v b="$1" -v k="$2" '
        /^[^ #]/ { inb = ($0 ~ "^" b ":") }
        inb && $0 ~ "^  " k ":" { sub("^  " k ":[ ]*", ""); gsub(/^["\047]|["\047][ ]*$/, ""); print; exit }' <<<"$Z2M_CONF"
}
secret_get() {
    sudo cat "$Z2M_DATA/secret.yaml" 2>/dev/null | awk -v k="$1" '
        $0 ~ "^" k ":" { sub("^" k ":[ ]*", ""); gsub(/^["\047]|["\047][ ]*$/, ""); print; exit }'
}

z2m_backup() {
    local server user pass topic host port
    Z2M_CONF="$(sudo cat "$Z2M_DATA/configuration.yaml")" || return 1
    server="$(yaml_get mqtt server)"; user="$(yaml_get mqtt user)"; pass="$(yaml_get mqtt password)"
    topic="$(yaml_get mqtt base_topic)"; topic="${topic:-zigbee2mqtt}"
    [[ "$user" == '!secret'* ]] && user="$(secret_get "${user#\!secret }")"
    [[ "$pass" == '!secret'* ]] && pass="$(secret_get "${pass#\!secret }")"
    host="${server#*://}"; port="${host##*:}"; host="${host%:*}"
    [[ "$port" =~ ^[0-9]+$ ]] || port=1883

    # Identifiants dans un fichier d'options lu par mosquitto_pub/sub
    # ($XDG_CONFIG_HOME/<nom>) : invisibles dans ps.
    local opts="-h ${host:-127.0.0.1}"$'\n'"-p $port"
    [[ -n "$user" ]] && opts+=$'\n'"-u $user"
    [[ -n "$pass" ]] && opts+=$'\n'"-P $pass"
    printf '%s\n' "$opts" >"$WORK/xdg/mosquitto_sub"
    printf '%s\n' "$opts" >"$WORK/xdg/mosquitto_pub"

    local resp="$WORK/z2m-response.json"
    XDG_CONFIG_HOME="$WORK/xdg" mosquitto_sub -t "$topic/bridge/response/backup" -C 1 -W "$MQTT_TIMEOUT" >"$resp" &
    local sub_pid=$!
    sleep 1
    XDG_CONFIG_HOME="$WORK/xdg" mosquitto_pub -t "$topic/bridge/request/backup" \
        -m "{\"transaction\":\"backup-$$-$RANDOM\"}" || { kill "$sub_pid" 2>/dev/null; return 1; }
    wait "$sub_pid" || return 1
    [[ "$(jq -r .status "$resp")" == ok ]] || { log WARN "Z2M a répondu : $(jq -c 'del(.data)' "$resp")"; return 1; }
    rm -f "$resp"
}

if command -v mosquitto_pub >/dev/null && z2m_backup; then
    log INFO "Z2M : coordinator_backup.json rafraîchi depuis l'adaptateur"
else
    log WARN "Z2M : pas de réponse à bridge/request/backup, copie à chaud seule"
fi
rm -rf "$WORK/xdg"; Z2M_CONF=""

# ---- 2. Manifeste -------------------------------------------------------------
{
    echo "hôte         : $(hostname)  ($(date -Is))"
    echo "matterbridge : $(matterbridge --version 2>/dev/null | tail -1 || echo '?')"
    echo "z2m          : $(sudo jq -r .version "$(dirname "$Z2M_DATA")/resources/zigbee2mqtt/package.json" 2>/dev/null || echo '?')"
    echo "mb_user      : $MB_USER ($MB_HOME)"
    echo "z2m_data     : $Z2M_DATA"
    echo "plugins npm  : $(npm ls -g --depth=0 2>/dev/null | grep -o 'matterbridge-[^ ]*' | tr '\n' ' ')"
    echo "--- sha256"
    sudo sha256sum "$Z2M_DATA"/{configuration.yaml,coordinator_backup.json,database.db,state.json} 2>/dev/null || true
} >"$WORK/_meta/MANIFEST.txt"

# ---- 3. Archive ---------------------------------------------------------------
ARCHIVE="$WORK/$NAME"
paths=("${Z2M_DATA#/}")
for d in "$MB_HOME/.matterbridge" "$MB_HOME/Matterbridge"; do
    [[ -e "$d" ]] && paths+=("${d#/}")
done
for p in $EXTRA_PATHS; do
    if sudo test -e "$p"; then paths+=("${p#/}"); else log WARN "absent, ignoré : $p"; fi
done

rc=0
# shellcheck disable=SC2024  # voulu : l'archive est créée par l'utilisateur (600), pas par root
sudo tar -C / --create --gzip --preserve-permissions --numeric-owner \
    --exclude='node_modules' --exclude='.cache' --exclude='.npm' \
    --exclude="${Z2M_DATA#/}/log" --exclude='*.log.[0-9]*' \
    --warning=no-file-changed \
    "${paths[@]}" -C "$WORK" _meta >"$ARCHIVE" || rc=$?
# tar rend 1 si un fichier a changé pendant la lecture : acceptable à chaud.
((rc <= 1)) || { log ÉCHEC "tar a échoué (code $rc)"; exit "$rc"; }
gzip -t "$ARCHIVE"
SIZE="$(du -h "$ARCHIVE" | cut -f1)"
SUM="$(sha256sum "$ARCHIVE" | cut -d' ' -f1)"
log INFO "archive $NAME : $SIZE, $(tar -tzf "$ARCHIVE" | wc -l) entrées"

if [[ "$LOCAL_ONLY" == 1 ]]; then
    mkdir -p "$HOME/backup-test"; chmod 700 "$HOME/backup-test"
    mv "$ARCHIVE" "$HOME/backup-test/"
    log INFO "LOCAL_ONLY : archive laissée dans ~/backup-test/$NAME"
    exit 0
fi

# ---- 4. Envoi vers le NAS -----------------------------------------------------
q() { printf '%q' "$1"; }   # protège un chemin pour le shell distant
RDIR="$(q "$NAS_DIR")"
ssh "${SSH_OPTS[@]}" "$NAS_HOST" "mkdir -p $RDIR && chmod 700 $RDIR"
if rsync -t --chmod=F600 --partial-dir=.rsync-partial -e "ssh ${SSH_OPTS[*]}" \
        "$ARCHIVE" "$NAS_HOST:$NAS_DIR/" 2>"$WORK/rsync.err"; then
    log INFO "envoi rsync OK"
else
    # DSM refuse rsync over SSH si son service rsync est désactivé : repli SSH.
    log WARN "rsync refusé ($(tr '\n' ' ' <"$WORK/rsync.err")) → repli ssh/cat"
    ssh "${SSH_OPTS[@]}" "$NAS_HOST" "umask 077; cat > $RDIR/.$NAME.part && mv -f $RDIR/.$NAME.part $RDIR/$NAME" <"$ARCHIVE"
fi

REMOTE_SUM="$(ssh "${SSH_OPTS[@]}" "$NAS_HOST" "chmod 600 $RDIR/$NAME; sha256sum $RDIR/$NAME" | cut -d' ' -f1)"
[[ "$REMOTE_SUM" == "$SUM" ]] || { log ÉCHEC "somme sha256 différente sur le NAS"; exit 1; }

# Documentation et script de restauration à côté des archives
if [[ "$UPLOAD_DOCS" == 1 ]]; then
    docs=()
    for f in README.md restore.sh .env.example; do [[ -f "$SCRIPT_DIR/$f" ]] && docs+=("$SCRIPT_DIR/$f"); done
    if ((${#docs[@]})) && rsync -c --chmod=F600 -e "ssh ${SSH_OPTS[*]}" "${docs[@]}" "$NAS_HOST:$NAS_DIR/" 2>/dev/null; then
        ssh "${SSH_OPTS[@]}" "$NAS_HOST" "chmod 700 $RDIR/restore.sh 2>/dev/null; true"
    else
        log WARN "copie de README/restore.sh vers le NAS impossible"
    fi
fi

# ---- 5. Rotation : on garde les $KEEP archives les plus récentes ---------------
ssh "${SSH_OPTS[@]}" "$NAS_HOST" "cd $RDIR && ls -1 $(q "$ARCHIVE_PREFIX")-????-??-??.tar.gz 2>/dev/null | sort -r | tail -n +$((KEEP + 1)) | while read -r f; do rm -f -- \"\$f\" && echo \"supprimé \$f\"; done" |
    while read -r l; do log INFO "rotation : $l"; done
