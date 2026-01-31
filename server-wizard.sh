#!/usr/bin/env bash
set -euo pipefail

# -----------------------------
# Server Backup Wizard (Ubuntu)
# rsync -> staging -> tar archive to RAID mount
# -----------------------------

# Nicer whiptail colors (less 1997)
export NEWT_COLORS='
root=white,black
border=white,black
window=white,black
shadow=black,black
title=yellow,black
textbox=white,black
button=black,white
actbutton=white,blue
checkbox=white,black
actcheckbox=white,blue
entry=white,black
label=white,black
listbox=white,black
actsellistbox=white,blue
'

umask 077

LOG_FILE="/var/log/server-backup.log"
CONF_FILE="/etc/server-backup-wizard.conf"

HOST="$(hostname -s 2>/dev/null || hostname || echo unknown-host)"
TS="$(date +%F_%H-%M-%S)"

# Defaults (can be changed in UI)
DEST_BASE=""
RETENTION_COUNT="14"
MIN_FREE_GB="10"

# Toggles
INC_ETC="yes"
INC_SSH="yes"
INC_NGINX="auto"
INC_APACHE="auto"
INC_LETSENCRYPT="auto"
INC_SYSTEMD="yes"
INC_CRON="yes"
INC_NETPLAN="auto"
INC_UFW="auto"
INC_VARWWW="auto"
INC_HOME="yes"
INC_ROOT_HOME="no"
INC_DOCKER_META="auto"     # /etc/docker only
INC_DOCKER_DATA="no"       # /var/lib/docker (OFF by default)

# Sensitive toggle
INCLUDE_PRIVATE_KEYS="no"  # if no, we exclude known private key patterns from /etc/ssh and home

# Exclusions (common junk)
DEFAULT_EXCLUDES=(
  "/proc/*" "/sys/*" "/dev/*" "/run/*" "/tmp/*"
  "/var/tmp/*" "/var/cache/*" "/var/lib/apt/lists/*"
  "/swapfile" "/lost+found"
  "/home/*/.cache/*" "/home/*/Downloads/*" "/home/*/.local/share/Trash/*"
  "/home/*/node_modules/*" "/home/*/.npm/*" "/home/*/.cargo/registry/*"
)

EXTRA_EXCLUDES=()

log() {
  local msg="[$(date '+%F %T')] $*"
  echo "$msg" | tee -a "$LOG_FILE" >/dev/null
}

die() {
  log "ERROR: $*"
  echo "ERROR: $*" >&2
  exit 1
}

need_root() {
  [[ "${EUID:-$(id -u)}" -eq 0 ]] || die "Run as root (sudo). Need access to /etc and system paths."
}

have() { command -v "$1" >/dev/null 2>&1; }

# ---------- UI helpers (whiptail if available, else text) ----------
USE_WHIPTAIL="no"
if have whiptail; then USE_WHIPTAIL="yes"; fi

ui_msg() {
  if [[ "$USE_WHIPTAIL" == "yes" ]]; then
    whiptail --title "Backup Wizard" --msgbox "$1" 12 72
  else
    echo -e "\n$1\n"
    read -r -p "Press Enter to continue..."
  fi
}

ui_yesno() {
  local prompt="$1" default="${2:-yes}"
  if [[ "$USE_WHIPTAIL" == "yes" ]]; then
    if [[ "$default" == "yes" ]]; then
      whiptail --title "Backup Wizard" --yesno "$prompt" 12 72
    else
      whiptail --title "Backup Wizard" --yesno "$prompt" 12 72 --defaultno
    fi
  else
    local yn
    while true; do
      read -r -p "$prompt (y/n) [${default:0:1}]: " yn || true
      yn="${yn:-${default:0:1}}"
      case "$yn" in
        y|Y) return 0 ;;
        n|N) return 1 ;;
      esac
    done
  fi
}

ui_input() {
  local prompt="$1" default="${2:-}"
  if [[ "$USE_WHIPTAIL" == "yes" ]]; then
    local tmpfile result
    tmpfile="$(mktemp)"
    if whiptail --title "Backup Wizard" --inputbox "$prompt" 12 72 "$default" 2>"$tmpfile"; then
      result="$(<"$tmpfile")"
    else
      result="$default"
    fi
    rm -f "$tmpfile"
    echo "$result"
  else
    read -r -p "$prompt [$default]: " val || true
    echo "${val:-$default}"
  fi
}

ui_menu() {
  local title="$1" prompt="$2"; shift 2
  if [[ "$USE_WHIPTAIL" == "yes" ]]; then
    local tmpfile result
    tmpfile="$(mktemp)"
    if whiptail --title "$title" --menu "$prompt" 18 78 10 "$@" 2>"$tmpfile"; then
      result="$(<"$tmpfile")"
    else
      result=""
    fi
    rm -f "$tmpfile"
    echo "$result"
  else
    echo -e "\n$title\n$prompt\n"
    local i=1
    local tags=()
    while [[ $# -gt 0 ]]; do
      local tag="$1"; local item="$2"
      echo "  $i) $tag - $item"
      tags+=("$tag")
      shift 2
      ((i++))
    done
    local sel
    read -r -p "Choose number: " sel
    echo "${tags[$((sel-1))]:-}"
  fi
}

ui_checklist() {
  local title="$1" prompt="$2"; shift 2
  if [[ "$USE_WHIPTAIL" == "yes" ]]; then
    local tmpfile result
    tmpfile="$(mktemp)"
    if whiptail --title "$title" --checklist "$prompt" 22 86 14 "$@" 2>"$tmpfile"; then
      result="$(<"$tmpfile")"
    else
      result=""
    fi
    rm -f "$tmpfile"
    echo "$result"
  else
    # Simple text fallback: user types comma-separated keys
    echo -e "\n$title\n$prompt\n"
    local keys=()
    local defaults=()
    while [[ $# -gt 0 ]]; do
      local key="$1"; local label="$2"; local status="$3"
      echo "  - $key: $label (default: $status)"
      keys+=("$key")
      if [[ "$status" == "ON" ]]; then defaults+=("$key"); fi
      shift 3
    done
    local def_str
    def_str="$(IFS=,; echo "${defaults[*]}")"
    read -r -p "Enter keys (comma-separated) [$def_str]: " sel
    sel="${sel:-$def_str}"
    # Return space-separated in whiptail-like quoted format
    sel="${sel//,/ }"
    echo "$sel"
  fi
}

# ---------- Detection ----------
path_exists() { [[ -e "$1" ]]; }

auto_toggle() {
  # $1 = auto|yes|no, $2 = path
  local mode="$1" path="$2"
  if [[ "$mode" == "auto" ]]; then
    if path_exists "$path"; then echo "yes"; else echo "no"; fi
  else
    echo "$mode"
  fi
}

detect_mount_candidates() {
  # list mountpoints that smell like RAID/external
  # Prefer /mnt /media /srv /data /raid but include others (excluding /, /boot, /proc, etc.)
  findmnt -rn -o TARGET,SOURCE,FSTYPE | awk '
    $1 ~ /^\/(mnt|media|srv|data|raid|storage)/ {print $0}
  '
}

choose_destination() {
  local candidates
  candidates="$(detect_mount_candidates || true)"

  if [[ -n "$candidates" ]]; then
    local menu_items=()
    while read -r target source fstype; do
      [[ -z "$target" ]] && continue
      menu_items+=("$target" "$source ($fstype)")
    done <<<"$candidates"

    local pick
    pick="$(ui_menu "Backup Destination" "Pick a mounted destination (or choose CUSTOM):" \
      "${menu_items[@]}" \
      "CUSTOM" "Type a path manually")" || true

    if [[ "$pick" == "CUSTOM" || -z "$pick" ]]; then
      DEST_BASE="$(ui_input "Enter destination base path (must be a mounted RAID path)" "/mnt/raid")"
    else
      DEST_BASE="$pick"
    fi
  else
    DEST_BASE="$(ui_input "No obvious RAID mounts found. Enter destination base path:" "/mnt/raid")"
  fi
}

validate_destination() {
  [[ -n "$DEST_BASE" ]] || die "Destination path is empty."
  [[ -d "$DEST_BASE" ]] || die "Destination '$DEST_BASE' does not exist."
  # Ensure it's a mountpoint or inside a mounted filesystem (findmnt -T checks)
  findmnt -T "$DEST_BASE" >/dev/null 2>&1 || die "'$DEST_BASE' doesn't look like it's on a mounted filesystem."
  local avail_kb
  avail_kb="$(df -Pk "$DEST_BASE" | awk 'NR==2{print $4}')"
  local avail_gb=$(( avail_kb / 1024 / 1024 ))
  (( avail_gb >= MIN_FREE_GB )) || die "Not enough free space on '$DEST_BASE' (${avail_gb}GB free, need >= ${MIN_FREE_GB}GB)."
}

save_config() {
  cat >"$CONF_FILE" <<EOF
DEST_BASE="$DEST_BASE"
RETENTION_COUNT="$RETENTION_COUNT"
MIN_FREE_GB="$MIN_FREE_GB"

INC_ETC="$INC_ETC"
INC_SSH="$INC_SSH"
INC_NGINX="$INC_NGINX"
INC_APACHE="$INC_APACHE"
INC_LETSENCRYPT="$INC_LETSENCRYPT"
INC_SYSTEMD="$INC_SYSTEMD"
INC_CRON="$INC_CRON"
INC_NETPLAN="$INC_NETPLAN"
INC_UFW="$INC_UFW"
INC_VARWWW="$INC_VARWWW"
INC_HOME="$INC_HOME"
INC_ROOT_HOME="$INC_ROOT_HOME"
INC_DOCKER_META="$INC_DOCKER_META"
INC_DOCKER_DATA="$INC_DOCKER_DATA"

INCLUDE_PRIVATE_KEYS="$INCLUDE_PRIVATE_KEYS"

EXTRA_EXCLUDES=($(printf '"%s" ' ${EXTRA_EXCLUDES[*]+"${EXTRA_EXCLUDES[@]}"}))
EOF
  chmod 600 "$CONF_FILE"
  log "Saved config to $CONF_FILE"
}

load_config() {
  if [[ -f "$CONF_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$CONF_FILE"
    log "Loaded config from $CONF_FILE"
  fi
}

build_sources() {
  local src=()

  # /etc (broad), but we still exclude volatile stuff via rsync excludes
  if [[ "$INC_ETC" == "yes" ]]; then src+=("/etc"); fi

  if [[ "$INC_SSH" == "yes" ]]; then
    # already in /etc, but keeping explicit for clarity/restore expectations
    src+=("/etc/ssh")
  fi

  local nginx="$(auto_toggle "$INC_NGINX" "/etc/nginx")"
  if [[ "$nginx" == "yes" ]]; then src+=("/etc/nginx"); fi

  local apache="$(auto_toggle "$INC_APACHE" "/etc/apache2")"
  if [[ "$apache" == "yes" ]]; then src+=("/etc/apache2"); fi

  local le="$(auto_toggle "$INC_LETSENCRYPT" "/etc/letsencrypt")"
  if [[ "$le" == "yes" ]]; then src+=("/etc/letsencrypt"); fi

  if [[ "$INC_SYSTEMD" == "yes" ]]; then src+=("/etc/systemd"); fi
  if [[ "$INC_CRON" == "yes" ]]; then
    src+=("/etc/cron.d" "/etc/cron.daily" "/etc/cron.hourly" "/etc/cron.weekly" "/etc/cron.monthly" "/etc/crontab" "/var/spool/cron")
  fi

  local netplan="$(auto_toggle "$INC_NETPLAN" "/etc/netplan")"
  if [[ "$netplan" == "yes" ]]; then src+=("/etc/netplan"); fi

  local ufw="$(auto_toggle "$INC_UFW" "/etc/ufw")"
  if [[ "$ufw" == "yes" ]]; then src+=("/etc/ufw"); fi

  local varwww="$(auto_toggle "$INC_VARWWW" "/var/www")"
  if [[ "$varwww" == "yes" ]]; then src+=("/var/www"); fi

  if [[ "$INC_HOME" == "yes" ]]; then src+=("/home"); fi
  if [[ "$INC_ROOT_HOME" == "yes" ]]; then src+=("/root"); fi

  local dmeta="$(auto_toggle "$INC_DOCKER_META" "/etc/docker")"
  if [[ "$dmeta" == "yes" ]]; then src+=("/etc/docker"); fi

  if [[ "$INC_DOCKER_DATA" == "yes" && -d "/var/lib/docker" ]]; then
    src+=("/var/lib/docker")
  fi

  # Deduplicate: remove paths already covered by a parent path in the list
  local all_sorted
  all_sorted="$(printf "%s\n" "${src[@]}" | awk 'NF' | sort -u)"
  local deduped=()
  while IFS= read -r p; do
    [[ -z "$p" ]] && continue
    local dominated="no"
    for existing in "${deduped[@]}"; do
      if [[ "$p" == "$existing"/* ]]; then
        dominated="yes"
        break
      fi
    done
    if [[ "$dominated" == "no" ]]; then
      deduped+=("$p")
    fi
  done <<<"$all_sorted"
  printf "%s\n" "${deduped[@]}"
}

build_excludes() {
  local ex=("${DEFAULT_EXCLUDES[@]}" "${EXTRA_EXCLUDES[@]}")

  if [[ "$INCLUDE_PRIVATE_KEYS" == "no" ]]; then
    # Common private key patterns (not perfect, but helps)
    ex+=(
      "/etc/ssh/ssh_host_*_key"
      "/home/*/.ssh/id_*"
      "/root/.ssh/id_*"
      "/home/*/.gnupg/*"
      "/root/.gnupg/*"
    )
    # Allow public keys:
    # public keys end with .pub; the above still excludes id_*.pub, so we re-include via rsync filter below
    # We'll use --filter to include .pub
  fi

  printf "%s\n" "${ex[@]}" | awk 'NF' | sort -u
}

run_backup() {
  validate_destination

  local backup_root="$DEST_BASE/backups/$HOST"
  local run_dir="$backup_root/$TS"
  local stage_dir="$run_dir/stage"
  local archive_dir="$run_dir"
  mkdir -p "$stage_dir" "$archive_dir"

  log "Backup starting: host=$HOST dest=$run_dir"

  mapfile -t sources < <(build_sources)
  if [[ "${#sources[@]}" -eq 0 ]]; then
    die "No sources selected."
  fi

  mapfile -t excludes < <(build_excludes)

  # Create excludes file for rsync
  local excl_file="$run_dir/rsync.excludes"
  printf "%s\n" "${excludes[@]}" >"$excl_file"

  # Rsync options
  local rsync_opts=(-aHAX --numeric-ids --info=progress2 --delete-excluded)

  # Safer: never cross filesystem boundaries unless user explicitly wants it
  rsync_opts+=(-x)

  # If we excluded id_* patterns, re-include public keys (.pub) in SSH dirs only
  # so rsync's first-match-wins rule keeps them safe from the id_* exclusion.
  if [[ "$INCLUDE_PRIVATE_KEYS" == "no" ]]; then
    rsync_opts+=(
      --include="/etc/ssh/ssh_host_*_key.pub"
      --include="/home/*/.ssh/id_*.pub"
      --include="/root/.ssh/id_*.pub"
    )
  fi

  # Excludes
  rsync_opts+=(--exclude-from="$excl_file")

  log "Rsync sources:"
  printf "  %s\n" "${sources[@]}" | tee -a "$LOG_FILE" >/dev/null

  log "Rsync to staging: $stage_dir"
  # Copy each source into a mirrored folder structure inside stage
  for src in "${sources[@]}"; do
    [[ -e "$src" ]] || continue
    local rel="${src#/}"     # remove leading /
    local target_parent="$stage_dir/$(dirname "$rel")"
    mkdir -p "$target_parent"
    nice -n 19 ionice -c3 rsync "${rsync_opts[@]}" "$src" "$target_parent/" | tee -a "$LOG_FILE"
  done

  # Archive
  local archive_name="$archive_dir/${HOST}_${TS}.tar"
  local final_archive=""

  if have zstd; then
    final_archive="${archive_name}.zst"
    log "Creating archive (tar.zst): $final_archive"
    nice -n 19 ionice -c3 tar -C "$stage_dir" -cpf - . | nice -n 19 ionice -c3 zstd -T0 -3 -o "$final_archive"
  else
    final_archive="${archive_name}.gz"
    log "Creating archive (tar.gz): $final_archive"
    nice -n 19 ionice -c3 tar -C "$stage_dir" -czpf "$final_archive" .
  fi

  chmod 600 "$final_archive" || true

  # Remove staging directory to avoid doubling disk usage
  rm -rf "$stage_dir"
  log "Cleaned up staging directory."

  # Write a manifest
  {
    echo "HOST=$HOST"
    echo "TIMESTAMP=$TS"
    echo "DEST_BASE=$DEST_BASE"
    echo "ARCHIVE=$(basename "$final_archive")"
    echo "SOURCES:"
    printf "  %s\n" "${sources[@]}"
    echo "EXCLUDES_FILE=$(basename "$excl_file")"
  } >"$run_dir/manifest.txt"
  chmod 600 "$run_dir/manifest.txt" || true

  log "Backup complete: $final_archive"

  # Retention: keep last N run folders
  if [[ "$RETENTION_COUNT" =~ ^[0-9]+$ ]] && (( RETENTION_COUNT > 0 )); then
    log "Applying retention: keep last $RETENTION_COUNT backups under $backup_root"
    # list dirs newest first, remove beyond N
    mapfile -t runs < <(ls -1dt "$backup_root"/*/ 2>/dev/null || true)
    local count="${#runs[@]}"
    if (( count > RETENTION_COUNT )); then
      for ((i=RETENTION_COUNT; i<count; i++)); do
        log "Deleting old backup folder: ${runs[$i]}"
        rm -rf "${runs[$i]}"
      done
    fi
  fi

  ui_msg "Backup complete.\n\nArchive:\n$final_archive\n\nRun folder:\n$run_dir\n\nLog:\n$LOG_FILE"
}

configure() {
  choose_destination

  RETENTION_COUNT="$(ui_input "How many backups to keep? (retention count)" "$RETENTION_COUNT")"
  MIN_FREE_GB="$(ui_input "Minimum free space required on destination (GB)" "$MIN_FREE_GB")"

  # Checkboxes
  local opts=()
  opts+=("INC_ETC" "Include /etc (broad system config)" "$( [[ "$INC_ETC" == "yes" ]] && echo ON || echo OFF )")
  opts+=("INC_SSH" "Include SSH configs (/etc/ssh)" "$( [[ "$INC_SSH" == "yes" ]] && echo ON || echo OFF )")
  opts+=("INC_NGINX" "Include nginx config (/etc/nginx) [auto]" "$( [[ "$INC_NGINX" != "no" ]] && echo ON || echo OFF )")
  opts+=("INC_APACHE" "Include apache config (/etc/apache2) [auto]" "$( [[ "$INC_APACHE" != "no" ]] && echo ON || echo OFF )")
  opts+=("INC_LETSENCRYPT" "Include Let's Encrypt (/etc/letsencrypt) [auto]" "$( [[ "$INC_LETSENCRYPT" != "no" ]] && echo ON || echo OFF )")
  opts+=("INC_SYSTEMD" "Include systemd units (/etc/systemd)" "$( [[ "$INC_SYSTEMD" == "yes" ]] && echo ON || echo OFF )")
  opts+=("INC_CRON" "Include cron configs (/etc/cron*, /var/spool/cron)" "$( [[ "$INC_CRON" == "yes" ]] && echo ON || echo OFF )")
  opts+=("INC_NETPLAN" "Include netplan (/etc/netplan) [auto]" "$( [[ "$INC_NETPLAN" != "no" ]] && echo ON || echo OFF )")
  opts+=("INC_UFW" "Include UFW (/etc/ufw) [auto]" "$( [[ "$INC_UFW" != "no" ]] && echo ON || echo OFF )")
  opts+=("INC_VARWWW" "Include /var/www [auto]" "$( [[ "$INC_VARWWW" != "no" ]] && echo ON || echo OFF )")
  opts+=("INC_HOME" "Include /home" "$( [[ "$INC_HOME" == "yes" ]] && echo ON || echo OFF )")
  opts+=("INC_ROOT_HOME" "Include /root" "$( [[ "$INC_ROOT_HOME" == "yes" ]] && echo ON || echo OFF )")
  opts+=("INC_DOCKER_META" "Include Docker meta (/etc/docker) [auto]" "$( [[ "$INC_DOCKER_META" != "no" ]] && echo ON || echo OFF )")
  opts+=("INC_DOCKER_DATA" "Include Docker data (/var/lib/docker) [OFF default]" "$( [[ "$INC_DOCKER_DATA" == "yes" ]] && echo ON || echo OFF )")

  local selected
  selected="$(ui_checklist "Backup Contents" "Select what to include:" "${opts[@]}")" || true

  # Normalize: set everything OFF, then turn ON the selected ones
  INC_ETC="no"; INC_SSH="no"; INC_NGINX="no"; INC_APACHE="no"; INC_LETSENCRYPT="no"
  INC_SYSTEMD="no"; INC_CRON="no"; INC_NETPLAN="no"; INC_UFW="no"; INC_VARWWW="no"
  INC_HOME="no"; INC_ROOT_HOME="no"; INC_DOCKER_META="no"; INC_DOCKER_DATA="no"

  # whiptail returns quoted items like "INC_ETC" "INC_HOME"
  selected="${selected//\"/}"
  for key in $selected; do
    case "$key" in
      INC_ETC) INC_ETC="yes" ;;
      INC_SSH) INC_SSH="yes" ;;
      INC_NGINX) INC_NGINX="auto" ;;
      INC_APACHE) INC_APACHE="auto" ;;
      INC_LETSENCRYPT) INC_LETSENCRYPT="auto" ;;
      INC_SYSTEMD) INC_SYSTEMD="yes" ;;
      INC_CRON) INC_CRON="yes" ;;
      INC_NETPLAN) INC_NETPLAN="auto" ;;
      INC_UFW) INC_UFW="auto" ;;
      INC_VARWWW) INC_VARWWW="auto" ;;
      INC_HOME) INC_HOME="yes" ;;
      INC_ROOT_HOME) INC_ROOT_HOME="yes" ;;
      INC_DOCKER_META) INC_DOCKER_META="auto" ;;
      INC_DOCKER_DATA) INC_DOCKER_DATA="yes" ;;
    esac
  done

  if ui_yesno "Include private keys and sensitive material in backup?\n\nDefault is NO (safer).\nChoose YES only if you truly want it." "no"; then
    INCLUDE_PRIVATE_KEYS="yes"
  else
    INCLUDE_PRIVATE_KEYS="no"
  fi

  local extra
  extra="$(ui_input "Extra rsync excludes? (space-separated patterns, optional)" "")"
  if [[ -n "${extra// }" ]]; then
    local -a parts=()
    read -ra parts <<<"$extra"
    EXTRA_EXCLUDES=("${parts[@]}")
  fi

  save_config
  ui_msg "Saved.\n\nDestination: $DEST_BASE\nRetention: $RETENTION_COUNT\nMin free space: $MIN_FREE_GB GB"
}

install_systemd_timer() {
  local svc="/etc/systemd/system/server-backup-wizard.service"
  local timer="/etc/systemd/system/server-backup-wizard.timer"

  cat >"$svc" <<EOF
[Unit]
Description=Server Backup Wizard (rsync + archive)
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/server-backup-wizard.sh --run
EOF

  cat >"$timer" <<EOF
[Unit]
Description=Nightly Server Backup Wizard

[Timer]
OnCalendar=*-*-* 03:15:00
Persistent=true

[Install]
WantedBy=timers.target
EOF

  install -m 0750 "$0" /usr/local/sbin/server-backup-wizard.sh

  systemctl daemon-reload
  systemctl enable --now server-backup-wizard.timer
  log "Installed systemd timer and service."
  ui_msg "Installed.\n\nRuns nightly at 03:15.\n\nCheck:\n  systemctl status server-backup-wizard.timer"
}

usage() {
  cat <<EOF
Usage:
  sudo $0            # interactive wizard
  sudo $0 --run      # run backup using saved config ($CONF_FILE)
EOF
}

main_menu() {
  while true; do
    local choice
    choice="$(ui_menu "Backup Wizard" "Choose:" \
      "CONFIG" "Configure options (destination, toggles, retention)" \
      "RUN"    "Run backup now (uses saved config)" \
      "TIMER"  "Install nightly systemd timer (03:15)" \
      "LOG"    "Show last 60 log lines" \
      "EXIT"   "Quit")" || true

    case "$choice" in
      CONFIG)
        configure
        ;;
      RUN)
        load_config
        run_backup
        ;;
      TIMER)
        load_config
        install_systemd_timer
        ;;
      LOG)
        if [[ -f "$LOG_FILE" ]]; then
          if [[ "$USE_WHIPTAIL" == "yes" ]]; then
            local tmplog
            tmplog="$(mktemp)"
            tail -n 60 "$LOG_FILE" > "$tmplog"
            whiptail --title "Last log lines" --textbox "$tmplog" 22 90 || true
            rm -f "$tmplog"
          else
            tail -n 60 "$LOG_FILE"
            read -r -p "Press Enter..."
          fi
        else
          ui_msg "No log file yet: $LOG_FILE"
        fi
        ;;
      EXIT|"")
        break
        ;;
    esac
  done
}

# ---------- entry ----------
need_root

if [[ "${1:-}" == "--run" ]]; then
  load_config
  run_backup
  exit 0
elif [[ "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

# If whiptail missing, suggest install (but still works)
if [[ "$USE_WHIPTAIL" != "yes" ]]; then
  log "whiptail not found; using plain prompts."
fi

main_menu

