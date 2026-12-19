#!/usr/bin/env bash
# =============================================================================
# restore.sh — restaure une archive faite par backup.sh (Zigbee2MQTT/JeeZigbee,
# Matterbridge, fichiers supplémentaires). À lancer SUR LE PI, en utilisateur
# normal ayant sudo (l'alias SSH du NAS est celui de cet utilisateur).
#
#   ./restore.sh --list                    archives disponibles sur le NAS
#   ./restore.sh                           restaure la plus récente du NAS
#   ./restore.sh 2026-12-19                restaure celle de cette date (NAS)
#   ./restore.sh /chemin/archive.tar.gz    restaure un fichier local
#
# Options :
#   -p, --parts LISTE   z2m,matterbridge,extra (défaut : tout)
#       --clean         vide les dossiers restaurés avant extraction (sinon :
#                       fusion, les fichiers apparus depuis restent en place)
#   -r, --root DIR      extrait sous DIR (test) : aucun service touché
#
# Matterbridge (ses node_modules ne sont pas sauvegardés) :
#   par défaut, matterbridge et ses plugins absents sont réinstallés par npm,
#   dans les versions notées dans l'archive ; l'unité systemd est restaurée et
#   activée si elle manque, puis le service est démarré.
#       --reinstall-mb  réinstalle matterbridge et ses plugins même s'ils sont là
#       --mb-latest     installe les dernières versions plutôt que celles notées
#       --no-install    n'installe rien par npm
#   -n, --dry-run       affiche ce qui serait fait, ne change rien
#   -y, --yes           pas de confirmation
#
# Déroulé : vérif. de l'archive → copie de l'état actuel dans
# /var/tmp/jeedom-pre-restore-*.tar.gz → arrêt du démon JeeZigbee (mode
# automatique de Jeedom suspendu) et de Matterbridge → extraction →
# propriétaires → (ré)installation npm de Matterbridge → daemon-reload →
# relance des services. En cas d'erreur, les services arrêtés sont relancés.
# =============================================================================
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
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
: "${ARCHIVE_PREFIX:=jeedom-config}"
: "${Z2M_DATA:=/var/www/html/plugins/z2m/data}"
: "${Z2M_OWNER:=www-data:www-data}"
: "${JEEDOM_PLUGIN:=z2m}"
: "${JEEDOM_ROOT:=/var/www/html}"
: "${MB_USER:=}"
: "${MB_SERVICE:=matterbridge}"
: "${EXTRA_SERVICES:=theengs}"

PARTS="z2m,matterbridge,extra"; MB_INSTALL=1; MB_LATEST=0; CLEAN=0; ROOT=/; DRY=0; YES=0; LIST=0; SRC=latest
usage() { sed -n '2,/^# =====/{s/^# \{0,1\}//;/^=====/d;p}' "$0"; exit "${1:-0}"; }
while (($#)); do
    case "$1" in
        -l|--list) LIST=1 ;;
        -p|--parts) PARTS="$2"; shift ;;
        --clean) CLEAN=1 ;;
        --reinstall-mb) MB_INSTALL=2 ;;
        --mb-latest) MB_LATEST=1 ;;
        --no-install) MB_INSTALL=0 ;;
        -r|--root) ROOT="$(readlink -m "$2")"; shift ;;
        -n|--dry-run) DRY=1 ;;
        -y|--yes) YES=1 ;;
        -h|--help) usage ;;
        -*) echo "option inconnue : $1" >&2; usage 2 ;;
        *) SRC="$1" ;;
    esac
    shift
done
has_part() { [[ ",$PARTS," == *",$1,"* ]]; }

say()  { printf '\033[1m==>\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[33mATTENTION :\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31mERREUR :\033[0m %s\n' "$*" >&2; exit 1; }
run()  { if ((DRY)); then printf '   [simulation] %s\n' "$*" >&2; else "$@"; fi; }
q()    { printf '%q' "$1"; }
SSH=(ssh -o BatchMode=yes)

if ((LIST)); then
    "${SSH[@]}" "$NAS_HOST" "cd $(q "$NAS_DIR") && ls -lh $(q "$ARCHIVE_PREFIX")-*.tar.gz"
    exit 0
fi

sudo -v || die "sudo est nécessaire"
LIVE=0; [[ "$ROOT" == / ]] && ((!DRY)) && LIVE=1

WORK="$(mktemp -d /var/tmp/jeedom-restore.XXXXXX)"
STOPPED_Z2M=0; STOPPED_MB=0; AUTOMODE=""
jeedom_php() { sudo -u www-data php -r "require_once '$JEEDOM_ROOT/core/php/core.inc.php'; $1"; }
start_services() {
    if ((STOPPED_MB)); then say "démarrage de $MB_SERVICE"; sudo systemctl start "$MB_SERVICE" || warn "échec du démarrage de $MB_SERVICE"; STOPPED_MB=0; fi
    if ((STOPPED_Z2M)); then
        say "démarrage du démon $JEEDOM_PLUGIN"
        jeedom_php "$JEEDOM_PLUGIN::deamon_start();" >/dev/null || warn "relancer le démon depuis Jeedom"
        [[ -n "$AUTOMODE" ]] && jeedom_php "config::save('deamonAutoMode', '$AUTOMODE', '$JEEDOM_PLUGIN');"
        STOPPED_Z2M=0
    fi
}
on_exit() {
    local rc=$?
    ((rc)) && { warn "restauration interrompue (code $rc) : relance des services arrêtés"; start_services; }
    rm -rf -- "$WORK"
    exit "$rc"
}
trap on_exit EXIT

# ---- 1. Récupération et vérification de l'archive ----------------------------
if [[ -f "$SRC" ]]; then
    ARCHIVE="$SRC"
else
    if [[ "$SRC" == latest ]]; then
        SRC="$("${SSH[@]}" "$NAS_HOST" "cd $(q "$NAS_DIR") && ls -1 $(q "$ARCHIVE_PREFIX")-????-??-??.tar.gz | sort | tail -1")"
        [[ -n "$SRC" ]] || die "aucune archive dans $NAS_HOST:$NAS_DIR"
    elif [[ "$SRC" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
        SRC="$ARCHIVE_PREFIX-$SRC.tar.gz"
    fi
    say "téléchargement de $NAS_HOST:$NAS_DIR/$SRC"
    rsync -t -e "${SSH[*]}" "$NAS_HOST:$NAS_DIR/$SRC" "$WORK/" || die "téléchargement impossible"
    ARCHIVE="$WORK/$(basename "$SRC")"
fi
gzip -t "$ARCHIVE" || die "archive corrompue : $ARCHIVE"
tar -tzf "$ARCHIVE" | sed 's|/$||' >"$WORK/list"
say "archive : $ARCHIVE"
tar -xzOf "$ARCHIVE" _meta/MANIFEST.txt 2>/dev/null | sed -n '1,/^--- sha256/p' | sed '$d;s/^/    /' >&2 || true

# ---- 2. Que restaure-t-on ? ---------------------------------------------------
Z2M_MEMBER="${Z2M_DATA#/}"
MB_MEMBERS=(); EXTRA_MEMBERS=(); TRANSFORM=()
mapfile -t MB_MEMBERS < <(grep -E '^home/[^/]+/(\.matterbridge|Matterbridge)$' "$WORK/list" || true)
mapfile -t EXTRA_MEMBERS < <(grep -vE "^(_meta|$Z2M_MEMBER|home/[^/]+/(\.matterbridge|Matterbridge))(/|$)" "$WORK/list" || true)

SRC_HOME=""; MB_GROUP=""
if has_part matterbridge && ((${#MB_MEMBERS[@]})); then
    SRC_HOME="$(dirname "${MB_MEMBERS[0]}")"                     # ex. home/utilisateur
    MB_USER="${MB_USER:-$(basename "$SRC_HOME")}"
    getent passwd "$MB_USER" >/dev/null || die "utilisateur Matterbridge « $MB_USER » inexistant (régler MB_USER)"
    DST_HOME="$(getent passwd "$MB_USER" | cut -d: -f6)"; DST_HOME="${DST_HOME#/}"
    MB_GROUP="$(id -gn "$MB_USER")"
    [[ "$SRC_HOME" != "$DST_HOME" ]] && TRANSFORM=(--transform "s|^$SRC_HOME/|$DST_HOME/|")
fi

TARGETS=(); MEMBERS=()
if has_part z2m; then
    grep -qx "$Z2M_MEMBER" "$WORK/list" || die "$Z2M_DATA absent de l'archive"
    TARGETS+=("$Z2M_DATA"); MEMBERS+=("$Z2M_MEMBER")
fi
if has_part matterbridge; then
    for m in "${MB_MEMBERS[@]}"; do TARGETS+=("/$DST_HOME/${m#"$SRC_HOME"/}"); MEMBERS+=("$m"); done
fi
if has_part extra; then
    for m in "${EXTRA_MEMBERS[@]}"; do
        # seulement les fichiers de premier rang (pas leurs dossiers parents)
        grep -q "^$m/" "$WORK/list" && continue
        TARGETS+=("/$m"); MEMBERS+=("$m")
    done
fi
((${#TARGETS[@]})) || die "rien à restaurer (parties : $PARTS)"

# Matterbridge : unité systemd manquante et paquets npm à (ré)installer
MB_UNIT_MEMBER=""; MB_PKGS=(); MB_WANT=()
if has_part matterbridge && ((${#MB_MEMBERS[@]})); then
    u="etc/systemd/system/$MB_SERVICE.service"
    if [[ "$ROOT" == / ]] && ! systemctl cat "$MB_SERVICE" >/dev/null 2>&1 \
        && grep -qx "$u" "$WORK/list" && [[ " ${MEMBERS[*]} " != *" $u "* ]]; then
        MB_UNIT_MEMBER="$u"; TARGETS+=("/$u"); MEMBERS+=("$u")
    fi
    manifest="$(tar -xzOf "$ARCHIVE" _meta/MANIFEST.txt 2>/dev/null || true)"
    mbver="$(sed -n 's/^matterbridge *:.* \([0-9][0-9.]*\)$/\1/p' <<<"$manifest")"
    mapfile -t plugins < <(sed -n 's/^plugins npm *: //p' <<<"$manifest" | tr ' ' '\n' | grep . || true)
    if ((${#plugins[@]} == 0)); then   # archive ancienne : d'après les fichiers *.config.json
        mapfile -t plugins < <(grep -oE '^home/[^/]+/\.matterbridge/matterbridge-[^/]+\.config\.json$' "$WORK/list" |
            sed -E 's|.*/(.*)\.config\.json$|\1|' || true)
    fi
    MB_WANT=("matterbridge${mbver:+@$mbver}" "${plugins[@]}")
    if ((MB_INSTALL)); then
        installed="$(npm ls -g --depth=0 --json 2>/dev/null || echo '{}')"
        for pkg in "${MB_WANT[@]}"; do
            [[ "$pkg" =~ ^(@?[^@]+)(@(.+))?$ ]] || continue
            name="${BASH_REMATCH[1]}"
            ((MB_LATEST)) && pkg="$name@latest"
            have="$(jq -r --arg n "$name" '.dependencies[$n].version // empty' <<<"$installed" 2>/dev/null || true)"
            if [[ -z "$have" || "$MB_INSTALL" == 2 ]]; then MB_PKGS+=("$pkg"); fi
        done
    fi
    if ((${#MB_PKGS[@]})); then
        command -v npm >/dev/null || die "npm absent : installer Node.js (dépendances de JeeZigbee dans Jeedom, ou sudo apt install nodejs npm), puis relancer"
        nodemaj="$(node -v 2>/dev/null | sed -E 's/^v([0-9]+).*/\1/')"
        [[ "${nodemaj:-0}" -ge 18 ]] || warn "Node.js $(node -v 2>/dev/null) : Matterbridge demande Node 18 ou plus récent"
    fi
fi

echo >&2
say "cible : $ROOT$( ((DRY)) && echo '  (SIMULATION)')$([[ "$ROOT" != / ]] && echo '  (dossier de test : aucun service touché)')"
for t in "${TARGETS[@]}"; do echo "    $t" >&2; done
[[ -n "$MB_UNIT_MEMBER" ]] && echo "    (unité $MB_SERVICE absente du système : restaurée et activée)" >&2
if ((${#MB_PKGS[@]})); then
    echo "    + npm install -g ${MB_PKGS[*]}$([[ "$ROOT" != / ]] && echo '  (ignoré en mode --root)')" >&2
fi
((CLEAN)) && warn "--clean : ces dossiers seront vidés avant extraction"
if ((!YES && !DRY)); then
    read -r -p "Continuer ? [o/N] " ans
    [[ "$ans" =~ ^[oOyY]$ ]] || die "abandon"
fi

# ---- 3. Copie de l'état actuel --------------------------------------------------
if ((LIVE)); then
    SNAP="/var/tmp/jeedom-pre-restore-$(date +%F-%H%M%S).tar.gz"
    existing=(); for t in "${TARGETS[@]}"; do sudo test -e "$t" && existing+=("${t#/}"); done
    if ((${#existing[@]})); then
        # shellcheck disable=SC2024  # voulu : fichier à l'utilisateur, en 600
        sudo tar -C / -czpf - --numeric-owner --exclude=node_modules "${existing[@]}" >"$SNAP"
        say "état actuel sauvegardé dans $SNAP"
    fi
fi

# ---- 4. Arrêt des services ----------------------------------------------------
if ((LIVE)); then
    if has_part z2m; then
        AUTOMODE="$(jeedom_php "echo config::byKey('deamonAutoMode', '$JEEDOM_PLUGIN', 1);" 2>/dev/null || true)"
        say "arrêt du démon $JEEDOM_PLUGIN (gestion automatique suspendue)"
        jeedom_php "config::save('deamonAutoMode', 0, '$JEEDOM_PLUGIN');"
        STOPPED_Z2M=1
        jeedom_php "$JEEDOM_PLUGIN::deamon_stop();" >/dev/null
    fi
    if has_part matterbridge && systemctl is-active --quiet "$MB_SERVICE"; then
        say "arrêt de $MB_SERVICE"; STOPPED_MB=1; sudo systemctl stop "$MB_SERVICE"
    fi
elif ((DRY)); then
    has_part z2m && run "arrêt du démon $JEEDOM_PLUGIN"
    has_part matterbridge && run "systemctl stop $MB_SERVICE"
fi

# ---- 5. Extraction ------------------------------------------------------------
[[ "$ROOT" != / ]] && run sudo mkdir -p "$ROOT"
if ((CLEAN)); then
    for t in "${TARGETS[@]}"; do sudo test -d "$ROOT$t" && run sudo find "${ROOT%/}$t" -mindepth 1 -delete; done
fi
say "extraction"
run sudo tar -xzpf "$ARCHIVE" -C "$ROOT" --numeric-owner "${TRANSFORM[@]}" "${MEMBERS[@]}"

# ---- 6. Propriétaires ----------------------------------------------------------
say "propriétaires"
has_part z2m && run sudo chown -R "$Z2M_OWNER" "${ROOT%/}$Z2M_DATA"
if has_part matterbridge && [[ -n "$MB_GROUP" ]]; then
    for m in "${MB_MEMBERS[@]}"; do run sudo chown -R "$MB_USER:$MB_GROUP" "${ROOT%/}/$DST_HOME/${m#"$SRC_HOME"/}"; done
fi
if has_part extra; then
    for m in "${EXTRA_MEMBERS[@]}"; do [[ "$m" != etc/* ]] || run sudo chown root:root "${ROOT%/}/$m"; done
fi
[[ -z "$MB_UNIT_MEMBER" ]] || run sudo chown root:root "${ROOT%/}/$MB_UNIT_MEMBER"

# ---- 6 bis. (Ré)installation de Matterbridge et de ses plugins -------------------
if ((${#MB_PKGS[@]})); then
    if [[ "$ROOT" != / ]]; then
        say "mode --root : installation npm ignorée (${MB_PKGS[*]})"
    else
        say "installation npm : ${MB_PKGS[*]} (quelques minutes sur un Pi)"
        run sudo npm install -g --no-fund --no-audit "${MB_PKGS[@]}"
    fi
fi

# ---- 7. Relance -----------------------------------------------------------------
if ((LIVE)); then
    extra_list="$(printf '%s\n' "${EXTRA_MEMBERS[@]}")"
    if has_part extra && grep -q '^etc/systemd/' <<<"$extra_list"; then
        sudo systemctl daemon-reload
        for s in $EXTRA_SERVICES; do say "redémarrage de $s"; sudo systemctl restart "$s" || warn "échec : $s"; done
    elif [[ -n "$MB_UNIT_MEMBER" ]]; then
        sudo systemctl daemon-reload
    fi
    if has_part matterbridge && ((${#MB_MEMBERS[@]})); then
        if [[ -n "$MB_UNIT_MEMBER" ]] || ! systemctl is-enabled --quiet "$MB_SERVICE" 2>/dev/null; then
            say "activation de $MB_SERVICE au démarrage"; sudo systemctl enable "$MB_SERVICE" || warn "échec : enable $MB_SERVICE"
        fi
        STOPPED_MB=1   # => démarré par start_services, même s'il ne tournait pas avant
    fi
    start_services
elif ((DRY)); then
    has_part extra && run "systemctl daemon-reload && systemctl restart $EXTRA_SERVICES"
    [[ -n "$MB_UNIT_MEMBER" ]] && run "systemctl daemon-reload && systemctl enable $MB_SERVICE"
    has_part matterbridge && run "systemctl start $MB_SERVICE"
    has_part z2m && run "démarrage du démon $JEEDOM_PLUGIN"
fi

# ---- 8. Contrôle final de Matterbridge ---------------------------------------------
if has_part matterbridge && ((${#MB_WANT[@]})) && ((!DRY)) && [[ "$ROOT" == / ]]; then
    installed="$(npm ls -g --depth=0 --json 2>/dev/null || echo '{}')"
    missing=()
    for pkg in "${MB_WANT[@]}"; do
        [[ "$pkg" =~ ^(@?[^@]+) ]] && n="${BASH_REMATCH[1]}"
        jq -e --arg n "$n" '.dependencies[$n]' <<<"$installed" >/dev/null 2>&1 || missing+=("$pkg")
    done
    if ((${#missing[@]})); then
        warn "paquets Matterbridge absents : ${missing[*]}"
        echo "    sudo npm install -g ${missing[*]} && sudo systemctl restart $MB_SERVICE" >&2
    else
        say "matterbridge et plugins présents : $(jq -r '[.dependencies | to_entries[] | select(.key|test("^matterbridge")) | "\(.key)@\(.value.version)"] | join(" ")' <<<"$installed")"
    fi
    sleep 3
    systemctl is-active --quiet "$MB_SERVICE" && say "$MB_SERVICE actif" || warn "$MB_SERVICE ne tourne pas : journalctl -u $MB_SERVICE -n 50"
fi

say "terminé$( ((DRY)) && echo ' (simulation : aucune modification)')"
((LIVE)) && echo "    Vérifier : interface Z2M (port 8080), journalctl -u $MB_SERVICE -f, appareils dans Alexa." >&2
exit 0
