#!/usr/bin/env bash
set -euo pipefail

MODE="backup-restore"
WORK_DIR=""
KEEP_WORK_DIR="false"
RESTORE_DATASOURCES="false"
DRY_RUN="false"
TEMP_WORK_DIR=""

SOURCE_SUBSCRIPTION=""
SOURCE_RESOURCE_GROUP=""
SOURCE_GRAFANA=""
TARGET_SUBSCRIPTION=""
TARGET_RESOURCE_GROUP=""
TARGET_GRAFANA=""

INCLUDE_FOLDERS=()
EXCLUDE_FOLDERS=()

usage() {
  cat <<'EOF'
Sync Azure Managed Grafana dashboards from one instance to another using Azure CLI.

The script can either:
  - export dashboards from a source Grafana and restore them into a target Grafana
  - directly sync dashboards between two Grafana instances with the preview sync command

Usage:
  sync-grafana-dashboards.sh \
    --source-rg <resource-group> \
    --source-grafana <grafana-name> \
    --target-rg <resource-group> \
    --target-grafana <grafana-name> \
    [--source-subscription <subscription-id-or-name>] \
    [--target-subscription <subscription-id-or-name>] \
    [--mode backup-restore|direct-sync] \
    [--include-folder <folder-title>]... \
    [--exclude-folder <folder-title>]... \
    [--restore-datasources] \
    [--dry-run] \
    [--work-dir <path>] \
    [--keep-work-dir]

Required arguments:
  --source-rg               Resource group that contains the source Managed Grafana.
  --source-grafana          Name of the source Managed Grafana instance.
  --target-rg               Resource group that contains the target Managed Grafana.
  --target-grafana          Name of the target Managed Grafana instance.

Optional arguments:
  --source-subscription     Subscription ID or name for the source Grafana.
  --target-subscription     Subscription ID or name for the target Grafana.
  --mode                    Sync mode: backup-restore or direct-sync.
  --include-folder          Folder title to include. Repeat to include multiple folders.
  --exclude-folder          Folder title to exclude. Repeat to exclude multiple folders.
  --restore-datasources     Restore datasources as well as dashboards and folders.
  --dry-run                 Preview direct-sync actions without applying them.
  --work-dir                Directory for temporary backup files.
  --keep-work-dir           Keep the working directory instead of cleaning it up.
  -h, --help                Show this help text.

Modes:
  backup-restore  Uses GA az grafana backup/restore commands. This is the default.
  direct-sync     Uses preview az grafana dashboard sync between source and target resource IDs.

Notes:
  - Requires Azure CLI and the amg extension.
  - In backup-restore mode, datasources are backed up so dashboard references can be remapped.
  - In direct-sync mode, provisioned dashboards are skipped by Azure CLI because they are read-only.
  - --dry-run is only supported with --mode direct-sync.

Examples:
  ./sync-grafana-dashboards.sh \
    --source-subscription 00000000-0000-0000-0000-000000000000 \
    --source-rg rg-monitor-src \
    --source-grafana amg-src \
    --target-subscription 11111111-1111-1111-1111-111111111111 \
    --target-rg rg-monitor-dst \
    --target-grafana amg-dst

  ./sync-grafana-dashboards.sh \
    --source-rg rg-monitor-src \
    --source-grafana amg-src \
    --target-rg rg-monitor-dst \
    --target-grafana amg-dst \
    --mode direct-sync \
    --include-folder "Platform" \
    --dry-run
EOF
}

fail() {
  echo "Error: $*" >&2
  exit 1
}

log() {
  echo "==> $*"
}

print_command() {
  printf '>>'
  for arg in "$@"; do
    printf ' %q' "$arg"
  done
  printf '\n'
}

run_command() {
  print_command "$@"
  "$@"
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || fail "$1 was not found in PATH."
}

create_temp_dir() {
  if [[ -n "$WORK_DIR" ]]; then
    mkdir -p "$WORK_DIR"
    echo "$WORK_DIR"
    return
  fi

  local temp_dir
  if temp_dir="$(mktemp -d 2>/dev/null)"; then
    echo "$temp_dir"
    return
  fi

  temp_dir="$(mktemp -d -t grafana-sync)"
  echo "$temp_dir"
}

cleanup_dir() {
  local path="$1"
  if [[ -z "$path" ]]; then
    return
  fi

  if [[ "$KEEP_WORK_DIR" == "true" ]]; then
    log "Leaving work directory in place: $path"
    return
  fi

  rm -rf "$path"
}

az_logged_in() {
  az account show >/dev/null 2>&1
}

get_grafana_id() {
  local subscription="$1"
  local resource_group="$2"
  local grafana_name="$3"
  local -a cmd

  cmd=(az grafana show --resource-group "$resource_group" --name "$grafana_name" --query id --output tsv)
  if [[ -n "$subscription" ]]; then
    cmd+=(--subscription "$subscription")
  fi

  "${cmd[@]}"
}

parse_args() {
  if [[ $# -eq 0 ]]; then
    usage
    exit 0
  fi

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --source-subscription)
        [[ $# -ge 2 ]] || fail "Missing value for $1"
        SOURCE_SUBSCRIPTION="$2"
        shift 2
        ;;
      --source-rg)
        [[ $# -ge 2 ]] || fail "Missing value for $1"
        SOURCE_RESOURCE_GROUP="$2"
        shift 2
        ;;
      --source-grafana)
        [[ $# -ge 2 ]] || fail "Missing value for $1"
        SOURCE_GRAFANA="$2"
        shift 2
        ;;
      --target-subscription)
        [[ $# -ge 2 ]] || fail "Missing value for $1"
        TARGET_SUBSCRIPTION="$2"
        shift 2
        ;;
      --target-rg)
        [[ $# -ge 2 ]] || fail "Missing value for $1"
        TARGET_RESOURCE_GROUP="$2"
        shift 2
        ;;
      --target-grafana)
        [[ $# -ge 2 ]] || fail "Missing value for $1"
        TARGET_GRAFANA="$2"
        shift 2
        ;;
      --mode)
        [[ $# -ge 2 ]] || fail "Missing value for $1"
        MODE="$2"
        shift 2
        ;;
      --include-folder)
        [[ $# -ge 2 ]] || fail "Missing value for $1"
        INCLUDE_FOLDERS+=("$2")
        shift 2
        ;;
      --exclude-folder)
        [[ $# -ge 2 ]] || fail "Missing value for $1"
        EXCLUDE_FOLDERS+=("$2")
        shift 2
        ;;
      --restore-datasources)
        RESTORE_DATASOURCES="true"
        shift
        ;;
      --dry-run)
        DRY_RUN="true"
        shift
        ;;
      --work-dir)
        [[ $# -ge 2 ]] || fail "Missing value for $1"
        WORK_DIR="$2"
        shift 2
        ;;
      --keep-work-dir)
        KEEP_WORK_DIR="true"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        fail "Unknown argument: $1"
        ;;
    esac
  done
}

validate_args() {
  [[ -n "$SOURCE_RESOURCE_GROUP" ]] || fail "--source-rg is required"
  [[ -n "$SOURCE_GRAFANA" ]] || fail "--source-grafana is required"
  [[ -n "$TARGET_RESOURCE_GROUP" ]] || fail "--target-rg is required"
  [[ -n "$TARGET_GRAFANA" ]] || fail "--target-grafana is required"

  case "$MODE" in
    backup-restore|direct-sync)
      ;;
    *)
      fail "--mode must be backup-restore or direct-sync"
      ;;
  esac

  if [[ "$DRY_RUN" == "true" && "$MODE" != "direct-sync" ]]; then
    fail "--dry-run is only supported with --mode direct-sync"
  fi
}

ensure_prereqs() {
  require_command az

  az_logged_in || fail "Azure CLI is not logged in. Run 'az login' first."

  run_command az extension add --name amg --upgrade --only-show-errors --output none
}

run_backup_restore() {
  local work_dir="$1"
  local backup_dir="$work_dir/backup"
  local archive
  local found_archive="false"

  mkdir -p "$backup_dir"

  local -a backup_cmd
  backup_cmd=(
    az grafana backup
    --resource-group "$SOURCE_RESOURCE_GROUP"
    --name "$SOURCE_GRAFANA"
    --directory "$backup_dir"
    --components datasources dashboards folders
  )

  if [[ -n "$SOURCE_SUBSCRIPTION" ]]; then
    backup_cmd+=(--subscription "$SOURCE_SUBSCRIPTION")
  fi

  if [[ ${#INCLUDE_FOLDERS[@]} -gt 0 ]]; then
    backup_cmd+=(--folders-to-include)
    for folder in "${INCLUDE_FOLDERS[@]}"; do
      backup_cmd+=("$folder")
    done
  fi

  if [[ ${#EXCLUDE_FOLDERS[@]} -gt 0 ]]; then
    backup_cmd+=(--folders-to-exclude)
    for folder in "${EXCLUDE_FOLDERS[@]}"; do
      backup_cmd+=("$folder")
    done
  fi

  log "Backing up dashboards from the source Grafana instance"
  run_command "${backup_cmd[@]}"

  log "Restoring dashboards into the target Grafana instance"
  while IFS= read -r archive; do
    [[ -n "$archive" ]] || continue
    found_archive="true"

    local -a restore_cmd
    restore_cmd=(
      az grafana restore
      --resource-group "$TARGET_RESOURCE_GROUP"
      --name "$TARGET_GRAFANA"
      --archive-file "$archive"
    )

    if [[ "$RESTORE_DATASOURCES" == "true" ]]; then
      restore_cmd+=(--components datasources dashboards folders)
    else
      restore_cmd+=(--components dashboards folders --remap-data-sources true)
    fi

    if [[ -n "$TARGET_SUBSCRIPTION" ]]; then
      restore_cmd+=(--subscription "$TARGET_SUBSCRIPTION")
    fi

    run_command "${restore_cmd[@]}"
  done < <(find "$backup_dir" -type f -name '*.tar.gz' | sort)

  [[ "$found_archive" == "true" ]] || fail "No backup archives were created under $backup_dir"
}

run_direct_sync() {
  local source_id
  local target_id
  local -a sync_cmd

  log "Resolving source and target Grafana resource IDs"
  source_id="$(get_grafana_id "$SOURCE_SUBSCRIPTION" "$SOURCE_RESOURCE_GROUP" "$SOURCE_GRAFANA")"
  target_id="$(get_grafana_id "$TARGET_SUBSCRIPTION" "$TARGET_RESOURCE_GROUP" "$TARGET_GRAFANA")"

  sync_cmd=(
    az grafana dashboard sync
    --source "$source_id"
    --destination "$target_id"
  )

  if [[ ${#INCLUDE_FOLDERS[@]} -gt 0 ]]; then
    sync_cmd+=(--folders-to-include)
    for folder in "${INCLUDE_FOLDERS[@]}"; do
      sync_cmd+=("$folder")
    done
  fi

  if [[ ${#EXCLUDE_FOLDERS[@]} -gt 0 ]]; then
    sync_cmd+=(--folders-to-exclude)
    for folder in "${EXCLUDE_FOLDERS[@]}"; do
      sync_cmd+=("$folder")
    done
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    sync_cmd+=(--dry-run true)
  fi

  log "Syncing dashboards directly between Grafana instances"
  run_command "${sync_cmd[@]}"
}

main() {
  parse_args "$@"
  validate_args
  ensure_prereqs

  trap 'cleanup_dir "$TEMP_WORK_DIR"' EXIT

  if [[ "$MODE" == "direct-sync" ]]; then
    run_direct_sync
  else
    TEMP_WORK_DIR="$(create_temp_dir)"
    run_backup_restore "$TEMP_WORK_DIR"
  fi

  log "Dashboard sync completed successfully"
}

main "$@"
