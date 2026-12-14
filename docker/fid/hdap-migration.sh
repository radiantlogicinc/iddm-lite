#!/usr/bin/env bash

# Exports the HDAP data with the v8 tools before the v9 updater runs, and checks afterwards that
# every store was converted and loaded. Commands: export, pending, mark, verify.

set -euo pipefail

# HDAP_VDS_HOME only exists so the commands can be driven against a throwaway directory
VDS_HOME="${HDAP_VDS_HOME:-/opt/radiantone/vds}"
MIGRATION_DIR="$VDS_HOME/hdap-migration"
EXPORT_ZIP="$MIGRATION_DIR/java-21-export.zip"
EXPORTED_STORES="$MIGRATION_DIR/exported-stores"
DATA_DIR="$VDS_HOME/vds_server/data"
CLOUD_PROPERTIES="$VDS_HOME/vds_server/conf/cloud.properties"
EVENTS_LOG="$VDS_HOME/vds_server/logs/vds_events.log"
EVENTS_OFFSET="$MIGRATION_DIR/events-offset"
LOAD_WAIT_ATTEMPTS=30
# HDAP_LOAD_WAIT_INTERVAL only exists so verify can be driven without waiting
LOAD_WAIT_INTERVAL="${HDAP_LOAD_WAIT_INTERVAL:-10}"
LOAD_LOG_EVERY=6

# Writes a prefixed message to stdout
log() {
  local message
  message="$1"
  echo "[hdap-migration] $message"
}

# Writes a prefixed message to stderr
log_error() {
  local message
  message="$1"
  echo "[hdap-migration] ERROR: $message" >&2
}

# Prints the installed version the way the base image's run.sh reads it
read_installed_version() {
  local output
  output="$("$VDS_HOME/bin/advanced/swissknife.sh" com.rli.tools.ShowVersion)" || return 1
  printf '%s\n' "$output" | grep Build-Id | sed -nre 's/^[^0-9]*(([0-9]+\.)*[0-9]+).*/\1/p' | head -n 1 || true
}

# Writes every non-empty store folder name from the volume to the exported-stores file
record_stores() {
  local store_dir
  local name
  : > "$EXPORTED_STORES"
  for store_dir in "$DATA_DIR"/*/; do
    [ -d "$store_dir" ] || continue
    name="$(basename "$store_dir")"
    if [ -d "$store_dir$name" ] && [ -n "$(find "$store_dir$name" -mindepth 1 -print -quit)" ]; then
      echo "$name" >> "$EXPORTED_STORES"
    fi
  done
  log "Recorded $(wc -l < "$EXPORTED_STORES" | tr -d ' ') stores in $EXPORTED_STORES"
}

# Exports the HDAP data when a v9 image starts on a v8 install from 8.5.0, and fails on a source below 8.5.0 or a
# failed export
do_export() {
  local target_major
  local installed_version
  local major
  local minor

  if [ ! -f "$CLOUD_PROPERTIES" ]; then
    log "No existing install, nothing to export"
    return 0
  fi

  target_major="${FID_VERSION:-}"
  target_major="${target_major%%.*}"
  if ! [[ "$target_major" =~ ^[0-9]+$ ]] || [ "$target_major" -lt 9 ]; then
    log "Target version is not 9 or later, nothing to export"
    return 0
  fi

  installed_version="$(read_installed_version)" || installed_version=""
  if ! [[ "$installed_version" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
    log_error "Could not read the installed version"
    return 1
  fi
  log "Installed version $installed_version, target version $FID_VERSION"

  major="${installed_version%%.*}"
  minor="$(echo "$installed_version" | cut -d. -f2)"
  minor="${minor:-0}"

  if [ "$major" -ge 9 ]; then
    log "Installed version is already v9, nothing to export"
    return 0
  fi
  if [ "$major" -lt 8 ] || { [ "$major" -eq 8 ] && [ "$minor" -lt 5 ]; }; then
    log_error "Installed version $installed_version is below 8.5.0, upgrade to 8.5.0 or later before moving to v9"
    return 1
  fi

  log "Exporting HDAP data from $installed_version"
  mkdir -p "$MIGRATION_DIR"
  rm -f "$EXPORT_ZIP" "$EXPORTED_STORES"
  record_stores

  if ! "$VDS_HOME/bin/advanced/migrate.sh" export "$EXPORT_ZIP" rli.migration.hdap.all; then
    log_error "migrate.sh export failed"
    return 1
  fi
  if [ ! -s "$EXPORT_ZIP" ]; then
    log_error "Export zip $EXPORT_ZIP is missing or empty"
    return 1
  fi
  log "Export complete"
}

# Succeeds when an import is waiting for the v9 updater
do_pending() {
  [ -f "$EXPORT_ZIP" ]
}

# Prints the byte size of the event log, or 0 when there is none
events_log_size() {
  if [ -f "$EVENTS_LOG" ]; then
    wc -c < "$EVENTS_LOG" | tr -d ' '
  else
    echo 0
  fi
}

# Records the size of the event log, so verify only reads what this start logs. Never fails.
do_mark() {
  local size
  size="$(events_log_size)"
  mkdir -p "$MIGRATION_DIR"
  echo "$size" > "$EVENTS_OFFSET"
  log "Marked the event log at byte $size"
}

# Prints the event log lines written since mark, or the whole log when the offset is unknown or the log rolled over
read_new_events() {
  local offset
  local size
  [ -f "$EVENTS_LOG" ] || return 0
  offset=""
  [ ! -f "$EVENTS_OFFSET" ] || offset="$(tr -d '[:space:]' < "$EVENTS_OFFSET")"
  size="$(events_log_size)"
  if ! [[ "$offset" =~ ^[0-9]+$ ]] || [ "$size" -lt "$offset" ]; then
    offset=0
  fi
  tail -c +"$((offset + 1))" "$EVENTS_LOG"
}

# Prints the loaded lines among the event log lines written since mark
read_loaded_events() {
  read_new_events | grep -F '] Loaded with ' || true
}

# Prints the last loaded line of a store among the given loaded lines
find_loaded_line() {
  local loaded_events
  local name
  loaded_events="$1"
  name="$2"
  printf '%s\n' "$loaded_events" | grep -F "[$name - FS" | tail -n 1 || true
}

# Prints the recorded stores with no line among the given loaded lines, each followed by a space
list_unloaded_stores() {
  local loaded_events
  local name
  loaded_events="$1"
  while IFS= read -r name || [ -n "$name" ]; do
    [ -n "$name" ] || continue
    if [ -z "$(find_loaded_line "$loaded_events" "$name")" ]; then
      printf '%s ' "$name"
    fi
  done < "$EXPORTED_STORES"
}

# Waits for every recorded store to show a loaded line in the event log, and fails when some never do
wait_for_loaded_stores() {
  local attempt
  local loaded_events
  local unloaded
  local name
  local docs
  for ((attempt=1; attempt<=LOAD_WAIT_ATTEMPTS; attempt++)); do
    loaded_events="$(read_loaded_events)"
    unloaded="$(list_unloaded_stores "$loaded_events")"
    [ -n "$unloaded" ] || break
    if [ $((attempt % LOAD_LOG_EVERY)) -eq 0 ]; then
      log "VERIFY still waiting for stores to load: $unloaded"
    fi
    if [ "$attempt" -lt "$LOAD_WAIT_ATTEMPTS" ]; then
      sleep "$LOAD_WAIT_INTERVAL"
    fi
  done

  if [ -n "$unloaded" ]; then
    log_error "VERIFY stores never loaded: $unloaded"
    return 1
  fi

  while IFS= read -r name || [ -n "$name" ]; do
    [ -n "$name" ] || continue
    docs="$(find_loaded_line "$loaded_events" "$name" | sed -nre 's/.*Loaded with ([0-9]+) docs.*/\1/p')"
    log "VERIFY $name = ${docs:-unknown} docs"
  done < "$EXPORTED_STORES"
}

# Fails when any recorded store was not converted to the v9 index format or never loaded by FID, and forgets the stores
# once all passed
do_verify() {
  local name
  local store_path
  local converted
  local unconverted
  local missing
  converted=()
  unconverted=()
  missing=()

  if [ ! -f "$EXPORTED_STORES" ]; then
    log "VERIFY no exported stores recorded, nothing to verify"
    return 0
  fi
  if [ -f "$EXPORT_ZIP" ]; then
    log_error "VERIFY export zip is still present, the import did not finish"
    return 1
  fi

  while IFS= read -r name || [ -n "$name" ]; do
    [ -n "$name" ] || continue
    store_path="$DATA_DIR/$name/$name"
    if [ ! -d "$store_path" ]; then
      missing+=("$name")
    elif [ -z "$(find "$store_path" -maxdepth 1 -name 'segments_*' -print -quit)" ] \
      || [ -n "$(find "$store_path" -maxdepth 1 \( -name '*_Lucene50_*' -o -name '*_Lucene54_*' \) -print -quit)" ]; then
      unconverted+=("$name")
    else
      converted+=("$name")
    fi
  done < "$EXPORTED_STORES"

  log "VERIFY converted=${#converted[@]} unconverted=${#unconverted[@]} missing=${#missing[@]}"
  if [ "${#unconverted[@]}" -gt 0 ] || [ "${#missing[@]}" -gt 0 ]; then
    [ "${#unconverted[@]}" -eq 0 ] || log_error "VERIFY unconverted stores: ${unconverted[*]}"
    [ "${#missing[@]}" -eq 0 ] || log_error "VERIFY missing stores: ${missing[*]}"
    return 1
  fi

  wait_for_loaded_stores || return 1

  rm -f "$EXPORTED_STORES" "$EVENTS_OFFSET"
}

execute() {
  local command
  command="${1:-}"
  case "$command" in
    export) do_export ;;
    pending) do_pending ;;
    mark) do_mark ;;
    verify) do_verify ;;
    *)
      echo "Usage: $0 export|pending|mark|verify" >&2
      exit 2
      ;;
  esac
}

execute "$@"
