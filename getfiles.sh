#!/bin/bash
# Pull published INPS files from github.com/sharpertool/inps_updates, verifying sha256.
# Usage: bash ~/bin/getfiles.sh            (PHP/helper files in php_files/MANIFEST -> ~/php_files)
#        bash ~/bin/getfiles.sh name.php   (pull one php_files file)
#        bash ~/bin/getfiles.sh scripts    (server scripts in server_scripts/MANIFEST -> ~/bin; the previous
#                                           version of each is kept as <name>.prev-YYYYMMDD-HHMMSS)
set -u
REF=${GETFILES_REF:-main}   # GETFILES_REF=<commit sha> bypasses the GitHub raw cache lag right after a push
BASE="https://raw.githubusercontent.com/sharpertool/inps_updates/$REF"
TS=$(date +%s)
if [ "${1:-}" = scripts ]; then
  DEST="$HOME/bin"; mkdir -p "$DEST"
  M=$(curl -fsSL "$BASE/server_scripts/MANIFEST?t=$TS") || { echo "STOP: cannot fetch server_scripts/MANIFEST"; exit 1; }
  rc=0
  while read -r sum name; do
    [ -z "${name:-}" ] && continue
    tmp=$(mktemp)
    if ! curl -fsSL "$BASE/server_scripts/$name?t=$TS" -o "$tmp"; then echo "FAIL  $name (download)"; rc=1; rm -f "$tmp"; continue; fi
    got=$(sha256sum "$tmp" | cut -d' ' -f1)
    if [ "$got" != "$sum" ]; then echo "FAIL  $name (sha256 mismatch: got $got, want $sum; GitHub cache lag? retry in a few min)"; rc=1; rm -f "$tmp"; continue; fi
    bash -n "$tmp" || { echo "FAIL  $name (bash syntax error)"; rc=1; rm -f "$tmp"; continue; }
    if [ -f "$DEST/$name" ]; then
      if cmp -s "$tmp" "$DEST/$name"; then echo "same  $name"; rm -f "$tmp"; continue; fi
      cp -p "$DEST/$name" "$DEST/$name.prev-$(date +%Y%m%d-%H%M%S)"
    fi
    mv "$tmp" "$DEST/$name"; chmod 700 "$DEST/$name"
    echo "OK    $name  $(echo $got | cut -c1-12)"
  done <<< "$M"
  exit $rc
fi
DEST="$HOME/php_files"
mkdir -p "$DEST"
M=$(curl -fsSL "$BASE/php_files/MANIFEST?t=$TS") || { echo "STOP: cannot fetch manifest"; exit 1; }
rc=0
while read -r sum name; do
  [ -z "${name:-}" ] && continue
  [ $# -gt 0 ] && [ "$1" != "$name" ] && continue
  tmp=$(mktemp)
  if ! curl -fsSL "$BASE/php_files/$name?t=$TS" -o "$tmp"; then echo "FAIL  $name (download)"; rc=1; rm -f "$tmp"; continue; fi
  got=$(sha256sum "$tmp" | cut -d' ' -f1)
  if [ "$got" != "$sum" ]; then echo "FAIL  $name (sha256 mismatch: got $got, want $sum; GitHub cache lag? retry in a few min)"; rc=1; rm -f "$tmp"; continue; fi
  [ -f "$DEST/$name" ] && cp -p "$DEST/$name" "$DEST/$name.prev"
  mv "$tmp" "$DEST/$name"; chmod 644 "$DEST/$name"
  echo "OK    $name  $(echo $got | cut -c1-12)"
done <<< "$M"
exit $rc
