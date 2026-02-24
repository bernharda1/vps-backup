#!/usr/bin/env bash
set -Eeuo pipefail

# =========================
# VPS Backup Script (System + Docker + LUKS config)
# - Preflight checks before backup
# - Creates a self-contained backup bundle + report
# =========================

# --------- CONFIG (edit as needed) ----------
BACKUP_ROOT="${BACKUP_ROOT:-/var/backups/vps}"     # local backup root
HOST_TAG="${HOST_TAG:-$(hostname -s)}"

# What to back up (add/remove as needed)
INCLUDE_PATHS=(
  "/etc"
  "/root"
  "/home/dev"
  "/srv/prod"
  "/srv/ci"
  "/srv/stag"
  #"/var/lib/docker/volumes"          # optional; see DOCKER_VOLUME_MODE below
  "/var/spool/cron"                  # cron jobs
  "/var/log"                         # logs (can be huge)
)

# NOTE:
# We explicitly snapshot important runtime configuration from /etc even though
# /etc is included above. This ensures directories like /etc/traefik and
# /etc/systemd are copied to the work bundle in a predictable location and
# we also capture Docker networking metadata from /etc and /var/lib/docker/network.

# Exclusions (glob-like patterns, applied via tar --exclude)
EXCLUDE_PATTERNS=(
  "/home/dev/**/.cache"
  "/home/dev/**/.cache/**"
  "/**/.cache"
  "/**/.cache/**"
  "/home/dev/**/cache"
  "/home/dev/**/cache/**"
  "/**/cache"
  "/**/cache/**"
  "/var/cache"
  "/var/cache/**"
  "/home/dev/**/node_modules"
  "/home/dev/**/vendor"
  "/home/dev/**/.git"
  "/**/.git"
  "/**/.git/**"
  "/**/.github"
  "/**/.github/**"
  "/home/dev/**/.vscode-server"
  "/home/dev/**/.vscode-server/**"
  "/home/dev/**/CachedProfilesData"
  "/home/dev/**/CachedProfilesData/**"
  "/srv/**/web/sites/**/files"
  "/srv/**/web/sites/**/private"
  "/**/*.log"
  "/**/*.log.*"
  "/**/*.cache"
  "/**/*.cache.*"
  "/**/ld.so.cache"
  "/etc/ld.so.cache"
  "/etc/ld.so.cache*"
  "/var/log/journal"
  "/var/log"
  "/var/log/**"
  "/var/lib/docker/overlay2"
  "/var/lib/docker/image"
  "/var/lib/docker/containers/*/*-json.log"
  "/srv/ci/**/.env*"
  "/srv/ci/**/*token*"
  "/srv/ci/**/.secrets*"
  "/srv/ci/**/*credentials*"
  "/srv/ci/**/*secret*"
  "/srv/ci/**/*key*"
  "/srv/ci/**/*.pem"
  "/**/.idea"
  "/**/.idea/**"
  "/**/.gradle"
  "/**/.gradle/**"
  "/**/.cache/JetBrains/**"
  "/**/.cache/jetbrains/**"
  "/**/.eclipse/**"
  "/**/.npm/**"
  "/**/.cache/yarn/**"
  "/**/.cache/pip/**"
  "/**/.cache/vscode/**"
  "/**/.vscode/**"
  "/**/Trash/**"
)

# Explicit exact-path excludes (these are always passed to tar first)
EXPLICIT_EXCLUDES=(
  "/etc/ld.so.cache"
  "/etc/ld.so.cache*"
  "ld.so.cache"
  "*ld.so.cache"
  "./ld.so.cache"
  "/var/lib/docker/image"
  "/var/lib/docker/images"
  "/var/lib/docker/overlay2"
  "/var/lib/docker/aufs"
  "/var/lib/docker/containers"
  "/var/lib/docker/containers/**"
  "/var/lib/docker/volumes"
  "/var/lib/docker/volumes/**"
)

# More aggressive default excludes for transient, pseudo and large runtime state
EXTRA_EXCLUDES=(
  "/proc"
  "/proc/**"
  "/sys"
  "/sys/**"
  "/run"
  "/run/**"
  "/tmp"
  "/tmp/**"
  "/var/tmp"
  "/var/tmp/**"
  "/dev"
  "/dev/**"
  "/var/lib/containerd"
  "/var/lib/containerd/**"
  "/var/lib/kubelet"
  "/var/lib/kubelet/**"
)

# Merge extra excludes into general patterns so they are applied by tar_with_excludes
for e in "${EXTRA_EXCLUDES[@]:-}"; do
  EXCLUDE_PATTERNS+=("$e")
done

# Docker volume backup mode:
#  - "none"     : only export docker config/metadata, NO volume contents
#  - "names"    : back up selected volumes listed in DOCKER_VOLUMES_INCLUDE
#  - "all"      : back up all docker volumes (can be large)
DOCKER_VOLUME_MODE="${DOCKER_VOLUME_MODE:-names}"
DOCKER_VOLUMES_INCLUDE=(
  # examples:
  # "prod_db_data"
  # "stag_db_data"
)

# LUKS/Encryption config:
# Save crypto *configuration* and status. Keyfiles are OFF by default.
INCLUDE_LUKS_CONFIG="${INCLUDE_LUKS_CONFIG:-1}"     # 1=yes 0=no
INCLUDE_LUKS_KEYFILES="${INCLUDE_LUKS_KEYFILES:-0}" # 1=yes 0=no (security risk)

# If you use a known mapper name, put it here (optional):
LUKS_MAPPER_NAME="${LUKS_MAPPER_NAME:-cryptdata}"
# Keyfile locations that MAY exist (copied only if INCLUDE_LUKS_KEYFILES=1)
POTENTIAL_KEYFILES=(
  "/root/.keys/${LUKS_MAPPER_NAME}.key"
  "/etc/cryptsetup-keys.d/${LUKS_MAPPER_NAME}.key"
)

# Backup format
COMPRESSOR="${COMPRESSOR:-zstd}"  # zstd|gzip|none
ZSTD_LEVEL="${ZSTD_LEVEL:-6}"

# Additional final bundle archive for the whole backup set
#  - none   : disable additional bundle
#  - tar.gz : create compressed tar archive
#  - zip    : create zip archive
FINAL_BUNDLE_FORMAT="${FINAL_BUNDLE_FORMAT:-tar.gz}"

# Backup mode: full | config | luks
# - full: complete filesystem + metadata (default)
# - config: only /etc and configuration snapshots (no volumes, no large FS)
# - luks: only LUKS configuration and keyfiles (no filesystem archive)
BACKUP_MODE="${BACKUP_MODE:-full}"

# Optional remote push (rsync over ssh)
REMOTE_ENABLED="${REMOTE_ENABLED:-0}"     # 1=yes 0=no
REMOTE_TARGET="${REMOTE_TARGET:-}"        # e.g. "backupuser@backuphost:/data/vps-backups"
RSYNC_BW_LIMIT="${RSYNC_BW_LIMIT:-0}"     # 0 = unlimited, else KB/s

# Minimum free space requirement (MB) on BACKUP_ROOT filesystem
MIN_FREE_MB="${MIN_FREE_MB:-4096}"

# Retention for old backups (days)
RETENTION_DAYS="${RETENTION_DAYS:-30}"

# --------- END CONFIG ----------

# Load overrides from local .env (next to this script) if present. Values in
# .env override the defaults above. The .env file should be simple KEY=VAL lines.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/.env"
if [[ -f "${ENV_FILE}" ]]; then
  echo "[$(date -Is)] Loading environment overrides from ${ENV_FILE}"
  set -o allexport
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  set +o allexport
fi

# Allow extending excludes from environment or a file (useful for overriding via backup/.env)
# - ADD_EXCLUDE_PATTERNS: comma or newline separated list to append to EXCLUDE_PATTERNS
# - ADD_EXPLICIT_EXCLUDES: comma or newline separated list to append to EXPLICIT_EXCLUDES
# - EXCLUDE_FILE: path to a file with one pattern per line
append_list_from_env() {
  local varname="$1" arrname="$2"
  local val
  val="${!varname:-}"
  if [[ -n "$val" ]]; then
    # split on commas and newlines
    while IFS= read -r item; do
      item="${item%%#*}" # strip trailing comments
      item="${item//[$'\r\n']/}" # remove newlines
      item="${item//[[:space:]]/}"
      [[ -n "$item" ]] || continue
      eval "$arrname+=(\"$item\")"
    done < <(printf '%s' "$val" | tr ',' '\n')
  fi
}

if [[ -n "${EXCLUDE_FILE:-}" && -f "${EXCLUDE_FILE}" ]]; then
  while IFS= read -r line; do
    line="${line%%#*}"
    line="${line//[$'\r\n']/}"
    line="${line%% }"
    [[ -n "$line" ]] || continue
    EXCLUDE_PATTERNS+=("$line")
  done < "$EXCLUDE_FILE"
fi

append_list_from_env ADD_EXCLUDE_PATTERNS EXCLUDE_PATTERNS
append_list_from_env ADD_EXPLICIT_EXCLUDES EXPLICIT_EXCLUDES
append_list_from_env ADD_EXTRA_EXCLUDES EXTRA_EXCLUDES

NOW="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="${BACKUP_ROOT}/${HOST_TAG}/${NOW}"
WORK_DIR="${BACKUP_DIR}/work"
OUT_DIR="${BACKUP_DIR}/out"
REPORT_DIR="${BACKUP_DIR}/report"
LOCK_FILE="/run/vps_backup.lock"

mkdir -p "$WORK_DIR" "$OUT_DIR" "$REPORT_DIR"

# CLI / env options
# Set DRY_RUN=1 via env or pass --dry-run to only perform a non-destructive run.
DRY_RUN=${DRY_RUN:-0}
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --mode=*) BACKUP_MODE="${arg#--mode=}" ;;
  esac
done

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[$(date -Is)] DRY-RUN mode enabled: will not create archives or modify system state"
fi

log() { echo "[$(date -Is)] $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

cleanup() {
  rm -f "$LOCK_FILE" || true
}
trap cleanup EXIT

# --------- helpers ----------
need_cmd() { command -v "$1" >/dev/null 2>&1 || die "Missing command: $1"; }

write_kv() {
  # write_kv key value -> report/env.txt
  printf "%s=%q\n" "$1" "$2" >> "${REPORT_DIR}/env.txt"
}

compress_ext() {
  case "$COMPRESSOR" in
    zstd) echo "tar.zst" ;;
    gzip) echo "tar.gz" ;;
    none) echo "tar" ;;
    *) die "Unknown COMPRESSOR=$COMPRESSOR (use zstd|gzip|none)" ;;
  esac
}

tar_with_excludes() {
  local out="$1"; shift
  local -a args=()
  # add explicit exact-path excludes first
  for ex in "${EXPLICIT_EXCLUDES[@]:-}"; do
    args+=(--exclude="$ex")
    no_lead="${ex#/}"
    args+=(--exclude="$no_lead")
    args+=(--exclude="*${no_lead}")
    args+=(--exclude="./${no_lead}")
    args+=(--exclude="./*${no_lead}")
  done

  for ex in "${EXCLUDE_PATTERNS[@]}"; do
    args+=(--exclude="$ex")
    # add alternate forms to improve matching (strip leading / and prefix with wildcard)
    no_lead="${ex#/}"
    args+=(--exclude="$no_lead")
    args+=(--exclude="*${no_lead}")
    args+=(--exclude="./${no_lead}")
    args+=(--exclude="./*${no_lead}")
  done
  tar --xattrs --acls --numeric-owner -cpf - "${args[@]}" "$@" > "$out"
}

compress_stream() {
  # stdin -> file
  local out="$1"
  case "$COMPRESSOR" in
    zstd) zstd -T0 "-$ZSTD_LEVEL" -q -o "$out" ;;
    gzip) gzip -1 -c > "$out" ;;
    none) cat > "$out" ;;
  esac
}

sha256_file() {
  sha256sum "$1" | awk '{print $1}'
}

list_archive_contents() {
  local archive="$1"
  case "$COMPRESSOR" in
    zstd) zstd -dc "$archive" | tar -tf - ;;
    gzip) gzip -dc "$archive" | tar -tf - ;;
    none) tar -tf "$archive" ;;
    *) return 1 ;;
  esac
}

# --------- preflight ----------
preflight_lock() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY-RUN: skipping lock creation"
    return
  fi
  if [[ -e "$LOCK_FILE" ]]; then
    die "Lock file exists: $LOCK_FILE (backup already running?)"
  fi
  echo "$$" > "$LOCK_FILE"
}

preflight_root() {
  [[ "$(id -u)" -eq 0 ]] || die "Run as root (sudo)."
}

preflight_space() {
  local avail_mb
  avail_mb="$(df -Pm "$BACKUP_ROOT" | awk 'NR==2 {print $4}')"
  [[ "$avail_mb" -ge "$MIN_FREE_MB" ]] || die "Not enough free space on $BACKUP_ROOT: ${avail_mb}MB < ${MIN_FREE_MB}MB"
  write_kv "free_mb_on_backup_root" "$avail_mb"
}

preflight_paths() {
  local missing=0
  for p in "${INCLUDE_PATHS[@]}"; do
    if [[ ! -e "$p" ]]; then
      log "WARN: path missing: $p"
      missing=1
    fi
  done
  write_kv "missing_paths_warn" "$missing"
}

preflight_services() {
  # Basic health snapshot (non-fatal)
  systemctl is-system-running --wait 2>/dev/null | tee "${REPORT_DIR}/system_running.txt" || true
  systemctl --failed | tee "${REPORT_DIR}/systemd_failed.txt" || true
}

preflight_docker() {
  if command -v docker >/dev/null 2>&1; then
    docker info >/dev/null 2>&1 || log "WARN: Docker not responding (daemon down?)"
  else
    log "INFO: docker not installed"
  fi
}

preflight_encryption() {
  if [[ "$INCLUDE_LUKS_CONFIG" != "1" ]]; then
    write_kv "luks_config_enabled" "0"
    return
  fi

  write_kv "luks_config_enabled" "1"

  # If mapper exists, check status
  if [[ -e "/dev/mapper/${LUKS_MAPPER_NAME}" ]]; then
    log "Detected mapper /dev/mapper/${LUKS_MAPPER_NAME}"
    cryptsetup status "${LUKS_MAPPER_NAME}" > "${REPORT_DIR}/cryptsetup_status_${LUKS_MAPPER_NAME}.txt" 2>&1 || true
    write_kv "luks_mapper_present" "1"
  else
    log "WARN: mapper /dev/mapper/${LUKS_MAPPER_NAME} not found (maybe different name?)"
    write_kv "luks_mapper_present" "0"
  fi

  # Crypttab/fstab/initramfs presence
  [[ -f /etc/crypttab ]] && write_kv "crypttab_present" "1" || write_kv "crypttab_present" "0"
  [[ -f /etc/fstab ]] && write_kv "fstab_present" "1" || write_kv "fstab_present" "0"
}

collect_inventory() {
  log "Collecting system inventory…"
  {
    echo "=== uname ==="; uname -a
    echo; echo "=== os-release ==="; cat /etc/os-release || true
    echo; echo "=== lsblk ==="; lsblk -f || true
    echo; echo "=== blkid ==="; blkid || true
    echo; echo "=== df -h ==="; df -h || true
    echo; echo "=== mount ==="; mount || true
    echo; echo "=== ip addr ==="; ip addr || true
    echo; echo "=== ip route ==="; ip route || true
  } > "${REPORT_DIR}/inventory.txt"

  # Package list (best-effort)
  if command -v dpkg >/dev/null 2>&1; then
    dpkg -l > "${REPORT_DIR}/packages_dpkg.txt" || true
  fi
}

# --------- docker backup ----------
backup_docker_metadata() {
  if ! command -v docker >/dev/null 2>&1; then
    return
  fi

  log "Backing up Docker metadata…"
  mkdir -p "${WORK_DIR}/docker"

  docker version > "${WORK_DIR}/docker/version.txt" 2>&1 || true
  docker info > "${WORK_DIR}/docker/info.txt" 2>&1 || true
  docker ps -a --no-trunc > "${WORK_DIR}/docker/ps-a.txt" 2>&1 || true
  docker images --digests > "${WORK_DIR}/docker/images.txt" 2>&1 || true
  docker network ls > "${WORK_DIR}/docker/networks.txt" 2>&1 || true
  docker volume ls > "${WORK_DIR}/docker/volumes.txt" 2>&1 || true

  # Inspect networks
  while read -r net; do
    [[ -n "$net" ]] || continue
    docker network inspect "$net" > "${WORK_DIR}/docker/network_${net}.json" 2>/dev/null || true
  done < <(docker network ls --format '{{.Name}}' 2>/dev/null || true)

  # Inspect volumes
  while read -r vol; do
    [[ -n "$vol" ]] || continue
    docker volume inspect "$vol" > "${WORK_DIR}/docker/volume_${vol}.json" 2>/dev/null || true
  done < <(docker volume ls --format '{{.Name}}' 2>/dev/null || true)

  # Inspect containers
  while read -r c; do
    [[ -n "$c" ]] || continue
    docker inspect "$c" > "${WORK_DIR}/docker/container_${c}.json" 2>/dev/null || true
  done < <(docker ps -a --format '{{.Names}}' 2>/dev/null || true)

  # Save compose files if you have standard locations
  mkdir -p "${WORK_DIR}/docker/compose"
  for base in /srv/prod /srv/stag /home/dev/projects; do
    if [[ -d "$base" ]]; then
      find "$base" -maxdepth 5 -type f \
        \( -iname "docker-compose.yml" -o -iname "docker-compose*.yml" -o -iname "compose.yml" -o -iname "*.override.yml" \) \
        -print0 2>/dev/null | while IFS= read -r -d '' f; do
          # keep relative path
          rel="${f#/}"
          mkdir -p "${WORK_DIR}/docker/compose/$(dirname "$rel")"
          cp -a "$f" "${WORK_DIR}/docker/compose/$rel" 2>/dev/null || true
        done
    fi
  done
}

# Copy important /etc configuration fragments into the workdir for inclusion
# in the final bundle. We keep these separate under WORK_DIR/etc to make it
# easy to inspect configuration without extracting the full filesystem archive.
backup_etc_configs() {
  log "Backing up important /etc configuration (traefik, systemd, docker, network)"
  mkdir -p "${WORK_DIR}/etc"

  # List of etc paths we want to snapshot (if present)
  etc_paths=(
    "/etc/traefik"
    "/etc/systemd"
    "/etc/docker"
    "/etc/netplan"
    "/etc/network"
    "/etc/docker/daemon.json"
    "/etc/default/docker"
  )

  for p in "${etc_paths[@]}"; do
    if [[ -e "$p" ]]; then
      # Preserve relative path under WORK_DIR/etc
      dest_dir="${WORK_DIR}/etc$(dirname "$p")"
      mkdir -p "$dest_dir"
      cp -a "$p" "$dest_dir/" 2>/dev/null || {
        # fallback single-file copy
        if [[ -f "$p" ]]; then
          cp -a "$p" "${WORK_DIR}/etc/" 2>/dev/null || log "WARN: failed to copy $p"
        else
          log "WARN: failed to copy $p"
        fi
      }
    fi
  done

  # Docker stores some network data under /var/lib/docker/network - capture a small snapshot
  if [[ -d "/var/lib/docker/network" ]]; then
    mkdir -p "${WORK_DIR}/etc_var_lib_docker"
    tar -cpf - -C /var/lib docker/network 2>/dev/null | tar -xpf - -C "${WORK_DIR}/etc_var_lib_docker" 2>/dev/null || true
  fi

  # Also capture any runtime Traefik directory under /opt (common on this host)
  if [[ -d "/opt/traefik" ]]; then
    log "Also snapshotting /opt/traefik -> ${WORK_DIR}/opt/traefik"
    mkdir -p "${WORK_DIR}/opt"
    cp -a /opt/traefik "${WORK_DIR}/opt/" 2>/dev/null || log "WARN: failed to copy /opt/traefik"
  else
    log "Note: /opt/traefik not present, skipping"
  fi

  # Clean up common noisy files from the workdir so meta archive doesn't include logs/caches
  log "Cleaning workdir: removing log and cache artefacts from ${WORK_DIR}"
  # remove log files
  find "${WORK_DIR}" -type f \( -iname '*.log' -o -iname '*.log.*' \) -exec rm -f {} + 2>/dev/null || true
  # remove directories named .cache, cache, .vscode-server, CachedProfilesData
  find "${WORK_DIR}" -type d \( -iname '.cache' -o -iname 'cache' -o -iname '.vscode-server' -o -iname 'CachedProfilesData' \) -prune -exec rm -rf {} + 2>/dev/null || true
}

backup_docker_volumes() {
  if ! command -v docker >/dev/null 2>&1; then
    return
  fi

  mkdir -p "${WORK_DIR}/docker/volume-archives"

  case "$DOCKER_VOLUME_MODE" in
    none)
      log "Docker volumes: skipped (DOCKER_VOLUME_MODE=none)"
      return
      ;;
    names)
      log "Docker volumes: backing up selected volumes (names)…"
      ;;
    all)
      log "Docker volumes: backing up ALL volumes…"
      ;;
    *)
      die "Invalid DOCKER_VOLUME_MODE=$DOCKER_VOLUME_MODE (use none|names|all)"
      ;;
  esac

  local -a vols=()
  if [[ "$DOCKER_VOLUME_MODE" == "all" ]]; then
    mapfile -t vols < <(docker volume ls --format '{{.Name}}' 2>/dev/null || true)
  else
    vols=("${DOCKER_VOLUMES_INCLUDE[@]}")
  fi

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY-RUN: would archive docker volumes: ${vols[*]:-<none selected>}"
    return
  fi

  if [[ "${#vols[@]}" -eq 0 ]]; then
    log "No docker volumes selected."
    return
  fi

  local -a volume_exclude_args=(
    "--exclude=.cache"
    "--exclude=.cache/**"
    "--exclude=*/.cache"
    "--exclude=*/.cache/**"
    "--exclude=cache"
    "--exclude=cache/**"
    "--exclude=*/cache"
    "--exclude=*/cache/**"
    "--exclude=*.log"
    "--exclude=*.log.*"
    "--exclude=*/logs"
    "--exclude=*/logs/**"
  )

  # Archive each volume using a minimal alpine container (safe + consistent)
  for v in "${vols[@]}"; do
    [[ -n "$v" ]] || continue
    log "Archiving volume: $v"
    out="${WORK_DIR}/docker/volume-archives/${v}.tar"
    docker run --rm \
      -v "${v}:/v:ro" \
      -v "${WORK_DIR}/docker/volume-archives:/out" \
      alpine:3.20 tar -C /v "${volume_exclude_args[@]}" -cpf "/out/${v}.tar" . >/dev/null 2>&1 \
      || log "WARN: failed to archive volume $v (maybe not present?)"
  done
}

backup_luks_config() {
  [[ "$INCLUDE_LUKS_CONFIG" == "1" ]] || return

  log "Backing up LUKS/encryption configuration (no secrets by default)…"
  mkdir -p "${WORK_DIR}/luks"

  # crypttab + initramfs config
  [[ -f /etc/crypttab ]] && cp -a /etc/crypttab "${WORK_DIR}/luks/" || true
  [[ -f /etc/fstab ]] && cp -a /etc/fstab "${WORK_DIR}/luks/" || true
  cp -a /etc/initramfs-tools "${WORK_DIR}/luks/" 2>/dev/null || true
  cp -a /etc/cryptsetup-initramfs "${WORK_DIR}/luks/" 2>/dev/null || true
  cp -a /etc/default/grub "${WORK_DIR}/luks/" 2>/dev/null || true

  # LUKS headers dump (metadata) if we can identify underlying device from mapper
  if [[ -e "/dev/mapper/${LUKS_MAPPER_NAME}" ]]; then
    cryptsetup status "${LUKS_MAPPER_NAME}" > "${WORK_DIR}/luks/cryptsetup_status_${LUKS_MAPPER_NAME}.txt" 2>&1 || true
  fi

  # Dump luks info for any LUKS devices found
  lsblk -pn -o NAME,TYPE,FSTYPE | awk '$2=="part" && $3 ~ /crypto_LUKS/ {print $1}' | while read -r dev; do
    [[ -n "$dev" ]] || continue
    fname="$(basename "$dev")"
    cryptsetup luksDump "$dev" > "${WORK_DIR}/luks/luksDump_${fname}.txt" 2>&1 || true
  done

  # Keyfiles OPTIONAL (strong warning)
  if [[ "$INCLUDE_LUKS_KEYFILES" == "1" ]]; then
    log "WARNING: Including keyfiles in backup (INCLUDE_LUKS_KEYFILES=1). Ensure backup target is encrypted and access-controlled."
    mkdir -p "${WORK_DIR}/luks/keyfiles"
    for k in "${POTENTIAL_KEYFILES[@]}"; do
      if [[ -f "$k" ]]; then
        cp -a "$k" "${WORK_DIR}/luks/keyfiles/" || true
      fi
    done
  else
    # store only hashes if present (for auditing)
    for k in "${POTENTIAL_KEYFILES[@]}"; do
      if [[ -f "$k" ]]; then
        sha256sum "$k" >> "${WORK_DIR}/luks/keyfiles_hashes.txt" || true
      fi
    done
  fi
}

backup_filesystem() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY-RUN: would create filesystem backup archive (skipped)"
    return
  fi

  log "Creating filesystem backup archive…"
  local archive="${OUT_DIR}/fs_${HOST_TAG}_${NOW}.$(compress_ext)"
  local tmp="${WORK_DIR}/fs.tar"
  local -a existing_paths=()

  for p in "${INCLUDE_PATHS[@]}"; do
    if [[ -e "$p" ]]; then
      existing_paths+=("$p")
    else
      log "WARN: skipping missing include path during archive creation: $p"
    fi
  done

  [[ "${#existing_paths[@]}" -gt 0 ]] || die "No existing include paths to archive."

  # Build tar stream
  tar_with_excludes "$tmp" "${existing_paths[@]}" 2> "${REPORT_DIR}/tar_stderr.txt" || die "Filesystem tar creation failed. See ${REPORT_DIR}/tar_stderr.txt"

  # Compress
  compress_stream "$archive" < "$tmp"
  rm -f "$tmp"

  # Quick post-check: ensure ld.so.cache wasn't accidentally included; if found, rebuild archive with explicit excludes
  if list_archive_contents "$archive" | grep -q "ld.so.cache"; then
    log "WARN: ld.so.cache found in archive — rebuilding fs archive with explicit excludes"
    local tmp2="${WORK_DIR}/fs_rebuild.tar"
    tar --xattrs --acls --numeric-owner -cpf "$tmp2" --exclude='ld.so.cache' --exclude='etc/ld.so.cache' --exclude='./etc/ld.so.cache' "${existing_paths[@]}" 2>>"${REPORT_DIR}/tar_stderr.txt" || die "Filesystem tar rebuild failed. See ${REPORT_DIR}/tar_stderr.txt"
    compress_stream "$archive" < "$tmp2"
    rm -f "$tmp2"
  fi

  # Checksums
  echo "$(sha256_file "$archive")  $(basename "$archive")" > "${OUT_DIR}/SHA256SUMS.txt"
  write_kv "fs_archive" "$(basename "$archive")"
  write_kv "fs_archive_sha256" "$(sha256_file "$archive")"
}

backup_workdir_bundle() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY-RUN: would bundle metadata/config snapshots (skipped)"
    return
  fi

  log "Bundling metadata/config snapshots…"
  local archive="${OUT_DIR}/meta_${HOST_TAG}_${NOW}.$(compress_ext)"
  local tmp="${WORK_DIR}/meta.tar"

  tar --xattrs --acls --numeric-owner -cpf "$tmp" -C "$WORK_DIR" . -C "$REPORT_DIR" . 2>/dev/null || die "Metadata bundle tar creation failed."
  compress_stream "$archive" < "$tmp"
  rm -f "$tmp"

  echo "$(sha256_file "$archive")  $(basename "$archive")" >> "${OUT_DIR}/SHA256SUMS.txt"
  write_kv "meta_archive" "$(basename "$archive")"
  write_kv "meta_archive_sha256" "$(sha256_file "$archive")"
}

write_restore_notes() {
  cat > "${REPORT_DIR}/RESTORE_NOTES.txt" <<'EOF'
RESTORE NOTES (high level)

1) Extract meta archive first to review configuration snapshots.
   - Docker: inspect json files, compose files under docker/compose/
   - LUKS config: crypttab, initramfs-tools, luksDump outputs (no secrets unless enabled)
   - Inventory: packages list, lsblk, blkid, mounts

2) Extract filesystem archive to a prepared target (preferably from rescue environment):
   - tar --xattrs --acls --numeric-owner -xpf fs_*.tar.* -C /mnt/target

3) Rebuild initramfs / grub if encryption/boot config changed:
   - update-initramfs -u -k all
   - update-grub

4) Docker restore:
   - restore compose stacks from compose directory
   - restore volumes from volume-archives (if created)
     Example:
       docker volume create myvol
       docker run --rm -v myvol:/v -v $PWD:/in alpine sh -c "cd /v && tar -xpf /in/myvol.tar"

EOF
}

write_backup_content_log() {
  local log_file="${REPORT_DIR}/BACKUP_CONTENT.log"
  local fs_archive="${OUT_DIR}/fs_${HOST_TAG}_${NOW}.$(compress_ext)"
  local meta_archive="${OUT_DIR}/meta_${HOST_TAG}_${NOW}.$(compress_ext)"

  {
    echo "Backup content summary"
    echo "generated_at=$(date -Is)"
    echo "host=${HOST_TAG}"
    echo "backup_dir=${BACKUP_DIR}"
    echo "out_dir=${OUT_DIR}"
    echo "report_dir=${REPORT_DIR}"
    echo
    echo "=== Archive files ==="
    ls -lh "${OUT_DIR}" 2>/dev/null || true
    echo
    echo "=== Checksums ==="
    cat "${OUT_DIR}/SHA256SUMS.txt" 2>/dev/null || true
    echo

    if [[ -f "$fs_archive" ]]; then
      echo "=== Filesystem archive content: $(basename "$fs_archive") ==="
      list_archive_contents "$fs_archive" || echo "WARN: could not list filesystem archive content"
      echo
    fi

    if [[ -f "$meta_archive" ]]; then
      echo "=== Metadata archive content: $(basename "$meta_archive") ==="
      list_archive_contents "$meta_archive" || echo "WARN: could not list metadata archive content"
      echo
    fi
  } > "$log_file"

  write_kv "backup_content_log" "$(basename "$log_file")"
}

create_final_bundle_archive() {
  [[ "$DRY_RUN" -eq 1 ]] && {
    log "DRY-RUN: would create final backup bundle archive (FINAL_BUNDLE_FORMAT=${FINAL_BUNDLE_FORMAT})"
    return
  }

  local bundle_file=""
  local rel_name=""

  case "$FINAL_BUNDLE_FORMAT" in
    none)
      log "Final bundle archive: skipped (FINAL_BUNDLE_FORMAT=none)"
      return
      ;;
    tar.gz)
      rel_name="backup_bundle_${HOST_TAG}_${NOW}.tar.gz"
      bundle_file="${BACKUP_DIR}/${rel_name}"
      tar --xattrs --acls --numeric-owner -czpf "$bundle_file" -C "$BACKUP_DIR" out report work || die "Failed to create final tar.gz bundle"
      ;;
    zip)
      need_cmd zip
      rel_name="backup_bundle_${HOST_TAG}_${NOW}.zip"
      bundle_file="${BACKUP_DIR}/${rel_name}"
      (cd "$BACKUP_DIR" && zip -qry "$bundle_file" out report work) || die "Failed to create final zip bundle"
      ;;
    *)
      die "Invalid FINAL_BUNDLE_FORMAT=$FINAL_BUNDLE_FORMAT (use none|tar.gz|zip)"
      ;;
  esac

  if [[ -n "$bundle_file" && -f "$bundle_file" ]]; then
    echo "$(sha256_file "$bundle_file")  $(basename "$bundle_file")" >> "${OUT_DIR}/SHA256SUMS.txt"
    write_kv "final_bundle_archive" "$rel_name"
    write_kv "final_bundle_archive_sha256" "$(sha256_file "$bundle_file")"
    log "Created final backup bundle: $bundle_file"
  fi
}

cleanup_old_backups() {
  # Remove backup directories older than RETENTION_DAYS under BACKUP_ROOT/HOST_TAG
  local base="${BACKUP_ROOT}/${HOST_TAG}"
  [[ -d "$base" ]] || return

  log "Cleaning up backups older than ${RETENTION_DAYS} days in $base"
  # Find candidate dirs (exclude the current BACKUP_DIR)
  mapfile -t candidates < <(find "$base" -maxdepth 1 -mindepth 1 -type d -mtime +"${RETENTION_DAYS}" -printf '%p\n' | sort)

  if [[ ${#candidates[@]} -eq 0 ]]; then
    log "No old backups to remove"
    return
  fi

  for d in "${candidates[@]}"; do
    # never remove the directory we're currently writing into
    if [[ "$d" == "$BACKUP_DIR" ]]; then
      log "Skipping current backup dir: $d"
      continue
    fi
    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "DRY-RUN: would remove old backup: $d"
    else
      log "Removing old backup: $d"
      rm -rf "$d" || log "WARN: failed to remove $d"
    fi
  done
}

remote_push() {
  [[ "$REMOTE_ENABLED" == "1" ]] || return
  [[ -n "$REMOTE_TARGET" ]] || die "REMOTE_ENABLED=1 but REMOTE_TARGET is empty"

  need_cmd rsync
  log "Pushing backup to remote via rsync: $REMOTE_TARGET"
  local bw=""
  [[ "$RSYNC_BW_LIMIT" != "0" ]] && bw="--bwlimit=$RSYNC_BW_LIMIT"

  rsync -aH --info=stats2 --delete-delay $bw \
    "${BACKUP_DIR}/" "${REMOTE_TARGET}/${HOST_TAG}/${NOW}/"
}

# --------- main ----------
main() {
  preflight_root
  preflight_lock

  need_cmd tar
  need_cmd df
  need_cmd sha256sum
  need_cmd lsblk
  need_cmd blkid
  need_cmd ip
  need_cmd mount

  if [[ "$COMPRESSOR" == "zstd" ]]; then need_cmd zstd; fi
  if [[ "$COMPRESSOR" == "gzip" ]]; then need_cmd gzip; fi

  # crypto tools best-effort
  if [[ "$INCLUDE_LUKS_CONFIG" == "1" ]]; then
    if ! command -v cryptsetup >/dev/null 2>&1; then
      log "WARN: cryptsetup missing; luks config dump limited."
      INCLUDE_LUKS_CONFIG="0"
    fi
  fi

  # Record environment
  write_kv "host" "$HOST_TAG"
  write_kv "timestamp" "$NOW"
  write_kv "backup_root" "$BACKUP_ROOT"
  write_kv "backup_dir" "$BACKUP_DIR"
  write_kv "compressor" "$COMPRESSOR"
  write_kv "final_bundle_format" "$FINAL_BUNDLE_FORMAT"
  write_kv "docker_volume_mode" "$DOCKER_VOLUME_MODE"
  write_kv "backup_mode" "$BACKUP_MODE"
  write_kv "include_luks_config" "$INCLUDE_LUKS_CONFIG"
  write_kv "include_luks_keyfiles" "$INCLUDE_LUKS_KEYFILES"
  write_kv "retention_days" "$RETENTION_DAYS"

  log "Preflight checks…"
  preflight_space
  preflight_paths
  preflight_services
  preflight_docker
  preflight_encryption

  collect_inventory

  # Snapshots
  backup_docker_metadata
  backup_docker_volumes
  backup_luks_config
  # Add explicit /etc snapshots before creating metadata bundle,
  # so they are included in meta archive.
  backup_etc_configs
  write_restore_notes

  # Archives
  # Apply mode-specific behaviour: normalize and apply
  BACKUP_MODE="$(tr '[:upper:]' '[:lower:]' <<<"$BACKUP_MODE")"
  case "$BACKUP_MODE" in
    full)
      log "Backup mode: full (default)"
      # keep default behaviour
      ;;
    config)
      log "Backup mode: config-only (small, /etc + metadata)"
      INCLUDE_PATHS=("/etc")
      DOCKER_VOLUME_MODE="none"
      INCLUDE_LUKS_CONFIG="1"
      INCLUDE_LUKS_KEYFILES="0"
      ;;
    luks)
      log "Backup mode: luks (LUKS config + keyfiles)"
      INCLUDE_PATHS=()
      DOCKER_VOLUME_MODE="none"
      INCLUDE_LUKS_CONFIG="1"
      INCLUDE_LUKS_KEYFILES="1"
      ;;
    *)
      die "Unknown BACKUP_MODE=$BACKUP_MODE (use full|config|luks)"
      ;;
  esac

  # filesystem backup skipped in luks-only mode
  if [[ "$BACKUP_MODE" != "luks" ]]; then
    backup_filesystem
  else
    log "Skipping filesystem archive (luks-only mode)"
  fi
  backup_workdir_bundle
  write_backup_content_log
  create_final_bundle_archive
  cleanup_old_backups

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY-RUN complete. Workdir with snapshots: $WORK_DIR"
    # list captured snapshot top-level
    ls -lA "$WORK_DIR" || true
    exit 0
  fi

  # Final report
  {
    echo "Backup created: $BACKUP_DIR"
    echo "Archives in:   $OUT_DIR"
    echo "Report in:     $REPORT_DIR"
    echo
    echo "SHA256SUMS:"
    cat "${OUT_DIR}/SHA256SUMS.txt"
  } | tee "${REPORT_DIR}/SUMMARY.txt"

  # Optional remote push
  remote_push

  log "DONE."
}

main "$@"
