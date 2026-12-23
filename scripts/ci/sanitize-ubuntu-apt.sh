#!/usr/bin/env bash
# Deterministic Ubuntu APT source sanitizer and exponential-backoff retry helper
# for GitHub Actions runners (Ubuntu 22.04 .list and Ubuntu 24.04 DEB822 .sources
# including mirror+file: mirror lists).
#
# Can be executed directly:
#   sudo bash scripts/ci/sanitize-ubuntu-apt.sh [--sources-dir DIR] [--mirror-root DIR] [--dry-run] [--run-update]
# Or sourced for apt_retry:
#   source scripts/ci/sanitize-ubuntu-apt.sh && apt_retry sudo apt-get update

apt_retry() {
  if [[ $# -eq 0 ]]; then
    echo "[apt-retry ERROR] missing command" >&2
    return 2
  fi
  local max_attempts="${MA_APT_MAX_ATTEMPTS:-4}"
  local base_delay="${MA_APT_BASE_DELAY_SEC:-2}"
  local max_delay="${MA_APT_MAX_DELAY_SEC:-30}"
  local sleep_cmd="${MA_APT_SLEEP_CMD:-sleep}"

  if ! [[ "$max_attempts" =~ ^[0-9]+$ ]] || [[ "$max_attempts" -lt 1 ]]; then
    max_attempts=4
  fi
  if ! [[ "$base_delay" =~ ^[0-9]+$ ]]; then
    base_delay=2
  fi
  if ! [[ "$max_delay" =~ ^[0-9]+$ ]]; then
    max_delay=30
  fi

  local attempt=1
  local delay="$base_delay"
  local rc=0

  while true; do
    if "$@"; then
      return 0
    else
      rc=$?
    fi
    if [[ "$attempt" -ge "$max_attempts" ]]; then
      echo "[apt-retry] failed after ${attempt}/${max_attempts} attempt(s) (rc=${rc}): $*" >&2
      return "$rc"
    fi
    echo "[apt-retry] attempt ${attempt}/${max_attempts} failed (rc=${rc}); retrying in ${delay}s..." >&2
    if [[ "$delay" -gt 0 ]]; then
      "$sleep_cmd" "$delay"
    fi
    attempt=$((attempt + 1))
    delay=$((delay * 2))
    if [[ "$delay" -gt "$max_delay" ]]; then
      delay="$max_delay"
    fi
  done
}

_ma_apt_extract_host() {
  local uri="$1"
  local rest="${uri#*://}"
  if [[ "$rest" == "$uri" ]]; then
    return 1
  fi
  local authority="${rest%%/*}"
  authority="${authority%%\?*}"
  authority="${authority%%\#*}"
  authority="${authority##*@}"
  local host="${authority%%:*}"
  host="${host,,}"
  if [[ -z "$host" ]]; then
    return 1
  fi
  printf '%s\n' "$host"
}

_ma_apt_is_official_host() {
  local host="$1"
  case "$host" in
    ubuntu.com|*.ubuntu.com|canonical.com|*.canonical.com)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

_ma_apt_uri_is_trusted() {
  local uri="$1"
  local keep_regex="${MA_APT_KEEP_REGEX:-}"
  if [[ -n "$keep_regex" ]] && [[ "$uri" =~ $keep_regex ]]; then
    return 0
  fi
  local host=""
  host="$(_ma_apt_extract_host "$uri")" || return 1
  _ma_apt_is_official_host "$host"
}

_ma_apt_expand_mirror_file() {
  local mirror_uri="$1"
  local mirror_root="$2"
  local rel="${mirror_uri#mirror+file:}"
  while [[ "$rel" == //* ]]; do
    rel="${rel#/}"
  done
  if [[ "$rel" != /* ]]; then
    rel="/${rel}"
  fi
  local resolved="${mirror_root%/}${rel}"
  if [[ ! -f "$resolved" || ! -r "$resolved" ]]; then
    return 1
  fi

  local found=0
  local line=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" ]] && continue
    local url=""
    read -r url _rest <<< "$line"
    if [[ -n "$url" ]]; then
      printf '%s\n' "$url"
      found=1
    fi
  done < "$resolved"

  [[ "$found" -eq 1 ]]
}

_ma_apt_extract_list_uris() {
  local file="$1"
  local line=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" ]] && continue
    if [[ "$line" =~ ^deb(-src)?[[:space:]]+(.*)$ ]]; then
      local rest="${BASH_REMATCH[2]}"
      # Strip optional [arch=... signed-by=...] options block(s)
      while [[ "$rest" =~ ^\[[^]]*\][[:space:]]+(.*)$ ]]; do
        rest="${BASH_REMATCH[1]}"
      done
      local uri=""
      read -r uri _tail <<< "$rest"
      if [[ -n "$uri" ]]; then
        printf '%s\n' "$uri"
      fi
    fi
  done < "$file"
}

_ma_apt_extract_sources_uris() {
  local file="$1"
  local in_uris=0
  local line=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    if [[ "$line" =~ ^[[:space:]]*[Uu][Rr][Ii][Ss]:[[:space:]]*(.*)$ ]]; then
      in_uris=1
      local val="${BASH_REMATCH[1]}"
      local tok=""
      for tok in $val; do
        printf '%s\n' "$tok"
      done
    elif [[ "$in_uris" -eq 1 && "$line" =~ ^[[:space:]]+([^[:space:]].*)$ ]]; then
      local cont="${BASH_REMATCH[1]}"
      local tok=""
      for tok in $cont; do
        printf '%s\n' "$tok"
      done
    else
      in_uris=0
    fi
  done < "$file"
}

_ma_apt_should_keep_file() {
  local file="$1"
  local mirror_root="$2"
  local base=""
  base="$(basename "$file")"
  local keep_regex="${MA_APT_KEEP_REGEX:-}"

  if [[ -n "$keep_regex" ]] && [[ "$base" =~ $keep_regex ]]; then
    return 0
  fi

  local raw_uris=()
  local u=""
  if [[ "$file" == *.sources ]]; then
    while IFS= read -r u; do
      [[ -n "$u" ]] && raw_uris+=("$u")
    done < <(_ma_apt_extract_sources_uris "$file")
  else
    while IFS= read -r u; do
      [[ -n "$u" ]] && raw_uris+=("$u")
    done < <(_ma_apt_extract_list_uris "$file")
  fi

  if [[ "${#raw_uris[@]}" -eq 0 ]]; then
    return 1
  fi

  local resolved_count=0
  local raw=""
  for raw in "${raw_uris[@]}"; do
    if [[ "$raw" == mirror+file:* ]]; then
      if [[ -n "$keep_regex" ]] && [[ "$raw" =~ $keep_regex ]]; then
        resolved_count=$((resolved_count + 1))
        continue
      fi
      local mirror_urls=()
      local mu=""
      if ! mapfile -t mirror_urls < <(_ma_apt_expand_mirror_file "$raw" "$mirror_root"); then
        return 1
      fi
      if [[ "${#mirror_urls[@]}" -eq 0 ]]; then
        return 1
      fi
      for mu in "${mirror_urls[@]}"; do
        [[ -z "$mu" ]] && continue
        if ! _ma_apt_uri_is_trusted "$mu"; then
          return 1
        fi
        resolved_count=$((resolved_count + 1))
      done
    else
      if ! _ma_apt_uri_is_trusted "$raw"; then
        return 1
      fi
      resolved_count=$((resolved_count + 1))
    fi
  done

  [[ "$resolved_count" -gt 0 ]]
}

_ma_apt_usage() {
  cat <<'EOF'
Usage: sanitize-ubuntu-apt.sh [options]
  --sources-dir <dir>  APT sources.list.d directory (default: /etc/apt/sources.list.d)
  --mirror-root <dir>  Root prefix for resolving mirror+file: paths (default: "")
  --dry-run            Log files that would be removed without deleting them
  --run-update         Run apt_retry apt-get update after sanitizing sources
  -h, --help           Show this help message

Environment:
  MA_APT_KEEP_REGEX      Optional ERE regex of filenames/URIs to preserve
  MA_APT_MAX_ATTEMPTS    Max retry attempts for apt_retry (default: 4)
  MA_APT_BASE_DELAY_SEC  Initial backoff delay in seconds (default: 2)
  MA_APT_MAX_DELAY_SEC   Max backoff delay in seconds (default: 30)
EOF
}

sanitize_ubuntu_apt_sources() {
  local sources_dir="/etc/apt/sources.list.d"
  local mirror_root=""
  local dry_run=0
  local run_update=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --sources-dir)
        [[ $# -ge 2 ]] || { echo "[sanitize-apt ERROR] --sources-dir requires a value" >&2; return 2; }
        sources_dir="$2"
        shift 2
        ;;
      --mirror-root)
        [[ $# -ge 2 ]] || { echo "[sanitize-apt ERROR] --mirror-root requires a value" >&2; return 2; }
        mirror_root="$2"
        shift 2
        ;;
      --dry-run)
        dry_run=1
        shift
        ;;
      --run-update)
        run_update=1
        shift
        ;;
      -h|--help)
        _ma_apt_usage
        return 0
        ;;
      *)
        echo "[sanitize-apt ERROR] Unknown option: $1" >&2
        _ma_apt_usage >&2
        return 2
        ;;
    esac
  done

  if [[ ! -d "$sources_dir" ]]; then
    echo "[sanitize-apt] sources directory not found (${sources_dir}); nothing to sanitize."
  else
    local kept=0
    local removed=0
    local entry=""
    local nullglob_was_set=0
    shopt -q nullglob && nullglob_was_set=1
    shopt -s nullglob

    for entry in "${sources_dir}"/*.list "${sources_dir}"/*.sources; do
      [[ -f "$entry" ]] || continue
      if _ma_apt_should_keep_file "$entry" "$mirror_root"; then
        echo "[sanitize-apt] kept: ${entry}"
        kept=$((kept + 1))
      else
        if [[ "$dry_run" -eq 1 ]]; then
          echo "[sanitize-apt][dry-run] would remove: ${entry}"
        else
          rm -f -- "$entry"
          echo "[sanitize-apt] removed: ${entry}"
        fi
        removed=$((removed + 1))
      fi
    done

    if [[ "$nullglob_was_set" -eq 0 ]]; then
      shopt -u nullglob
    fi
    echo "[sanitize-apt] summary: kept=${kept} removed=${removed} dry_run=${dry_run}"
  fi

  if [[ "$run_update" -eq 1 ]]; then
    local apt_cmd="${MA_APT_GET_CMD:-apt-get}"
    if [[ "$dry_run" -eq 1 ]]; then
      echo "[sanitize-apt][dry-run] would run: apt_retry ${apt_cmd} update"
    else
      apt_retry "$apt_cmd" update
    fi
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  sanitize_ubuntu_apt_sources "$@"
fi
