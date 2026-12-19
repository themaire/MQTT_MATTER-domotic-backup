#!/usr/bin/env bash
# install.sh — installe (ou met à jour) jeedom-config-backup sur le Pi.
#   ./install.sh             installe dans /opt/jeedom-config-backup, sans activer le timer
#   ./install.sh --enable    ... et active le timer
# À lancer en utilisateur normal (celui qui fera les sauvegardes), avec sudo.
set -euo pipefail
PREFIX="${PREFIX:-/opt/jeedom-config-backup}"
SRC="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
ENABLE=0; [[ "${1:-}" == --enable ]] && ENABLE=1
[[ $EUID -ne 0 ]] || { echo "Lancer en utilisateur normal (sudo est appelé au besoin)." >&2; exit 1; }
RUN_USER="$(id -un)"; RUN_GROUP="$(id -gn)"

for c in tar gzip rsync ssh jq mosquitto_pub mosquitto_sub flock; do
    command -v "$c" >/dev/null || echo "ATTENTION : commande manquante : $c (sudo apt install ...)" >&2
done

sudo install -d -o root -g root -m 755 "$PREFIX"
sudo install -o root -g root -m 755 "$SRC/backup.sh" "$SRC/restore.sh" "$PREFIX/"
sudo install -o root -g root -m 644 "$SRC/README.md" "$SRC/.env.example" "$PREFIX/"
if [[ -f "$SRC/.env" ]]; then
    sudo install -o root -g root -m 644 "$SRC/.env" "$PREFIX/.env"
elif [[ ! -f "$PREFIX/.env" ]]; then
    sudo install -o root -g root -m 644 "$SRC/.env.example" "$PREFIX/.env"
    echo "→ $PREFIX/.env créé depuis .env.example : à relire (sudoedit $PREFIX/.env)"
fi

ONCAL="$(sed -n 's/^BACKUP_ONCALENDAR=//p' "$PREFIX/.env" | tail -1)"; ONCAL="${ONCAL:-*-*-* 21:00}"
for u in service timer; do
    sed -e "s|@PREFIX@|$PREFIX|g" -e "s|@USER@|$RUN_USER|g" -e "s|@GROUP@|$RUN_GROUP|g" -e "s|@ONCALENDAR@|$ONCAL|g" \
        "$SRC/systemd/jeedom-config-backup.$u.in" | sudo tee "/etc/systemd/system/jeedom-config-backup.$u" >/dev/null
done
sudo ln -sfn "$PREFIX/backup.sh" /usr/local/bin/jeedom-config-backup
sudo ln -sfn "$PREFIX/restore.sh" /usr/local/bin/jeedom-config-restore
sudo systemctl daemon-reload
((ENABLE)) && sudo systemctl enable --now jeedom-config-backup.timer

NAS_HOST="$(sed -n 's/^NAS_HOST=//p' "$PREFIX/.env" | tail -1)"
ssh -o BatchMode=yes -o ConnectTimeout=10 "${NAS_HOST:-dn}" true 2>/dev/null \
    && echo "SSH vers ${NAS_HOST:-dn} : OK" \
    || echo "ATTENTION : « ssh ${NAS_HOST:-dn} » échoue sans mot de passe : voir README, section Prérequis." >&2
echo "Installé dans $PREFIX (utilisateur $RUN_USER, timer : $ONCAL, $(systemctl is-enabled jeedom-config-backup.timer 2>/dev/null || true))."
