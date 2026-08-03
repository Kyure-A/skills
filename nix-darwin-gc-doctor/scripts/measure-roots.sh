#!/bin/sh

set -eu

usage() {
  cat <<'EOF'
Usage: measure-roots.sh

Estimate NAR bytes retained exclusively by old system generations and result
symlinks, relative to other persistent roots. Open-file roots are excluded.
EOF
}

if [ "${1-}" = "--help" ] || [ "${1-}" = "-h" ]; then
  usage
  exit 0
fi

if [ "$#" -ne 0 ]; then
  usage >&2
  exit 2
fi

if [ "$(uname -s)" != "Darwin" ]; then
  echo "error: this measurement supports macOS only" >&2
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

tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/nix-root-measure.XXXXXX")
trap 'rm -rf "$tmp_dir"' EXIT HUP INT TERM

roots_file="$tmp_dir/roots"
notices_file="$tmp_dir/notices"
"$NIX_STORE" --gc --print-roots >"$roots_file" 2>"$notices_file"

closure_for_targets() {
  targets_file=$1
  output_file=$2
  raw_file="$output_file.raw"
  : >"$raw_file"
  while IFS= read -r target || [ -n "$target" ]; do
    [ -n "$target" ] || continue
    "$NIX_STORE" --query --requisites "$target" >>"$raw_file"
  done <"$targets_file"
  sort -u "$raw_file" >"$output_file"
}

measure_group() {
  label=$1
  excluded_roots_file=$2
  group_targets_file="$tmp_dir/$label-targets"
  other_targets_file="$tmp_dir/$label-other-targets"
  group_closure_file="$tmp_dir/$label-closure"
  other_closure_file="$tmp_dir/$label-other-closure"
  unique_file="$tmp_dir/$label-unique"

  awk -F ' -> ' '
    FILENAME == ARGV[1] { excluded[$0]=1; next }
    excluded[$1] {
      target=$2
      sub(/^"/, "", target)
      sub(/"$/, "", target)
      if (target ~ /^\/nix\/store\//) print target
    }
  ' "$excluded_roots_file" "$roots_file" | sort -u >"$group_targets_file"

  awk -F ' -> ' '
    FILENAME == ARGV[1] { excluded[$0]=1; next }
    !excluded[$1] && $1 !~ /\{lsof\}/ {
      target=$2
      sub(/^"/, "", target)
      sub(/"$/, "", target)
      if (target ~ /^\/nix\/store\//) print target
    }
  ' "$excluded_roots_file" "$roots_file" | sort -u >"$other_targets_file"

  closure_for_targets "$group_targets_file" "$group_closure_file"
  closure_for_targets "$other_targets_file" "$other_closure_file"
  comm -23 "$group_closure_file" "$other_closure_file" >"$unique_file"

  root_count=$(awk 'END { print NR + 0 }' "$excluded_roots_file")
  unique_count=$(awk 'END { print NR + 0 }' "$unique_file")
  if [ -s "$unique_file" ]; then
    sizes_file="$tmp_dir/$label-sizes"
    xargs -n 200 "$NIX_STORE" --query --size <"$unique_file" >"$sizes_file"
    size_bytes=$(awk '{ total += $1 } END { printf "%.0f", total + 0 }' "$sizes_file")
  else
    size_bytes=0
  fi
  size_gib=$(awk -v bytes="$size_bytes" 'BEGIN { printf "%.2f", bytes / 1024 / 1024 / 1024 }')

  printf '[%s]\n' "$label"
  printf 'roots=%s\n' "$root_count"
  printf 'unique_paths=%s\n' "$unique_count"
  printf 'unique_nar_bytes=%s\n' "$size_bytes"
  printf 'unique_nar_gib=%s\n\n' "$size_gib"
}

old_system_roots="$tmp_dir/old-system-roots"
: >"$old_system_roots"
current_link=$(readlink /nix/var/nix/profiles/system 2>/dev/null || true)
find /nix/var/nix/profiles -maxdepth 1 -type l -name 'system-[0-9]*-link' -print 2>/dev/null |
  sort |
  while IFS= read -r generation; do
    if [ "$(basename "$generation")" != "$current_link" ]; then
      printf '"%s"\n' "$generation"
    fi
  done >"$old_system_roots"

result_roots="$tmp_dir/result-roots"
awk -F ' -> ' '$1 ~ /\/result"$/ { print $1 }' "$roots_file" | sort -u >"$result_roots"

echo 'NAR estimates exclude open-file roots and are not additive disk usage.'
printf 'stale_root_metadata_pruned=%s\n' "$(grep -c 'removing stale' "$notices_file" || true)"
echo
measure_group old-system-generations "$old_system_roots"
measure_group result-links "$result_roots"
