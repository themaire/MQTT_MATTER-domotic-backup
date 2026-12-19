# jeedom-config-backup

Sauvegarde quotidienne, vers un NAS (Synology ou tout serveur SSH), de la configuration de
**Zigbee2MQTT** tel que l'installe le plugin Jeedom **JeeZigbee**, et de **Matterbridge**
(pont Matter, par exemple pour Alexa). Le tout en bash, avec des outils standards : tar, rsync, ssh.

> ⚠️ Les archives contiennent la **clé réseau Zigbee** et des **mots de passe MQTT**.
> Elles sont créées en `600` dans un dossier en `700`. Ne les publiez jamais : `.gitignore`
> exclut `*.tar.gz` et `.env`.

## Ce qui est sauvegardé

| Dans l'archive | Contenu |
|---|---|
| `var/www/html/plugins/z2m/data/` | `configuration.yaml`, `database.db`, `coordinator_backup.json`, `state.json`, `devices/`… (sans `log/`) |
| `home/<utilisateur>/.matterbridge/` | config, données des plugins, appairage Matter (`matterstorage`) |
| `home/<utilisateur>/Matterbridge/` | répertoire de travail de Matterbridge |
| `etc/systemd/system/*.service` | fichiers listés dans `EXTRA_PATHS` (matterbridge, theengs…) |
| `_meta/MANIFEST.txt` | date, versions, plugins npm, sha256 des fichiers clés |

`node_modules`, les caches et les journaux ne sont pas sauvegardés.

**Cohérence** : le script envoie d'abord `zigbee2mqtt/bridge/request/backup` en MQTT. Z2M
relit alors l'état de l'adaptateur et réécrit `coordinator_backup.json`. Le dossier est ensuite
copié pendant que les services tournent : aucun service n'est arrêté. Z2M et Matterbridge
écrivent leurs fichiers par remplacement atomique. Si Z2M ne répond pas, la copie se fait
quand même (avertissement dans le journal).

> Le zip que Z2M renvoie n'est pas conservé : sous JeeZigbee, `ZIGBEE2MQTT_DATA` vaut
> `…/z2m/core/class/../../data`, et Z2M tronque alors les noms des fichiers du zip
> (`configuration.yaml` devient `l`).

**NAS éteint** : la sauvegarde commence par un ping du NAS, avec 3 essais espacés de 20 s.
S'il ne répond pas, elle est sautée (`[SAUTÉE]` dans le journal, code 0) et reprendra le
lendemain. Réglages : `NAS_PING`, `NAS_PING_TRIES`, `NAS_PING_WAIT`.

Archives : `jeedom-config-AAAA-MM-JJ.tar.gz`, les 30 plus récentes sont gardées. Chaque envoi est
vérifié par sha256 côté NAS. Ce `README.md`, `restore.sh` et `.env.example` sont copiés à
côté des archives sur le NAS.

## Prérequis

- Raspberry Pi OS / Debian Bookworm : `sudo apt install rsync jq mosquitto-clients`.
- Un utilisateur avec `sudo` sans mot de passe, celui qui fait tourner Matterbridge.
- Un accès SSH par clé au NAS sous un alias (ici `dn`) :
  ```bash
  ssh-keygen -t ed25519 -N "" -C "jeedom-backup@$(hostname)" -f ~/.ssh/id_ed25519_nas
  cat >> ~/.ssh/config <<'CFG'
  Host dn
      # IP, port SSH et compte du NAS : à adapter
      HostName 192.168.X.XXX
      Port 22
      User utilisateur_nas
      IdentityFile ~/.ssh/id_ed25519_nas
      IdentitiesOnly yes
  CFG
  chmod 600 ~/.ssh/config
  # puis ajouter ~/.ssh/id_ed25519_nas.pub dans ~/.ssh/authorized_keys du NAS,
  # de préférence préfixée par « restrict » ; tester : ssh dn true
  ```
- Synology : SSH activé (Panneau de configuration › Terminal et SNMP). Pour rsync, activer
  *Services de fichiers › rsync*. Sans cela, le script repasse par un simple envoi SSH.

## Installation

```bash
git clone <ce dépôt> && cd jeedom-config-backup
cp .env.example .env && nano .env      # adapter (NAS_DIR, KEEP, horaire…)
./install.sh                           # installe dans /opt/jeedom-config-backup
jeedom-config-backup                   # premier essai à la main
./install.sh --enable                  # active le timer (chaque soir, 21:00 par défaut)
```

`install.sh` copie les scripts dans `/opt/jeedom-config-backup/`, crée les commandes
`jeedom-config-backup` et `jeedom-config-restore`, et génère
`/etc/systemd/system/jeedom-config-backup.{service,timer}` pour l'utilisateur courant.
L'heure vient de `BACKUP_ONCALENDAR`. Relancez-le après toute modification du `.env` ou des scripts.

## Réglages (`.env`)

Voir [`.env.example`](.env.example). Les principaux : `NAS_HOST`, `NAS_DIR`, `KEEP`,
`Z2M_DATA`, `EXTRA_PATHS`, `BACKUP_ONCALENDAR`. Une variable d'environnement l'emporte sur le
fichier, ex. `KEEP=60 jeedom-config-backup`. Le fichier est lu sans être exécuté.

## Utilisation courante

```bash
jeedom-config-backup                         # sauvegarde maintenant
LOCAL_ONLY=1 jeedom-config-backup            # archive dans ~/backup-test, sans envoi
systemctl list-timers jeedom-config-backup.timer
journalctl -t jeedom-config-backup -n 20     # ou ~/.local/state/jeedom-config-backup.log
jeedom-config-restore --list                 # archives présentes sur le NAS
```

Code de retour non nul en cas d'échec ; `systemctl status jeedom-config-backup` affiche alors `failed`.

## Restauration

### Avec `restore.sh` (recommandé)

Sur le Pi, en utilisateur normal (avec sudo) :

```bash
jeedom-config-restore --dry-run              # simulation avec la dernière archive du NAS
jeedom-config-restore                        # restaure la dernière archive
jeedom-config-restore 2026-12-19             # ... ou celle d'une date
jeedom-config-restore -p z2m                 # seulement Zigbee2MQTT (z2m | matterbridge | extra)
jeedom-config-restore -r /tmp/essai          # extraire dans un dossier de test, sans rien arrêter
jeedom-config-restore -p matterbridge --reinstall-mb   # remettre Matterbridge d'aplomb
```

Sur un **Pi réinstallé**, le script peut se récupérer directement depuis le NAS :
```bash
scp dn:/volume1/raspberrypi/jeedom_bkp/backup_MQTT_MATTERBRIDGE/restore.sh ~ && bash ~/restore.sh
```

Le script :
1. vérifie l'archive et affiche son manifeste ;
2. copie l'état actuel dans `/var/tmp/jeedom-pre-restore-*.tar.gz` (pour revenir en arrière) ;
3. arrête le démon JeeZigbee (en suspendant sa relance automatique par Jeedom) et `matterbridge` ;
4. extrait, puis remet les propriétaires : `www-data` pour `z2m/data`, l'utilisateur pour
   Matterbridge, `root` pour les unités systemd ;
5. **réinstalle Matterbridge** : `matterbridge` et ses plugins absents sont réinstallés avec
   `npm install -g`, dans les versions notées dans l'archive. `matterbridge.service` est
   restaurée et activée si elle manque ;
6. lance `daemon-reload`, relance `theengs`, puis démarre `matterbridge` et le démon JeeZigbee ;
7. vérifie que les paquets sont présents et que `matterbridge` tourne.

Options pour Matterbridge :
- `--reinstall-mb` : réinstalle même ce qui est déjà présent ;
- `--mb-latest` : prend les dernières versions plutôt que celles de l'archive ;
- `--no-install` : n'installe rien.

Node.js (version 18 ou plus) doit déjà être présent. Sur un Jeedom neuf, il arrive avec les
dépendances de JeeZigbee, sinon `sudo apt install nodejs npm`.

Si une étape échoue, les services déjà arrêtés sont relancés.

### À la main

1. Jeedom › Plugins › JeeZigbee › Démon › **Arrêter** ; `sudo systemctl stop matterbridge`.
2. `sudo tar -xzpf jeedom-config-AAAA-MM-JJ.tar.gz -C / --exclude=_meta`
3. Propriétaires :
   ```bash
   sudo chown -R www-data:www-data /var/www/html/plugins/z2m/data
   sudo chown -R utilisateur:utilisateur ~utilisateur/.matterbridge ~utilisateur/Matterbridge
   sudo chown root:root /etc/systemd/system/{matterbridge,theengs}.service
   ```
4. Plugins Matterbridge (`node_modules` non sauvegardés) :
   `sudo npm install -g matterbridge matterbridge-zigbee2mqtt matterbridge-webhooks`
5. `sudo systemctl daemon-reload && sudo systemctl restart theengs matterbridge`, puis
   JeeZigbee › Démon › **Démarrer**.
6. Vérifier l'interface Z2M (port 8080) et les appareils dans Alexa. Le pont Matter est
   retrouvé sans nouvel appairage, car `matterstorage` est restauré.

> Ne faites jamais tourner deux coordinateurs Zigbee avec la même clé réseau en même temps.
