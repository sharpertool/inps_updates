#!/bin/bash
# inps-restore-offsite.sh - restore an off-server backup (on this Mac) back to Acorn, streamed over ssh.
# Usage: inps-restore-offsite.sh live|staging <backup-dir> [--wp] [--code] [--skip-civicrm] [--yes]
#   default restores the CiviCRM DB (civicrm.sql.gz): drops every table/view/routine by piping SQL (never
#   "mysql -e ... source"), imports with DEFINER clauses stripped again, then verifies tables / triggers /
#   routines / contacts / civicrm_domain.version against the stats recorded when the backup was taken.
#   --wp            also restore the WordPress DB (wp.sql.gz)
#   --code          also restore the CiviCRM plugin code (plugin-civicrm-<ver>.tgz); current code is moved aside (rename)
#   --yes           skip the typed confirmation (staging only; live always asks you to type RESTORE LIVE)
set -uo pipefail
SITE=${1:-}; D=${2:-}; shift 2 2>/dev/null
WP=0; CODE=0; CIV=1; YES=0
for a in "$@"; do case "$a" in --wp) WP=1;; --code) CODE=1;; --skip-civicrm) CIV=0;; --yes) YES=1;; *) echo "unknown option $a"; exit 1;; esac; done
case "$SITE" in live|staging) ;; *) sed -n 2,12p "$0"; exit 1;; esac
[ -d "$D" ] || { echo "STOP: backup dir not found: $D"; exit 1; }
[ -n "${SSH_AUTH_SOCK:-}" ] && [ -S "$SSH_AUTH_SOCK" ] || export SSH_AUTH_SOCK=~/Library/Group\ Containers/2BUA8C4S2C.com.1password/t/agent.sock
S=(ssh -o BatchMode=yes -o ConnectTimeout=20 inps); ST="bash ~/bin/inps-stream.sh $SITE"
die(){ echo "STOP: $*" >&2; exit 1; }
[ "$(basename "$D")" != "${D}" ] || D=$PWD/$D
case "$D" in *-"$SITE"|*-"$SITE"/) ;; *) die "backup folder name does not end in -$SITE ($D). Refusing to restore a backup of another site.";; esac
OLDV=$(cat "$D/oldver.txt" 2>/dev/null); [ -n "$OLDV" ] || die "no oldver.txt in $D"
[ -s "$D/civicrm.sql.gz" ] || die "no civicrm.sql.gz in $D"
echo "== checking backup $D (CiviCRM $OLDV)"
if [ -f "$D/manifest.sha256" ]; then ( cd "$D" && shasum -a 256 -c manifest.sha256 >/dev/null 2>&1 ) && echo "   ok: manifest.sha256 verifies" || die "manifest.sha256 does not verify"; else echo "   note: no manifest (older backup)"; fi
for f in civicrm.sql.gz $( [ $WP = 1 ] && echo wp.sql.gz ); do
  gzip -t "$D/$f" || die "$f is not valid gzip"
  gzip -dc "$D/$f" | tail -5 | grep -q 'Dump completed' || die "$f is truncated (no 'Dump completed')"
done
[ $CODE = 1 ] && { [ -s "$D/plugin-civicrm-$OLDV.tgz" ] || die "no plugin-civicrm-$OLDV.tgz"; gzip -t "$D/plugin-civicrm-$OLDV.tgz" || die "plugin tgz invalid"; }
echo "== server before:"; "${S[@]}" "$ST meta" | sed 's/^/   /' || die "cannot reach server"
echo "This will REPLACE on $SITE: $([ $CIV = 1 ] && echo 'CiviCRM database  ')$([ $WP = 1 ] && echo 'WordPress database  ')$([ $CODE = 1 ] && echo 'CiviCRM plugin code')"
if [ "$SITE" = live ]; then read -r -p "Type RESTORE LIVE to continue: " a; [ "$a" = "RESTORE LIVE" ] || die "cancelled"
elif [ $YES = 0 ]; then read -r -p "Type RESTORE STAGING to continue: " a; [ "$a" = "RESTORE STAGING" ] || die "cancelled"; fi

rc=0
if [ $CODE = 1 ]; then echo "== restoring plugin code"; "${S[@]}" "$ST restore-code" < "$D/plugin-civicrm-$OLDV.tgz" | tee /tmp/inps-restore-code.$$ ; [ "${PIPESTATUS[0]}" = 0 ] && grep -q RESTORE-CODE-OK /tmp/inps-restore-code.$$ || { rm -f /tmp/inps-restore-code.$$; die "code restore failed"; }; rm -f /tmp/inps-restore-code.$$; fi
doDB(){ # <subcommand> <file> <label>
  echo "== restoring $3 from $2 (streamed)"; local out; out=$("${S[@]}" "$ST $1" < "$D/$2" 2>&1); local r=$?
  echo "$out" | sed 's/^/   /'
  [ $r = 0 ] && echo "$out" | grep -q RESTORE-IMPORT-OK || die "$3 restore FAILED (exit $r). Fix and re-run the same command."
}
[ $CIV = 1 ] && doDB restore-civicrm civicrm.sql.gz "CiviCRM DB"
[ $WP = 1 ] && doDB restore-wp wp.sql.gz "WordPress DB"

echo "== verifying against the stats recorded at backup time"
ST_NOW=$("${S[@]}" "$ST meta") || die "meta failed"
bad=0
cmp1(){ local k=$1 want have; want=$(sed -n "s/^$k=//p" "$D/db-stats.txt" 2>/dev/null | head -1); have=$(echo "$ST_NOW" | sed -n "s/^$k=//p" | head -1)
  if [ -z "$want" ]; then echo "   (no recorded $k)"; elif [ "$want" = "$have" ]; then echo "   ok:   $k = $have"; else echo "   FAIL: $k backup=$want now=$have"; bad=1; fi; }
if [ $CIV = 1 ]; then
  for k in civicrm_tables civicrm_views civicrm_triggers civicrm_contacts civicrm_domain_version; do cmp1 $k; done
  FOR=$(sed -n 's/^civicrm_routines_foreign=//p' "$D/db-stats.txt" 2>/dev/null | head -1)
  if [ "${FOR:-0}" != 0 ]; then echo "   note: backup skipped $FOR routine(s) with a foreign DEFINER; routines now = $(echo "$ST_NOW" | sed -n 's/^civicrm_routines=//p') (CiviCRM re-creates civicrm_strip_non_numeric)"; else cmp1 civicrm_routines; fi
fi
if [ $WP = 1 ]; then for k in wp_tables wp_triggers; do cmp1 $k; done; fi
[ -f "$D/db-stats.txt" ] || echo "   note: backup has no db-stats.txt; compare the AFTER numbers above by eye"
[ $bad = 0 ] && echo "RESTORE VERIFIED ($SITE)" || { echo "RESTORE MISMATCH ($SITE)"; exit 2; }
echo "Next: on the server run  bash ~/bin/inps-health.sh $SITE   and do the signed-in browser check."
