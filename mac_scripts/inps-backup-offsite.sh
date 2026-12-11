#!/bin/bash
# inps-backup-offsite.sh - OFF-SERVER backup of an INPS site, streamed over ssh straight to this Mac.
# Nothing is written to Acorn's 5 GB account except a tiny marker file (OFFSITE-<site>.txt) saying "a verified
# backup exists on the Mac".  Run on Ed's Mac.
# Usage: inps-backup-offsite.sh live|staging [--lean]
#   full (default): civicrm.sql.gz, wp.sql.gz, plugin-civicrm-<ver>.tgz, files-civicrm.tgz, uploads-civicrm.tgz,
#                   civicrm.settings.php (inner), outer-civicrm.settings.php, wp-config.php, version/stat files, manifest.sha256
#   --lean:         civicrm.sql.gz + plugin tgz + settings (enough for a patch-level update)
# Backups go to ~/INPS-backups/<YYYYMMDD-HHMMSS>-<site>/   (env INPS_BACKUP_DIR overrides)
set -uo pipefail
SITE=${1:-}; LEAN=0; [ "${2:-}" = "--lean" ] && LEAN=1
case "$SITE" in live|staging) ;; *) echo "usage: inps-backup-offsite.sh live|staging [--lean]"; exit 1;; esac
[ -n "${SSH_AUTH_SOCK:-}" ] && [ -S "$SSH_AUTH_SOCK" ] || export SSH_AUTH_SOCK=~/Library/Group\ Containers/2BUA8C4S2C.com.1password/t/agent.sock
S=(ssh -o BatchMode=yes -o ConnectTimeout=20 inps)
ST="bash ~/bin/inps-stream.sh $SITE"
DEST=${INPS_BACKUP_DIR:-$HOME/INPS-backups}; mkdir -p "$DEST"
TS=$(date +%Y%m%d-%H%M%S); FINAL=$DEST/$TS-$SITE; P=$FINAL.partial
die(){ echo "STOP: $*" >&2; echo "(partial files, if any, are in $P - nothing was deleted)" >&2; exit 1; }
sha(){ shasum -a 256 "$1" | cut -d' ' -f1; }

"${S[@]}" 'test -x ~/bin/inps-stream.sh || test -f ~/bin/inps-stream.sh' || die "inps-stream.sh not installed on the server (run: bash ~/bin/getfiles.sh scripts)"
echo "== $SITE: reading versions/stats"
META=$("${S[@]}" "$ST meta") || die "meta failed"
echo "$META" | sed 's/^/   /'
CODEV=$(echo "$META" | sed -n 's/^code_version=//p'); DBV=$(echo "$META" | sed -n 's/^civicrm_domain_version=//p')
[[ "$CODEV" =~ ^6\.[0-9]+\.[0-9]+$ ]] || die "could not read CiviCRM code version ($CODEV)"
USED0=$(echo "$META" | sed -n 's/^used_kb=//p')
mkdir -p "$P" || die "cannot create $P"; chmod 700 "$P"
echo "$META" > "$P/db-stats.txt"

stream(){ # <subcommand> <outfile>
  echo "== streaming $1 -> $2"
  "${S[@]}" "$ST $1" > "$P/$2"; local rc=$?
  [ $rc = 0 ] || die "$1 failed (ssh/remote exit $rc)"
  [ -s "$P/$2" ] || die "$1 produced an empty file"
}
stream sql-civicrm civicrm.sql.gz
[ $LEAN = 1 ] || stream sql-wp wp.sql.gz
stream tar-plugin "plugin-civicrm-$CODEV.tgz"
if [ $LEAN = 0 ]; then
  stream tar-files files-civicrm.tgz
  "${S[@]}" "$ST tar-uploads" > "$P/uploads-civicrm.tgz" 2>/dev/null && [ -s "$P/uploads-civicrm.tgz" ] && echo "== streamed uploads-civicrm.tgz" || { rm -f "$P/uploads-civicrm.tgz"; echo "== (no uploads/civicrm dir, skipped)"; }
fi
stream cat-inner civicrm.settings.php; chmod 600 "$P/civicrm.settings.php"
"${S[@]}" "$ST cat-outer" > "$P/outer-civicrm.settings.php" && chmod 600 "$P/outer-civicrm.settings.php"
stream cat-wpconfig wp-config.php; chmod 600 "$P/wp-config.php"
echo "$CODEV" > "$P/oldver.txt"; echo "code $CODEV | db $DBV" > "$P/version-before.txt"
[ $LEAN = 1 ] && echo lean > "$P/LEAN"

echo "== verifying"
chk=0; okm(){ echo "   ok:   $*"; }; badm(){ echo "   FAIL: $*"; chk=1; }
for f in "$P"/*.sql.gz "$P"/*.tgz; do
  [ -f "$f" ] || continue; b=$(basename "$f")
  gzip -t "$f" 2>/dev/null && okm "$b valid gzip ($(stat -f %z "$f") bytes)" || badm "$b is not valid gzip"
done
for f in "$P"/*.tgz; do [ -f "$f" ] && { tar tzf "$f" >/dev/null 2>&1 && okm "$(basename "$f") valid tar ($(tar tzf "$f" | wc -l | tr -d ' ') entries)" || badm "$(basename "$f") tar listing failed"; }; done
for f in civicrm.sql.gz wp.sql.gz; do
  [ -f "$P/$f" ] || continue
  tail5=$(gzip -dc "$P/$f" | tail -5)
  echo "$tail5" | grep -q 'Dump completed' && okm "$f complete (ends with 'Dump completed')" || badm "$f does not end with 'Dump completed' (truncated?)"
  nd=$(gzip -dc "$P/$f" | LC_ALL=C grep -v '^INSERT INTO ' | grep -c 'DEFINER=')
  [ "$nd" = 0 ] && okm "$f has 0 DEFINER= clauses outside data rows" || badm "$f still has $nd DEFINER= clauses"
  nall=$(gzip -dc "$P/$f" | LC_ALL=C grep -c 'DEFINER=')
  [ "$nall" = 0 ] || echo "   note: $nall lines contain 'DEFINER=' in total (data rows only; harmless)"
done
[ "$(gzip -dc "$P/civicrm.sql.gz" | LC_ALL=C grep -c '^CREATE TABLE `civicrm_contact`')" -ge 1 ] && okm "civicrm.sql.gz has civicrm_contact" || badm "civicrm.sql.gz has no civicrm_contact table"
[ "$(stat -f %z "$P/civicrm.sql.gz")" -gt 500000 ] && okm "civicrm.sql.gz size plausible" || badm "civicrm.sql.gz suspiciously small"
nt=$(gzip -dc "$P/civicrm.sql.gz" | LC_ALL=C grep -c '^CREATE TABLE ')
et=$(sed -n 's/^civicrm_tables=//p' "$P/db-stats.txt"); ev=$(sed -n 's/^civicrm_views=//p' "$P/db-stats.txt")
if [ "$nt" = "$et" ] || [ "$nt" = "$(( et + ev ))" ]; then okm "civicrm.sql.gz has $nt CREATE TABLEs (DB: $et tables + $ev views)"; else badm "dump has $nt tables, DB had $et tables + $ev views"; fi
grep -q "civicrm_domain_version=" "$P/db-stats.txt" || badm "no db-stats"
[ $chk = 0 ] || die "verification failed - NOT writing the marker on the server"

( cd "$P" && shasum -a 256 $(ls | grep -v '^manifest.sha256$') > manifest.sha256 ) && echo "   ok:   manifest.sha256 written"
mv "$P" "$FINAL" || die "rename failed"
echo "== writing off-server marker on the server (a few hundred bytes)"
"${S[@]}" "$ST marker" <<MARK || die "marker write failed"
mac_host=$(scutil --get LocalHostName 2>/dev/null || hostname -s)
mac_path=$FINAL
mode=$([ $LEAN = 1 ] && echo lean || echo full)
db_version=$DBV
civicrm_sql_sha256=$(sha "$FINAL/civicrm.sql.gz")
plugin_tgz_sha256=$(sha "$FINAL/plugin-civicrm-$CODEV.tgz")
MARK
META2=$("${S[@]}" "$ST meta" 2>/dev/null); USED1=$(echo "$META2" | sed -n 's/^used_kb=//p')
echo "== Acorn disk use: before ${USED0:-?} KB, after ${USED1:-?} KB (delta $(( ${USED1:-0} - ${USED0:-0} )) KB)"
echo "OFFSITE BACKUP OK: $FINAL"; du -sh "$FINAL" | cut -f1 | sed 's/^/size: /'
