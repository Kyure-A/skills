#!/bin/sh

set -eu

usage() {
  cat <<'EOF'
Usage: diagnose.sh

Print a nix-darwin garbage-collection diagnostic summary without deleting store
paths. Nix may prune its own stale temporary-root metadata during inspection.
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
  echo "error: this diagnostic supports macOS only" >&2
  exit 1
fi

find_nix_command() {
  command_name=$1
  command_path=$(command -v "$command_name" 2>/dev/null || true)
  if [ -n "$command_path" ]; then
    printf '%s\n' "$command_path"
    return
  fi

  for prefix in /nix/var/nix/profiles/default/bin /run/current-system/sw/bin; do
    if [ -x "$prefix/$command_name" ]; then
      printf '%s\n' "$prefix/$command_name"
      return
    fi
  done

  return 1
}

NIX_STORE=$(find_nix_command nix-store) || {
  echo "error: nix-store was not found" >&2
  exit 1
}
NIX=$(find_nix_command nix 2>/dev/null || true)

tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/nix-darwin-gc-doctor.XXXXXX")
trap 'rm -rf "$tmp_dir"' EXIT HUP INT TERM

roots_file="$tmp_dir/roots"
roots_notices="$tmp_dir/roots-notices"
dead_file="$tmp_dir/dead"
dead_notices="$tmp_dir/dead-notices"
generations_file="$tmp_dir/generations"
config_file="$tmp_dir/config"

"$NIX_STORE" --gc --print-roots >"$roots_file" 2>"$roots_notices"
"$NIX_STORE" --gc --print-dead >"$dead_file" 2>"$dead_notices"
find /nix/var/nix/profiles -maxdepth 1 -type l -name 'system-[0-9]*-link' -print 2>/dev/null |
  sort -t- -k2,2n >"$generations_file"

line_count() {
  awk 'END { print NR + 0 }' "$1"
}

printf '%s\n' '== Store =='
df -h /nix | sed -n '1p;$p'
printf 'dead_paths=%s\n' "$(line_count "$dead_file")"
stale_notices=$(cat "$roots_notices" "$dead_notices" | grep -c 'removing stale' || true)
printf 'stale_root_metadata_pruned=%s\n' "$stale_notices"
printf '\n'

printf '%s\n' '== Configuration =='
if [ -n "$NIX" ]; then
  if "$NIX" config show >"$config_file" 2>/dev/null; then
    :
  elif "$NIX" show-config >"$config_file" 2>/dev/null; then
    :
  else
    : >"$config_file"
  fi
  grep -E '^(auto-optimise-store|gc-reserved-space|keep-derivations|keep-outputs|max-free|min-free)[[:space:]]*=' "$config_file" || true
else
  echo 'nix_config=unavailable'
fi

gc_plist=/Library/LaunchDaemons/org.nixos.nix-gc.plist
if [ -f "$gc_plist" ]; then
  echo 'automatic_gc_plist=present'
  plutil -p "$gc_plist" |
    sed -n '/"ProgramArguments"/,/]/p;/"StartCalendarInterval"/,/]/p'
else
  echo 'automatic_gc_plist=absent'
fi
if launchctl print system/org.nixos.nix-daemon 2>/dev/null | grep -q 'state = running'; then
  echo 'nix_daemon=running'
else
  echo 'nix_daemon=not-running-or-unavailable'
fi
printf '\n'

printf '%s\n' '== Persistent roots =='
awk -F ' -> ' '
  $1 ~ /\{lsof\}/ { open_files++; next }
  {
    persistent++
    if ($1 ~ /\/result"$/) result++
    if ($1 ~ /home-manager\/gcroots/) home_manager++
    if ($1 ~ /\.devenv\//) devenv++
  }
  END {
    printf "persistent=%d\n", persistent + 0
    printf "open_file_roots=%d\n", open_files + 0
    printf "result_links=%d\n", result + 0
    printf "home_manager_roots=%d\n", home_manager + 0
    printf "devenv_roots=%d\n", devenv + 0
  }
' "$roots_file"

awk -F ' -> ' '
  $1 ~ /\/result"$/ {
    root=$1
    sub(/^"/, "", root)
    sub(/"$/, "", root)
    printf "result: %s -> %s\n", root, $2
  }
' "$roots_file"
printf '\n'

printf '%s\n' '== System generations =='
generation_count=$(line_count "$generations_file")
printf 'count=%s\n' "$generation_count"
if [ -L /nix/var/nix/profiles/system ]; then
  printf 'current=%s\n' "$(readlink /nix/var/nix/profiles/system)"
fi
if [ "$generation_count" -gt 0 ]; then
  oldest=$(sed -n '1p' "$generations_file")
  newest=$(sed -n '$p' "$generations_file")
  printf 'oldest=%s (%s)\n' "$(basename "$oldest")" "$(stat -f '%Sm' -t '%Y-%m-%d %H:%M:%S' "$oldest")"
  printf 'newest=%s (%s)\n' "$(basename "$newest")" "$(stat -f '%Sm' -t '%Y-%m-%d %H:%M:%S' "$newest")"
fi
