#!/bin/sh

set -eu
umask 077

usage() {
  cat <<'EOF'
Usage:
  protected-dead-apps.sh scan ABSOLUTE_MANIFEST_PATH
  protected-dead-apps.sh verify ABSOLUTE_MANIFEST_PATH
  protected-dead-apps.sh delete ABSOLUTE_MANIFEST_PATH --confirm-dead-app-deletion

scan    Write protected .app bundles found inside dead Nix store paths.
verify  Revalidate every manifest entry without deleting anything.
delete  Revalidate and delete only manifest entries; must run as root.
EOF
}

if [ "${1-}" = "--help" ] || [ "${1-}" = "-h" ]; then
  usage
  exit 0
fi

if [ "$#" -lt 2 ]; then
  usage >&2
  exit 2
fi

action=$1
manifest=$2
confirmation=${3-}

case "$action" in
  scan | verify | delete) ;;
  *)
    usage >&2
    exit 2
    ;;
esac

case "$manifest" in
  /*) ;;
  *)
    echo "error: manifest path must be absolute" >&2
    exit 2
    ;;
esac

if [ "$(uname -s)" != "Darwin" ]; then
  echo "error: this tool supports macOS only" >&2
  exit 1
fi

find_nix_store() {
  command_path=$(command -v nix-store 2>/dev/null || true)
  if [ -n "$command_path" ]; then
    printf '%s\n' "$command_path"
    return
  fi

  for candidate in \
    /nix/var/nix/profiles/default/bin/nix-store \
    /run/current-system/sw/bin/nix-store; do
    if [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return
    fi
  done

  return 1
}

NIX_STORE=$(find_nix_store) || {
  echo "error: nix-store was not found" >&2
  exit 1
}

tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/nix-protected-apps.XXXXXX")
trap 'rm -rf "$tmp_dir"' EXIT HUP INT TERM
dead_file="$tmp_dir/dead"
notices_file="$tmp_dir/notices"

load_dead_paths() {
  "$NIX_STORE" --gc --print-dead 2>"$notices_file" | sort -u >"$dead_file"
}

has_protection_attribute() {
  app_path=$1
  /usr/bin/xattr -lr "$app_path" 2>/dev/null |
    grep -Eq 'com\.apple\.(macl|provenance)'
}

store_root_for_app() {
  app_path=$1
  relative=${app_path#/nix/store/}
  store_name=${relative%%/*}
  printf '/nix/store/%s\n' "$store_name"
}

validate_manifest() {
  if [ ! -f "$manifest" ] || [ -L "$manifest" ]; then
    echo "error: manifest must be a regular, non-symlink file: $manifest" >&2
    return 1
  fi

  duplicates_file="$tmp_dir/duplicates"
  sort "$manifest" | uniq -d >"$duplicates_file"
  if [ -s "$duplicates_file" ]; then
    echo "error: manifest contains duplicate entries" >&2
    sed 's/^/duplicate: /' "$duplicates_file" >&2
    return 1
  fi

  entries=0
  while IFS= read -r app_path || [ -n "$app_path" ]; do
    if [ -z "$app_path" ]; then
      echo "error: manifest contains an empty line" >&2
      return 1
    fi
    case "$app_path" in
      *'/../'* | *'/./'* | *'//'*)
        echo "error: manifest contains a non-canonical path: $app_path" >&2
        return 1
        ;;
      /nix/store/*/*.app) ;;
      *)
        echo "error: entry is not a Nix store app bundle: $app_path" >&2
        return 1
        ;;
    esac

    store_root=$(store_root_for_app "$app_path")
    store_name=${store_root#/nix/store/}
    if ! printf '%s\n' "$store_name" |
      grep -Eq '^[0-9a-df-np-sv-z]{32}-.+'; then
      echo "error: invalid Nix store root: $store_root" >&2
      return 1
    fi
    if ! grep -Fqx "$store_root" "$dead_file"; then
      echo "error: enclosing store path is no longer dead: $store_root" >&2
      return 1
    fi
    if [ ! -d "$app_path" ] || [ -L "$app_path" ]; then
      echo "error: app bundle is missing or is a symlink: $app_path" >&2
      return 1
    fi
    if ! has_protection_attribute "$app_path"; then
      echo "error: app no longer has a known macOS protection attribute: $app_path" >&2
      return 1
    fi
    entries=$((entries + 1))
  done <"$manifest"

  printf 'validated_entries=%s\n' "$entries"
}

scan_apps() {
  if [ ! -f "$manifest" ] || [ -L "$manifest" ]; then
    echo "error: scan manifest must be an existing regular, non-symlink file: $manifest" >&2
    exit 1
  fi
  if [ -s "$manifest" ]; then
    echo "error: refusing to overwrite non-empty manifest: $manifest" >&2
    exit 1
  fi
  manifest_owner=$(stat -f '%u' "$manifest")
  if [ "$manifest_owner" -ne "$(id -u)" ]; then
    echo "error: scan manifest must be owned by the current user: $manifest" >&2
    exit 1
  fi

  load_dead_paths
  apps_file="$tmp_dir/apps"
  candidates_file="$tmp_dir/candidates"

  : >"$apps_file"
  : >"$candidates_file"
  if [ -s "$dead_file" ]; then
    while IFS= read -r store_root || [ -n "$store_root" ]; do
      [ -d "$store_root" ] || continue
      case "$store_root" in
        *.app) printf '%s\n' "$store_root" >>"$apps_file" ;;
      esac
      if [ -d "$store_root/Applications" ]; then
        find "$store_root/Applications" -mindepth 1 -maxdepth 6 \
          -type d -name '*.app' -prune -print 2>/dev/null >>"$apps_file"
      fi
    done <"$dead_file"

    sort -u "$apps_file" >"$tmp_dir/apps-sorted"
    while IFS= read -r app_path || [ -n "$app_path" ]; do
      [ -n "$app_path" ] || continue
      if has_protection_attribute "$app_path"; then
        printf '%s\n' "$app_path" >>"$candidates_file"
      fi
    done <"$tmp_dir/apps-sorted"
  fi

  sort -u "$candidates_file" >"$manifest"
  chmod 600 "$manifest"
  printf 'manifest=%s\n' "$manifest"
  printf 'candidates=%s\n' "$(awk 'END { print NR + 0 }' "$manifest")"
  printf 'stale_root_metadata_pruned=%s\n' "$(grep -c 'removing stale' "$notices_file" || true)"
  sed 's/^/candidate: /' "$manifest"
}

case "$action" in
  scan)
    if [ "$#" -ne 2 ]; then
      usage >&2
      exit 2
    fi
    scan_apps
    ;;
  verify)
    if [ "$#" -ne 2 ]; then
      usage >&2
      exit 2
    fi
    load_dead_paths
    validate_manifest
    ;;
  delete)
    if [ "$#" -ne 3 ] || [ "$confirmation" != "--confirm-dead-app-deletion" ]; then
      echo "error: deletion requires --confirm-dead-app-deletion" >&2
      exit 2
    fi
    if [ "$(id -u)" -ne 0 ]; then
      echo "error: deletion must run as root after explicit user approval" >&2
      exit 1
    fi
    if [ ! -f "$manifest" ] || [ -L "$manifest" ]; then
      echo "error: manifest must be a regular, non-symlink file: $manifest" >&2
      exit 1
    fi
    manifest_snapshot="$tmp_dir/manifest-snapshot"
    cat "$manifest" >"$manifest_snapshot"
    manifest=$manifest_snapshot
    load_dead_paths
    validate_manifest

    deleted=0
    failed=0
    while IFS= read -r app_path || [ -n "$app_path" ]; do
      [ -n "$app_path" ] || continue
      if /bin/rm -rf "$app_path" && [ ! -e "$app_path" ]; then
        printf 'deleted: %s\n' "$app_path"
        deleted=$((deleted + 1))
      else
        printf 'failed: %s\n' "$app_path" >&2
        failed=$((failed + 1))
      fi
    done <"$manifest"
    printf 'deleted_entries=%s\n' "$deleted"
    printf 'failed_entries=%s\n' "$failed"
    [ "$failed" -eq 0 ]
    ;;
esac
