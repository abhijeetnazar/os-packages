#!/usr/bin/env bash
# Nightly backup: zip each project and keep ONLY the latest copy on the USB drive.
#
# - File names have no date: <project>.zip (e.g. ols-docker-env.zip).
# - Zips are built locally, copied to the drive under a temporary name, then
#   renamed, so a failed run never destroys the previous good copy.
# - When every project copied successfully, every other file on the drive is
#   deleted (old dated zips, leftovers), leaving just the latest set + backup.log.
# - The MariaDB data folder can't be read by this user and copying a running
#   database is unsafe anyway, so the databases are exported with mariadb-dump
#   into ols-docker-env/db-dump/ first, and that dump goes into the zip.
#
# Restore with: rebuild-server.sh --only restore

set -u

BASE_DIR="/home/admin/Downloads"
BACKUP_DIR="/run/media/admin/Backup"
STAGING="$BASE_DIR/.backup-staging"
LOG_FILE="$STAGING/backup.log"

PROJECTS=(
  "ols-docker-env"
  "homeassistant"
  "Hi.Events"
  "interview"
  "waha"
  "scripts"
)

# Paths (relative to BASE_DIR) left out of the zips: unreadable live database
# files (exported via the dump instead), caches and web-server logs.
EXCLUDES=(
  "ols-docker-env/data/db/*"
  "ols-docker-env/logs/*"
  "homeassistant/music-assistant/data/.cache/*"
  "waha/media/*"          # 4.2 GB of WhatsApp media: too big for the 8 GB drive
  "waha/__pycache__/*"
  "waha/sessions/*"       # exported separately as waha-sessions.tar.gz
)

MYSQL_CONTAINER="ols-docker-env-mysql-1"
DUMP_DIR="$BASE_DIR/ols-docker-env/db-dump"

mkdir -p "$STAGING"
: > "$LOG_FILE"   # one log per run, overwritten each time

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"; }

log "🚀 Backup job started"

if ! mountpoint -q "$BACKUP_DIR"; then
  log "❌ $BACKUP_DIR is not mounted. Plug in / mount the Backup drive. Nothing was copied."
  exit 1
fi

# --- 1. Export the databases (readable, consistent) -------------------------
dump_db() {
  if ! docker ps --format '{{.Names}}' | grep -qx "$MYSQL_CONTAINER"; then
    log "⚠ $MYSQL_CONTAINER not running: database dump skipped"
    return 1
  fi
  mkdir -p "$DUMP_DIR"
  chmod 700 "$DUMP_DIR"
  local tmp="$DUMP_DIR/all-databases.sql.tmp"
  log "🗄 Dumping MariaDB databases..."
  # The root password is read inside the container from its own environment.
  if docker exec "$MYSQL_CONTAINER" sh -c \
      'exec mariadb-dump -uroot -p"$MYSQL_ROOT_PASSWORD" --all-databases --single-transaction --routines --events' \
      > "$tmp" 2>>"$LOG_FILE" && [ -s "$tmp" ]; then
    mv -f "$tmp" "$DUMP_DIR/all-databases.sql"
    chmod 600 "$DUMP_DIR/all-databases.sql"
    log "✔ Database dump: $(du -h "$DUMP_DIR/all-databases.sql" | cut -f1)"
  else
    rm -f "$tmp"
    log "❌ Database dump failed"
    return 1
  fi
}
dump_db || true

# --- 1b. WAHA WhatsApp logins ------------------------------------------------
# waha/sessions is owned by root (the container), so it can't go in waha.zip.
# Export it from inside the container instead, without browser caches, so a
# restore keeps every number logged in (no QR re-scan).
WAHA_CONTAINER="waha-waha-1"
WAHA_SESSIONS_TAR="waha-sessions.tar.gz"
backup_waha_sessions() {
  if ! docker ps --format '{{.Names}}' | grep -qx "$WAHA_CONTAINER"; then
    log "⚠ $WAHA_CONTAINER not running: WhatsApp sessions skipped"
    return 1
  fi
  local tmp="$STAGING/$WAHA_SESSIONS_TAR.tmp"
  log "📱 Exporting WAHA WhatsApp sessions..."
  docker exec "$WAHA_CONTAINER" tar -C /app -czf - \
      --exclude="Cache" --exclude="Code Cache" --exclude="GPUCache" \
      --exclude="DawnWebGPUCache" --exclude="DawnGraphiteCache" \
      --exclude="GrShaderCache" --exclude="ShaderCache" \
      --exclude="Service Worker/CacheStorage" --exclude="component_crx_cache" \
      --exclude="extensions_crx_cache" --exclude="OptimizationGuideModelsManifest" \
      --exclude="Safe Browsing" --exclude="segmentation_platform" \
      --exclude="BrowserMetrics*" --exclude="Singleton*" \
      .sessions > "$tmp" 2>>"$LOG_FILE"
  # tar exit 1 = "file changed as we read it" (session is live): still usable
  if [ -s "$tmp" ] && gzip -t "$tmp" 2>/dev/null; then
    chmod 600 "$tmp"
    mv -f "$tmp" "$STAGING/$WAHA_SESSIONS_TAR"
    log "✔ WhatsApp sessions: $(du -h "$STAGING/$WAHA_SESSIONS_TAR" | cut -f1)"
    if cp -f "$STAGING/$WAHA_SESSIONS_TAR" "$BACKUP_DIR/.$WAHA_SESSIONS_TAR.part" && \
       mv -f "$BACKUP_DIR/.$WAHA_SESSIONS_TAR.part" "$BACKUP_DIR/$WAHA_SESSIONS_TAR"; then
      log "✔ Copied to $BACKUP_DIR/$WAHA_SESSIONS_TAR"
    else
      rm -f "$BACKUP_DIR/.$WAHA_SESSIONS_TAR.part"
      log "❌ Copy failed for $WAHA_SESSIONS_TAR"
      failed=1
    fi
  else
    rm -f "$tmp"
    log "❌ WhatsApp session export failed"
    failed=1
  fi
}

# --- 2. Zip + copy each project ---------------------------------------------
failed=0
zip_project() {
  local project="$1"
  local zip_name="${project}.zip"
  local zip_path="$STAGING/$zip_name"

  if [[ ! -d "$BASE_DIR/$project" ]]; then
    log "⚠ SKIP: $BASE_DIR/$project not found"
    return
  fi

  log "📦 Zipping $project..."
  rm -f "$zip_path"
  local ex=()
  for e in "${EXCLUDES[@]}"; do ex+=(-x "$e"); done
  # Relative paths (cd BASE_DIR) so the zip extracts straight into ~/Downloads.
  # -y keeps symlinks as links.
  ( cd "$BASE_DIR" && zip -r -q -y "$zip_path" "$project" "${ex[@]}" ) >>"$LOG_FILE" 2>&1
  local rc=$?
  # zip exit 18 = "some files could not be read": the zip is still usable.
  if [[ ! -s "$zip_path" ]] || { [[ $rc -ne 0 ]] && [[ $rc -ne 18 ]]; }; then
    log "❌ Zip failed for $project (exit $rc)"
    failed=1
    return
  fi
  [[ $rc -eq 18 ]] && log "⚠ $project: some files were unreadable (see log)"
  log "✔ Created $zip_name ($(du -h "$zip_path" | cut -f1))"

  log "➡ Copying $zip_name to backup drive..."
  if cp -f "$zip_path" "$BACKUP_DIR/.$zip_name.part" && \
     mv -f "$BACKUP_DIR/.$zip_name.part" "$BACKUP_DIR/$zip_name"; then
    log "✔ Copied to $BACKUP_DIR/$zip_name"
  else
    rm -f "$BACKUP_DIR/.$zip_name.part"
    log "❌ Copy failed for $zip_name"
    failed=1
  fi
}

for project in "${PROJECTS[@]}"; do
  zip_project "$project"
done
backup_waha_sessions || true

# --- 3. Keep only the latest set on the drive --------------------------------
if [[ $failed -eq 0 ]]; then
  log "🧹 Removing everything else from the backup drive"
  keep=("backup.log" "lost+found" "$WAHA_SESSIONS_TAR")
  for p in "${PROJECTS[@]}"; do keep+=("$p.zip"); done
  shopt -s dotglob nullglob
  for f in "$BACKUP_DIR"/*; do
    name="$(basename "$f")"
    skip=0
    for k in "${keep[@]}"; do [[ "$name" == "$k" ]] && skip=1; done
    [[ $skip -eq 1 ]] && continue
    rm -rf -- "$f" && log "  removed $name"
  done
  shopt -u dotglob nullglob
else
  log "⚠ Some steps failed: old files on the drive were kept"
fi

sync
log "🏁 Backup job completed (failed=$failed)"
cp -f "$LOG_FILE" "$BACKUP_DIR/backup.log" 2>/dev/null
exit "$failed"
