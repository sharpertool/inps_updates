#!/bin/bash
# inps-stream.sh - server half of the OFF-SERVER backup/restore. Run it over ssh from Ed's Mac
# (inps-backup-offsite.sh / inps-restore-offsite.sh). Backup subcommands write the data ONLY to stdout,
# so nothing is stored on Acorn's 5 GB account. Messages go to stderr.
#
# Usage: bash ~/bin/inps-stream.sh live|staging <subcommand>
#   meta            key=value facts: code/db version, table/trigger/contact counts, disk use
#   sql-civicrm     gzip'd mysqldump of the CiviCRM DB, DEFINER stripped
#   sql-wp          gzip'd mysqldump of the WordPress DB, DEFINER stripped
#   tar-plugin      tar.gz of wp-content/plugins/civicrm
#   tar-files       tar.gz of wp-content/plugins/files/civicrm (without templates_c contents)
#   tar-uploads     tar.gz of wp-content/uploads/civicrm (without templates_c contents)
#   cat-inner | cat-outer | cat-wpconfig     the config files
#   marker          (stdin: key=value lines) write ~/inps-backups/OFFSITE-<site>.txt (a few hundred bytes)
#   restore-civicrm (stdin: gzip'd SQL) drop all tables, import (DEFINER stripped again), verify
#   restore-wp      (stdin: gzip'd SQL) same for the WordPress DB
#   restore-code    (stdin: plugin tar.gz) move current civicrm plugin aside, unpack the backup
set -uo pipefail
. "$(dirname "$(readlink -f "$0")")/inps-common.sh"
inps_set_site "${1:-}" || { echo "usage: inps-stream.sh live|staging <subcommand>" >&2; exit 1; }
SUB=${2:-}
trap 'rmcnf' EXIT

need_cnf(){ guard; mkcnf; }

case "$SUB" in
meta)
  guard; mkcnf
  echo "site=$SITE"
  echo "code_version=$(code_version)"
  dbstats "$CNF" "$CIVIDB" civicrm | sed 's/^/civicrm_/'
  dbstats "$CNF.wp" "$WPDB" | sed 's/^/wp_/'
  echo "server_time=$(date +%Y-%m-%dT%H:%M:%S%z)"
  echo "used_kb=$(used_kb)"
  echo "maintenance=$(maint_state)"
  ;;
sql-civicrm) need_cnf
  mysqldump --defaults-file="$CNF" --single-transaction --quick --routines --triggers "$CIVIDB" | strip_definer | gzip -c
  rc=("${PIPESTATUS[@]}"); [ "${rc[0]}${rc[1]}${rc[2]}" = 000 ] || { echo "civicrm dump failed (mysqldump/sed/gzip exit ${rc[*]})" >&2; exit 1; };;
sql-wp) need_cnf
  mysqldump --defaults-file="$CNF.wp" --single-transaction --quick --routines --triggers "$WPDB" | strip_definer | gzip -c
  rc=("${PIPESTATUS[@]}"); [ "${rc[0]}${rc[1]}${rc[2]}" = 000 ] || { echo "wp dump failed (mysqldump/sed/gzip exit ${rc[*]})" >&2; exit 1; };;
tar-plugin)  guard; tar czf - -C "$PL" civicrm; rc=$?; [ $rc -le 1 ] || exit $rc;;   # tar exit 1 = "file changed while reading", harmless
tar-files)   guard; [ -d "$PL/files/civicrm" ] || { echo "no files/civicrm dir" >&2; exit 1; }
             tar czf - -C "$PL/files" --exclude='civicrm/templates_c/*' civicrm; rc=$?; [ $rc -le 1 ] || exit $rc;;
tar-uploads) guard; [ -d "$ROOT/wp-content/uploads/civicrm" ] || { echo "no uploads/civicrm dir" >&2; exit 1; }
             tar czf - -C "$ROOT/wp-content/uploads" --exclude='civicrm/templates_c/*' civicrm; rc=$?; [ $rc -le 1 ] || exit $rc;;
cat-inner)    guard; cat "$(inner_settings)";;
cat-outer)    guard; [ -f "$PL/civicrm.settings.php" ] && cat "$PL/civicrm.settings.php" || true;;
cat-wpconfig) guard; cat "$ROOT/wp-config.php";;
marker)
  guard; mkdir -p "$BK"
  T=$BK/.OFFSITE-$SITE.tmp
  { echo "status=ok"; echo "site=$SITE"; echo "epoch=$(date +%s)"; echo "server_time=$(date +%Y-%m-%dT%H:%M:%S%z)"
    echo "code_version=$(code_version)"
    # only plain key=value lines from the Mac; no secrets are ever sent here
    grep -E '^[a-z_0-9]+=[A-Za-z0-9._/:@ ,+-]*$' | grep -vE '^(status|site|epoch|server_time|code_version)='
  } > "$T" && mv "$T" "$BK/OFFSITE-$SITE.txt" && echo "marker written: $BK/OFFSITE-$SITE.txt" >&2;;
restore-civicrm|restore-wp)
  need_cnf
  if [ "$SUB" = restore-civicrm ]; then C=$CNF; D=$CIVIDB; K=civicrm; else C=$CNF.wp; D=$WPDB; K=; fi
  echo "== $SITE $D BEFORE:"; dbstats "$C" "$D" $K | sed 's/^/   /'
  echo "== dropping all tables/views/routines in $D (SQL piped on stdin)"
  dropall "$C" "$D" || { echo "DROP FAILED"; exit 2; }
  echo "== importing (gzip -> DEFINER strip -> mysql)"
  gzip -dc | strip_definer | mysql --defaults-file="$C" "$D"
  rc=("${PIPESTATUS[@]}"); if [ "${rc[0]}" != 0 ] || [ "${rc[1]}" != 0 ] || [ "${rc[2]}" != 0 ]; then echo "IMPORT FAILED (gzip ${rc[0]}, sed ${rc[1]}, mysql ${rc[2]}). Database may be incomplete: re-run the restore."; exit 3; fi
  echo "== $SITE $D AFTER:"; dbstats "$C" "$D" $K | sed 's/^/   /'
  [ "$SUB" = restore-civicrm ] && clear_tc
  echo "RESTORE-IMPORT-OK";;
restore-code)
  guard
  need_space 260000
  OC=$BK/oldcode-$SITE; mkdir -p "$OC"
  MV=$OC/civicrm.replaced-$(date +%Y%m%d-%H%M%S)
  mv "$PL/civicrm" "$MV" || die "cannot move current plugin aside"
  echo "== current plugin code moved aside to $MV (rename, same disk)"
  tar xzf - -C "$PL" || { echo "UNPACK FAILED, putting current code back"; rm -rf "$PL/civicrm"; mv "$MV" "$PL/civicrm"; exit 3; }
  [ -f "$PL/civicrm/civicrm.settings.php" ] || { echo "backup had no inner settings; restoring from the code that was moved aside"; cp -p "$MV/civicrm.settings.php" "$PL/civicrm/civicrm.settings.php"; }
  guard; clear_tc
  echo "code_version=$(code_version)"
  echo "RESTORE-CODE-OK (replaced code kept at $MV)";;
*) echo "usage: inps-stream.sh live|staging meta|sql-civicrm|sql-wp|tar-plugin|tar-files|tar-uploads|cat-inner|cat-outer|cat-wpconfig|marker|restore-civicrm|restore-wp|restore-code" >&2; exit 1;;
esac
