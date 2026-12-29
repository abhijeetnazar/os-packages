#!/usr/bin/env bash
# rebuild-server.sh: reinstall this server's hand-installed tools on a fresh Fedora
# and set up everything that must start at boot.
#
# Run as your normal user (not root); it calls sudo when needed. Safe to re-run:
# each step skips what is already installed or configured.
#
#   ./rebuild-server.sh                 # everything
#   ./rebuild-server.sh --dry-run       # print what would run, change nothing
#   ./rebuild-server.sh --only restore  # one or more sections (comma-separated)
#   ./rebuild-server.sh --force-restore # also overwrite project folders that exist
#
# Sections, in order:
#   repos packages cockpit remote node python cli restore startup cron stacks dbimport
#
# restore: mounts the USB drive labelled "Backup", extracts every <project>.zip
#   made by backup.sh into ~/Downloads (as root, so file owners are kept).
#   A project folder that already exists is skipped unless --force-restore.
# dbimport: after the stacks are up, loads ols-docker-env/db-dump/all-databases.sql
#   into MariaDB, only for a project restored by this script.
#
# Left out on purpose: desktop apps (Flatpak VS Code, WPS Office, Notepad Next,
# Dolphin), AnyDesk, FreeRDP, snapd, Nix, Compose v1, and tools Fedora already
# ships (openssl, git, curl, python3, sqlite...).
#
# NOT installable from the internet (restore these folders from backup first):
#   ~/.hermes (Hermes Agent + its Node), ~/.cua-driver, ~/.local/bin/openbot*,
#   ~/.local/bin/gws, ~/.claude, ~/.gemini, ~/.openclaw, ~/Downloads/* (stacks)

set -euo pipefail

DRY_RUN=0
FORCE_RESTORE=0
ONLY=""

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --force-restore) FORCE_RESTORE=1 ;;
    --only) ONLY="${2//,/ }"; shift ;;
    -h|--help) sed -n '2,33p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

if [ "$(id -u)" -eq 0 ]; then
  echo "Run this as your normal user, not root. It uses sudo itself." >&2
  exit 1
fi
if ! grep -qi fedora /etc/os-release; then
  echo "This script is for Fedora." >&2
  exit 1
fi

USER_NAME="$(id -un)"
DOWNLOADS="$HOME/Downloads"
SCRIPTS="$DOWNLOADS/scripts"
LOG="$HOME/rebuild-server-$(date +%Y%m%d-%H%M%S).log"
WARNINGS=()

log()  { printf '\n\033[1;36m== %s\033[0m\n' "$*" | tee -a "$LOG"; }
info() { printf '   %s\n' "$*" | tee -a "$LOG"; }
warn() { printf '   \033[1;33m! %s\033[0m\n' "$*" | tee -a "$LOG"; WARNINGS+=("$*"); }
run()  {
  printf '   + %s\n' "$*" | tee -a "$LOG"
  [ "$DRY_RUN" -eq 1 ] && return 0
  "$@" 2>&1 | tee -a "$LOG"
  return "${PIPESTATUS[0]}"
}
want() { [ -z "$ONLY" ] || [[ " $ONLY " == *" $1 "* ]]; }
have() { command -v "$1" >/dev/null 2>&1; }

# dnf4 (Fedora <=40) and dnf5 (Fedora 41+) add repos differently
add_repo() {
  local url="$1" file="/etc/yum.repos.d/$2"
  if [ -f "$file" ]; then info "repo $2 already present"; return; fi
  if dnf --version 2>/dev/null | grep -q '^dnf5'; then
    run sudo dnf config-manager addrepo --from-repofile="$url"
  else
    run sudo dnf config-manager --add-repo "$url"
  fi
}
rpm_installed() { rpm -q "$1" >/dev/null 2>&1; }
dnf_install() {
  local missing=()
  for p in "$@"; do rpm_installed "$p" || missing+=("$p"); done
  if [ ${#missing[@]} -eq 0 ]; then info "already installed: $*"; return; fi
  run sudo dnf install -y "${missing[@]}"
}

[ "$DRY_RUN" -eq 1 ] && echo "DRY RUN: nothing will be changed."
echo "Log: $LOG"

# ---------------------------------------------------------------------------
if want repos; then
  log "Package repositories"
  dnf_install dnf-plugins-core
  add_repo https://download.docker.com/linux/fedora/docker-ce.repo docker-ce.repo
  add_repo https://pkgs.tailscale.com/stable/fedora/tailscale.repo tailscale.repo
  if ! rpm -q nodejs 2>/dev/null | grep -q nodesource; then
    info "NodeSource repo (Node.js 24 LTS)"
    if [ "$DRY_RUN" -eq 1 ]; then info "+ curl -fsSL https://rpm.nodesource.com/setup_24.x | sudo bash -"
    else curl -fsSL https://rpm.nodesource.com/setup_24.x | sudo bash - | tee -a "$LOG"; fi
  else
    info "NodeSource Node.js already installed"
  fi
  if rpm_installed webmin || [ -f /etc/yum.repos.d/webmin.repo ]; then
    info "Webmin already installed or repo present"
  else
    info "Webmin repo (official setup script)"
    if [ "$DRY_RUN" -eq 1 ]; then info "+ webmin-setup-repos.sh"
    else
      tmp=$(mktemp)
      curl -fsSL -o "$tmp" https://raw.githubusercontent.com/webmin/webmin/master/webmin-setup-repos.sh
      yes | sudo sh "$tmp" | tee -a "$LOG"
      rm -f "$tmp"
    fi
  fi
fi

# ---------------------------------------------------------------------------
if want packages; then
  log "System packages"
  # Fedora's own docker packages conflict with docker-ce
  for old in docker docker-client docker-common docker-latest docker-engine podman-docker; do
    rpm_installed "$old" && run sudo dnf remove -y "$old"
  done
  dnf_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  dnf_install tailscale nodejs cronie samba webmin
  dnf_install htop nmap speedtest-cli
  if ! dnf group list --installed 2>/dev/null | grep -qi 'development tools'; then
    run sudo dnf group install -y "Development Tools" || run sudo dnf group install -y development-tools
  else
    info "Development Tools group already installed"
  fi
fi

# ---------------------------------------------------------------------------
if want cockpit; then
  log "Cockpit web console + 45Drives add-ons"
  dnf_install cockpit cockpit-machines
  rpm_installed cockpit-file-sharing || run sudo dnf install -y \
    https://github.com/45Drives/cockpit-file-sharing/releases/download/v4.5.1-4/cockpit-file-sharing-4.5.1-4.el8.noarch.rpm
  rpm_installed cockpit-identities || run sudo dnf install -y \
    https://github.com/45Drives/cockpit-identities/releases/download/v0.1.12/cockpit-identities-0.1.12-1.el8.noarch.rpm
fi

# ---------------------------------------------------------------------------
if want remote; then
  log "Remote access (RDP + RustDesk)"
  dnf_install xrdp tigervnc-server-minimal x11vnc
  rpm_installed rustdesk || run sudo dnf install -y \
    https://github.com/rustdesk/rustdesk/releases/download/1.3.8/rustdesk-1.3.8-0.x86_64.rpm
fi

# ---------------------------------------------------------------------------
if want node; then
  log "Node.js global tools"
  if have npm; then
    [ -x /usr/local/bin/crontab-ui ] || run sudo npm install -g crontab-ui
    run mkdir -p "$HOME/.npm-global" "$HOME/crontab-ui"
    [ "$(npm config get prefix)" = "$HOME/.npm-global" ] || run npm config set prefix "$HOME/.npm-global"
    for pkg in @google/gemini-cli clawhub; do
      if [ -e "$HOME/.npm-global/lib/node_modules/$pkg" ]; then info "npm: $pkg already installed"
      else run npm install -g "$pkg"; fi
    done
  else
    warn "npm not found. Run the 'packages' section first."
  fi
fi

# ---------------------------------------------------------------------------
if want python; then
  log "Python tools (user-level)"
  have uv || { info "+ install uv"; [ "$DRY_RUN" -eq 1 ] || curl -LsSf https://astral.sh/uv/install.sh | sh | tee -a "$LOG"; }
  python3 -m pip --version >/dev/null 2>&1 || dnf_install python3-pip
  PY_PKGS=(playwright camoufox faster-whisper huggingface_hub onnxruntime
           pandas yfinance curl_cffi PyMySQL peewee rich-click)
  py_missing=()
  for p in "${PY_PKGS[@]}"; do python3 -m pip show "$p" >/dev/null 2>&1 || py_missing+=("$p"); done
  if [ ${#py_missing[@]} -eq 0 ]; then info "Python packages already installed"
  else run python3 -m pip install --user "${py_missing[@]}"; fi
  [ -d "$HOME/.cache/ms-playwright" ] || run python3 -m playwright install chromium firefox
  [ -d "$HOME/.cache/camoufox" ]      || run python3 -m camoufox fetch
fi

# ---------------------------------------------------------------------------
if want cli; then
  log "Standalone CLIs"
  if have claude; then info "Claude Code already installed"
  else info "+ install Claude Code"; [ "$DRY_RUN" -eq 1 ] || curl -fsSL https://claude.ai/install.sh | bash | tee -a "$LOG"; fi
  if [ -x "$HOME/.opencode/bin/opencode" ]; then info "opencode already installed"
  else info "+ install opencode"; [ "$DRY_RUN" -eq 1 ] || curl -fsSL https://opencode.ai/install | bash | tee -a "$LOG"; fi
  [ -d "$HOME/.hermes" ]      || warn "~/.hermes missing: restore Hermes Agent from backup."
  [ -d "$HOME/.cua-driver" ]  || warn "~/.cua-driver missing: restore from backup."
  [ -x "$HOME/.local/bin/openbot-headless" ] || warn "OpenBot missing: restore ~/.local/bin/openbot* from backup."
  [ -x "$HOME/.local/bin/gws" ] || warn "gws missing: restore ~/.local/bin/gws from backup."
  grep -q 'npm-global/bin' "$HOME/.bashrc" 2>/dev/null || \
    run sh -c "echo 'export PATH=\"\$HOME/.npm-global/bin:\$HOME/.opencode/bin:\$HOME/.local/bin:\$PATH\"' >> '$HOME/.bashrc'"
fi

# ---------------------------------------------------------------------------
if want restore; then
  log "Restore projects from the Backup USB drive"
  BACKUP_MNT="/run/media/$USER_NAME/Backup"
  BACKUP_DEV="/dev/disk/by-label/Backup"
  dnf_install unzip zip
  if ! mountpoint -q "$BACKUP_MNT"; then
    if [ -e "$BACKUP_DEV" ]; then
      run sudo mkdir -p "$BACKUP_MNT"
      run sudo mount "$BACKUP_DEV" "$BACKUP_MNT"
      run sudo chown "$USER_NAME:$USER_NAME" "$BACKUP_MNT"
    else
      warn "No drive labelled 'Backup' found: plug it in, then run: $0 --only restore,stacks,dbimport"
    fi
  fi
  if [ "$DRY_RUN" -eq 1 ] || mountpoint -q "$BACKUP_MNT"; then
    run mkdir -p "$DOWNLOADS"
    shopt -s nullglob
    zips=("$BACKUP_MNT"/*.zip)
    shopt -u nullglob
    [ ${#zips[@]} -gt 0 ] || warn "No .zip files on $BACKUP_MNT"
    for z in "${zips[@]}"; do
      project="$(basename "$z" .zip)"
      # only the date-free <project>.zip files written by backup.sh
      if [[ "$project" =~ -[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
        info "ignore $project.zip (old dated backup format)"
        continue
      fi
      target="$DOWNLOADS/$project"
      if [ -e "$target" ] && [ "$FORCE_RESTORE" -eq 0 ]; then
        info "skip $project: $target already exists (use --force-restore to overwrite)"
        continue
      fi
      if ! unzip -tq "$z" >/dev/null 2>&1; then
        warn "$project.zip is damaged: not restored"
        continue
      fi
      # -X restores the original file owners (containers run as other users)
      run sudo unzip -q -o -X "$z" -d "$DOWNLOADS"
      info "restored $project"
      if [ "$project" = ols-docker-env ] && [ -f "$target/db-dump/all-databases.sql" ]; then
        [ "$DRY_RUN" -eq 1 ] || sudo touch "$target/db-dump/.import-pending"
        info "database dump found: it will be imported by the dbimport section"
      fi
    done
  fi

  # --- WAHA (WhatsApp API + OpenBot relay) ---------------------------------
  WAHA_DIR="$DOWNLOADS/waha"
  if [ ! -d "$WAHA_DIR" ]; then
    # No waha.zip on the drive: fall back to the code on GitHub.
    dnf_install git
    run git clone git@github.com:abhijeetnazar/waha.git "$WAHA_DIR" \
      || warn "waha: clone failed (add this machine's SSH key to GitHub)"
  fi
  if [ -d "$WAHA_DIR" ] || [ "$DRY_RUN" -eq 1 ]; then
    # media/ is not backed up (too big); inbox/outbox may be empty
    run mkdir -p "$WAHA_DIR/media" "$WAHA_DIR/inbox" "$WAHA_DIR/outbox"
    if [ ! -f "$WAHA_DIR/.env" ]; then
      run cp "$WAHA_DIR/.env.example" "$WAHA_DIR/.env"
      run chmod 600 "$WAHA_DIR/.env"
      warn "waha: .env created from .env.example: fill in WAHA_API_KEY, dashboard password and OPENBOT_WEBHOOK_* before starting it"
    fi
    # WhatsApp logins, exported by backup.sh from inside the container
    SESS_TAR="$BACKUP_MNT/waha-sessions.tar.gz"
    if [ -n "$(sudo ls -A "$WAHA_DIR/sessions" 2>/dev/null)" ] && [ "$FORCE_RESTORE" -eq 0 ]; then
      info "skip WhatsApp sessions: $WAHA_DIR/sessions already has data"
    elif [ -f "$SESS_TAR" ] || [ "$DRY_RUN" -eq 1 ]; then
      run sudo mkdir -p "$WAHA_DIR/sessions"
      # the archive holds .sessions/...; unpack it as sessions/...
      run sudo tar -xzf "$SESS_TAR" -C "$WAHA_DIR/sessions" --strip-components=1
      info "restored WhatsApp sessions (numbers stay logged in)"
    else
      warn "waha: no waha-sessions.tar.gz on the drive: scan the QR code for each number in the WAHA dashboard (http://<host>:3011/dashboard)"
    fi
  fi
fi

# ---------------------------------------------------------------------------
if want startup; then
  log "Services that start at boot"
  getent group docker >/dev/null || run sudo groupadd docker
  id -nG "$USER_NAME" | grep -qw docker || {
    run sudo usermod -aG docker "$USER_NAME"
    warn "Added $USER_NAME to the docker group: log out and back in for it to apply."
  }
  for svc in docker containerd crond smb tailscaled webmin xrdp; do
    systemctl list-unit-files "$svc.service" >/dev/null 2>&1 && run sudo systemctl enable --now "$svc.service" || true
  done
  rpm_installed rustdesk && run sudo systemctl enable --now rustdesk.service || true
  run sudo systemctl enable --now cockpit.socket

  # Firewall: Fedora Workstation already opens 1025-65535; make the services explicit.
  if [ "$DRY_RUN" -eq 1 ]; then
    info "+ firewall-cmd: allow ssh samba samba-client cockpit rdp + 10000/tcp (webmin), reload"
  elif have firewall-cmd && sudo firewall-cmd --state >/dev/null 2>&1; then
    for s in ssh samba samba-client cockpit rdp; do
      sudo firewall-cmd --permanent --query-service="$s" >/dev/null 2>&1 || run sudo firewall-cmd --permanent --add-service="$s"
    done
    sudo firewall-cmd --permanent --query-port=10000/tcp >/dev/null 2>&1 || run sudo firewall-cmd --permanent --add-port=10000/tcp
    run sudo firewall-cmd --reload
  fi

  # Let user services run at boot without anyone logged in.
  [ "$(loginctl show-user "$USER_NAME" -p Linger --value 2>/dev/null)" = yes ] || run sudo loginctl enable-linger "$USER_NAME"

  UNITS="$HOME/.config/systemd/user"
  run mkdir -p "$UNITS"
  write_unit() {  # name, content. Never overwrites an existing unit.
    if [ -e "$UNITS/$1" ]; then info "unit $1 already exists (kept)"; return; fi
    info "+ write $UNITS/$1"
    [ "$DRY_RUN" -eq 1 ] || printf '%s\n' "$2" > "$UNITS/$1"
  }

  write_unit docker-boot-stacks.service "[Unit]
Description=Start local Docker compose stacks and cloudflared
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$SCRIPTS/docker-boot-stacks.sh

[Install]
WantedBy=default.target"

  ENABLE=(docker-boot-stacks.service)

  HERMES_BIN="$HOME/.hermes/hermes-agent/.hermes/bin/hermes"
  if [ -x "$HERMES_BIN" ]; then
    write_unit hermes-gateway.service "[Unit]
Description=Hermes Agent Gateway - Messaging Platform Integration
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStart=\"$HERMES_BIN\" \"gateway\" \"run\"
WorkingDirectory=$HOME/.hermes
Environment=\"PATH=$HOME/.hermes/hermes-agent/node_modules/.bin:$HOME/.hermes/node/bin:$HOME/.local/bin:$HOME/.npm-global/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\"
Environment=\"HERMES_HOME=$HOME/.hermes\"
Environment=\"HERMES_SUPERVISED_CHILD=1\"
Restart=always
RestartSec=5
RestartForceExitStatus=75
SuccessExitStatus=75
RestartPreventExitStatus=78
KillMode=mixed
KillSignal=SIGTERM
ExecReload=/bin/kill -USR1 \$MAINPID
ExecStop=-\"$HERMES_BIN\" \"--run-module\" \"gateway.systemd_stop_mark\"
ExecStopPost=-\"$HERMES_BIN\" \"--run-module\" \"gateway.cgroup_cleanup\"
TimeoutStopSec=70

[Install]
WantedBy=default.target"

    write_unit hermes-dashboard.service "[Unit]
Description=Hermes Agent Dashboard - Web UI (LAN)
After=network-online.target hermes-gateway.service
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStart=\"$HERMES_BIN\" dashboard --host 0.0.0.0 --port 9119 --skip-build --no-open
WorkingDirectory=$HOME/.hermes
Environment=\"HERMES_HOME=$HOME/.hermes\"
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target"
    ENABLE+=(hermes-gateway.service hermes-dashboard.service)
  else
    warn "Hermes not found: skipped hermes-gateway and hermes-dashboard services."
  fi

  if [ -x "$HOME/.local/bin/openbot-headless" ]; then
    write_unit openbot.service "[Unit]
Description=OpenBot headless server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$HOME/.local/bin/openbot-headless
Restart=always
RestartSec=10
StartLimitIntervalSec=0
MemoryMax=90%

[Install]
WantedBy=default.target"
    write_unit openbot-ensure.service "[Unit]
Description=Start OpenBot if it is not running

[Service]
Type=oneshot
ExecStart=/usr/bin/systemctl --user start --no-block openbot.service"
    write_unit openbot-ensure.timer "[Unit]
Description=Keep OpenBot running

[Timer]
OnBootSec=30
OnUnitActiveSec=2min
AccuracySec=15s
Persistent=true

[Install]
WantedBy=timers.target"
    ENABLE+=(openbot.service openbot-ensure.timer)
  else
    warn "OpenBot not found: skipped openbot services."
  fi

  run systemctl --user daemon-reload
  for u in "${ENABLE[@]}"; do run systemctl --user enable "$u"; done
  info "User services enabled; they start at next boot (or: systemctl --user start <name>)."
fi

# ---------------------------------------------------------------------------
if want cron; then
  log "Scheduled jobs"
  CRON_LINE="0 0 * * * $SCRIPTS/backup.sh >> $HOME/backup-cron.log 2>&1"
  current="$(crontab -l 2>/dev/null || true)"
  if grep -qF "$SCRIPTS/backup.sh" <<<"$current"; then
    info "backup cron job already present"
  elif [ -x "$SCRIPTS/backup.sh" ]; then
    info "+ add nightly backup cron job"
    [ "$DRY_RUN" -eq 1 ] || printf '%s\nCRON_TZ=Europe/Amsterdam\n%s\n' "$current" "$CRON_LINE" | sed '/^$/d' | crontab -
  else
    warn "$SCRIPTS/backup.sh not found: cron job not added."
  fi
fi

# ---------------------------------------------------------------------------
if want stacks; then
  log "Docker stacks (first start)"
  if [ "$DRY_RUN" -eq 1 ] || sudo docker info >/dev/null 2>&1; then
    if [ -x "$SCRIPTS/docker-boot-stacks.sh" ]; then
      # sg applies a freshly added docker group without logging out
      run sg docker -c "$SCRIPTS/docker-boot-stacks.sh"
    else
      warn "$SCRIPTS/docker-boot-stacks.sh not found."
    fi
  else
    warn "Docker isn't running yet: start it, then run: $0 --only stacks"
  fi
fi

# ---------------------------------------------------------------------------
if want dbimport; then
  log "Import WordPress / MariaDB databases"
  DUMP="$DOWNLOADS/ols-docker-env/db-dump/all-databases.sql"
  MARKER="$DOWNLOADS/ols-docker-env/db-dump/.import-pending"
  DB_CTR="ols-docker-env-mysql-1"
  if [ ! -f "$MARKER" ]; then
    info "nothing to import (no freshly restored dump)"
  elif [ "$DRY_RUN" -eq 1 ]; then
    info "+ wait for $DB_CTR, then load $DUMP"
  else
    ok=0
    for _ in $(seq 1 60); do
      sg docker -c "docker exec $DB_CTR sh -c 'mariadb-admin -uroot -p\"\$MYSQL_ROOT_PASSWORD\" ping'" >/dev/null 2>&1 && { ok=1; break; }
      sleep 3
    done
    if [ "$ok" -eq 1 ]; then
      info "+ loading $(du -h "$DUMP" | cut -f1) dump into $DB_CTR"
      if sudo cat "$DUMP" | sg docker -c "docker exec -i $DB_CTR sh -c 'exec mariadb -uroot -p\"\$MYSQL_ROOT_PASSWORD\"'"; then
        sudo rm -f "$MARKER"
        info "databases imported"
      else
        warn "database import failed: rerun with: $0 --only dbimport"
      fi
    else
      warn "$DB_CTR not ready after 3 minutes: rerun with: $0 --only dbimport"
    fi
  fi
fi

# ---------------------------------------------------------------------------
log "Done"
cat <<EOF | tee -a "$LOG"
   Manual steps still needed:
   - sudo tailscale up                      (log this machine into Tailscale)
   - Restore /etc/samba/smb.conf, then:      sudo smbpasswd -a $USER_NAME
   - Webmin login: https://<host>:10000  (uses your Linux account)
   - Put the Cloudflare tunnel token in ~/.config/cloudflared/tunnel.env
     as TUNNEL_TOKEN=..., then: $0 --only stacks
   - Each stack's .env and data come from your backup (see machine-inventory.md)
   - WAHA: check http://<host>:3011/dashboard shows each number as WORKING;
     the relay posts to OpenBot, so restore ~/.local/bin/openbot* and
     ~/.config/OpenBot (git@github.com:abhijeetnazar/openbot_config.git)
EOF
if [ ${#WARNINGS[@]} -gt 0 ]; then
  printf '\n   Warnings:\n' | tee -a "$LOG"
  for w in "${WARNINGS[@]}"; do printf '   - %s\n' "$w" | tee -a "$LOG"; done
fi
