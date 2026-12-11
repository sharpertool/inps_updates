#!/bin/bash
# INPS CiviCRM patch/upgrade helper (staging or live).
# Usage: bash ~/bin/civi-patch.sh staging|live <version e.g. 6.21.2> <command> [arg]
#   status                 read-only: versions, disk, maintenance, off-server backup marker
#   swap                   put the new code in place (needs a fresh OFF-SERVER backup marker, see below)
#   db                     run the CiviCRM database upgrade
#   check                  automated checks (maintenance-aware: 503 is expected while maintenance mode is ON)
#   promote                dbsnap + swap + db + check + health, with automatic rollback on failure
#   rollback [folder|-]    put the previous code + DB back (see below)
#   finalize               after success: remove the old-code copy kept on Acorn (typed confirmation)
#   backup-local [lean]    EMERGENCY ONLY local backup on Acorn (eats quota). Normal backups are off-server.
# Off-server backup (run on Ed's Mac first):   ~/bin/inps-backup-offsite.sh live|staging
#   writes ~/inps-backups/OFFSITE-<site>.txt on Acorn (a few bytes); swap/promote require it < 90 minutes old.
# With "rollback -" set ROLLBACK_YES=1 (stdin carries the SQL, so the typed confirmation is skipped).
# Rollback sources:  code  = old code kept by swap in ~/inps-backups/oldcode-<site>/  (or a backup folder's plugin tgz)
#                    DB    = small local DB snapshot ~/inps-backups/dbsnap-<site>/ taken by promote (~8 MB, overwritten
#                            each time), or  "rollback -"  with gzip'd SQL on stdin (Mac: inps-restore-offsite.sh)
set -uo pipefail
H=/home/idaho997
. "$H/bin/inps-common.sh" 2>/dev/null || . "$(dirname "$(readlink -f "$0")")/inps-common.sh"
SITE_ARG=${1:-}; VER=${2:-}; cmd=${3:-}
inps_set_site "$SITE_ARG" || { sed -n 2,19p "$0" | sed 's/^# \{0,1\}//'; exit 1; }
[[ "$VER" =~ ^6\.[0-9]+\.[0-9]+$ ]] || { echo "STOP: version must look like 6.21.2"; exit 1; }
ZIP=$H/inps-clone/civicrm-$VER-wordpress.zip
LATEST=$BK/LATEST-$SITE            # only used by backup-local
OC=$BK/oldcode-$SITE; SNAP=$BK/dbsnap-$SITE
trap 'rmcnf' EXIT
ver(){ $WP eval 'civicrm_initialize(); echo "code ",CRM_Utils_System::version()," | db ",CRM_Core_BAO_Domain::version(),"\n";' 2>&1 | tail -1; }
codever(){ code_version; }

# a usable, fresh backup: the off-server marker, or (emergency) a local backup-local folder < 90 min old
need_backup(){
  if offsite_fresh; then echo "== off-server backup marker OK: $(sed -n 's/^mac_path=//p' "$BK/OFFSITE-$SITE.txt" | head -1) ($(sed -n 's/^server_time=//p' "$BK/OFFSITE-$SITE.txt"))"; return 0; fi
  local b; b=$(cat "$LATEST" 2>/dev/null)
  if [ -n "$b" ] && [ -s "$b/civicrm.sql.gz" ] && [ "$(find "$b" -maxdepth 1 -name civicrm.sql.gz -mmin -90 | wc -l)" = 1 ] && [ "$(cat "$b/oldver.txt" 2>/dev/null)" = "$(codever)" ]; then
    echo "== using LOCAL emergency backup $b"; return 0; fi
  die "no fresh off-server backup (<90 min, taken of the code now installed). On Ed's Mac run: ~/bin/inps-backup-offsite.sh $SITE"
}

# small local DB-only snapshot used for automatic rollback (overwritten each run, ~8 MB)
take_dbsnap(){
  mkdir -p "$SNAP"; mkcnf
  civi_dump "$CNF" "$CIVIDB" | strip_definer | gzip -c > "$SNAP/civicrm.sql.gz.new"
  local rc=("${PIPESTATUS[@]}"); [ "${rc[0]}${rc[1]}${rc[2]}" = 000 ] || { rm -f "$SNAP/civicrm.sql.gz.new"; die "DB snapshot failed"; }
  [ "$(gzip -dc "$SNAP/civicrm.sql.gz.new" | tail -5 | grep -c "Dump completed")" = 1 ] || { rm -f "$SNAP/civicrm.sql.gz.new"; die "DB snapshot incomplete"; }
  mv "$SNAP/civicrm.sql.gz.new" "$SNAP/civicrm.sql.gz"; echo "$(codever)" > "$SNAP/oldver.txt"; date +%Y-%m-%dT%H:%M:%S%z > "$SNAP/taken.txt"
  echo "== local DB snapshot (for automatic rollback): $(ls -l "$SNAP/civicrm.sql.gz" | awk '{print $5}') bytes"
}

# stdin/file gzip'd SQL -> CiviCRM DB (drop everything first, DEFINER stripped, errors fatal)
restore_db_from(){ # <file or "-">
  mkcnf
  dropall "$CNF" "$CIVIDB" || die "drop failed"
  if [ "$1" = - ]; then gzip -dc | strip_definer | mysql --defaults-file="$CNF" "$CIVIDB"; else gzip -dc "$1" | strip_definer | mysql --defaults-file="$CNF" "$CIVIDB"; fi
  local rc=("${PIPESTATUS[@]}"); [ "${rc[0]}${rc[1]}${rc[2]}" = 000 ] || die "DB import failed (exit ${rc[*]}). DB may be incomplete: restore from the off-server backup with inps-restore-offsite.sh"
  ensure_sql_function "$CNF" "$CIVIDB" "$WP"
  rmcnf
}

# put the previous code back. $1 = backup folder with plugin-civicrm-<oldver>.tgz, or empty = old code kept by swap
restore_code(){
  local src=${1:-} ts; ts=$(date +%Y%m%d-%H%M%S); mkdir -p "$OC"
  if [ -n "$src" ] && [ -d "$src" ]; then
    local ov tgz; ov=$(cat "$src/oldver.txt" 2>/dev/null); tgz=$src/plugin-civicrm-$ov.tgz; [ -s "$tgz" ] || die "no plugin tgz in $src"
    [ -d "$PL/civicrm" ] && mv "$PL/civicrm" "$OC/civicrm.failed-$ts"
    tar xzf "$tgz" -C "$PL" || die "code restore from $tgz failed"
  else
    local old oldv; old=$(sed -n 's/^path=//p' "$OC/CURRENT" 2>/dev/null | head -1); oldv=$(sed -n 's/^oldver=//p' "$OC/CURRENT" 2>/dev/null | head -1)
    if [ ! -d "$old/civicrm" ]; then
      # idempotent: a half-finished rollback may already have put the old code back
      if [ -n "$oldv" ] && [ "$(code_version)" = "$oldv" ]; then echo "== code is already $oldv, nothing to move"; guard; return 0; fi
      die "no old code kept at $OC (use: rollback <backup folder>, or Mac: inps-restore-offsite.sh $SITE <backup> --code)"
    fi
    [ -d "$PL/civicrm" ] && mv "$PL/civicrm" "$OC/civicrm.failed-$ts"
    mv "$old/civicrm" "$PL/civicrm" || die "could not move old code back (the failed code is at $OC/civicrm.failed-$ts)"
    rmdir "$old" 2>/dev/null
    echo "== old $oldv code back in place; the failed code is kept at $OC/civicrm.failed-$ts"
  fi
  guard
}

case "$cmd" in
status)
  echo "== site: $SITE  root: $ROOT  target: $VER"; guard
  echo "== version: $(ver)"; echo "== php: $(php -v | head -1)"
  echo "== maintenance mode: $(maint_state) (1 = ON)"
  U=$(used_kb); echo "== disk: $((U/1024)) MB used of $((QUOTA_KB/1024)) MB"
  ls -ld "$PL/civicrm"; ls -d "$PL/files/civicrm" "$ROOT/wp-content/uploads/civicrm" 2>&1
  echo "== target zip:"; ls -l "$ZIP" 2>&1
  if offsite_fresh; then echo "== off-server backup marker: FRESH"; else echo "== off-server backup marker: none fresh (run on the Mac: ~/bin/inps-backup-offsite.sh $SITE)"; fi
  [ -s "$BK/OFFSITE-$SITE.txt" ] && sed 's/^/   /' "$BK/OFFSITE-$SITE.txt"
  echo "OK status finished (nothing was changed)";;
backup|backup-local)
  if [ "$cmd" = backup ]; then die "backups are off-server now. On Ed's Mac run: ~/bin/inps-backup-offsite.sh $SITE   (emergency local copy: civi-patch.sh $SITE $VER backup-local)"; fi
  guard; mkcnf; OLD=$(codever); [[ "$OLD" =~ ^6\.[0-9]+\.[0-9]+$ ]] || die "could not read current version ($OLD)"
  need_space 600000
  B=$BK/$(date +%Y%m%d-%H%M%S)-$SITE; mkdir -p "$B"; echo "== LOCAL emergency backup folder $B (current code $OLD)"
  bash "$H/bin/inps-stream.sh" "$SITE" sql-civicrm > "$B/civicrm.sql.gz" || die "civicrm dump failed"
  [ "${4:-}" = lean ] || bash "$H/bin/inps-stream.sh" "$SITE" sql-wp > "$B/wp.sql.gz" || die "wp dump failed"
  bash "$H/bin/inps-stream.sh" "$SITE" tar-plugin > "$B/plugin-civicrm-$OLD.tgz" || die "plugin tar failed"
  cp -p "$PL/civicrm/civicrm.settings.php" "$B/civicrm.settings.php"; echo "$OLD" > "$B/oldver.txt"; ver > "$B/version-before.txt"
  [ "$(gzip -dc "$B/civicrm.sql.gz" | grep -c 'CREATE TABLE `civicrm_contact`')" -ge 1 ] || die "civicrm dump has no civicrm_contact table"
  echo "$B" > "$LATEST"; ls -la "$B"; echo "OK local backup done: $B";;
swap)
  guard; need_backup; OLD=$(codever); [[ "$OLD" =~ ^6\.[0-9]+\.[0-9]+$ ]] || die "could not read current version ($OLD)"
  [ "$OLD" = "$VER" ] && die "$SITE code is already $VER"
  need_space 250000
  [ -s "$ZIP" ] || { curl -fsSL -o "$ZIP" "https://download.civicrm.org/civicrm-$VER-wordpress.zip" || die "download failed"; }
  N=$H/inps-clone/new-$SITE; rm -rf "$N" && mkdir "$N" && (cd "$N" && unzip -q "$ZIP") || die "unzip failed"
  [ -f "$N/civicrm/civicrm.php" ] || die "zip layout unexpected"
  ZV=$(sed -n 's:.*<version_no>\(.*\)</version_no>.*:\1:p' "$N/civicrm/civicrm/xml/version.xml" 2>/dev/null | head -1); echo "zip version: ${ZV:-unknown}"
  [ "$ZV" = "$VER" ] || die "zip version ${ZV:-unknown} is not $VER"
  mkdir -p "$OC"; OLDDIR=$OC/civicrm.$OLD; [ -e "$OLDDIR" ] && OLDDIR=$OLDDIR-$(date +%H%M%S)
  echo "== swapping plugin folder (old $OLD code kept at $OLDDIR/civicrm, same disk, no copy)"
  mkdir -p "$OLDDIR" && mv "$PL/civicrm" "$OLDDIR/civicrm" || die "could not move old folder"
  mv "$N/civicrm" "$PL/civicrm" || { mv "$OLDDIR/civicrm" "$PL/civicrm"; die "could not move new folder (old code put back)"; }
  { echo "path=$OLDDIR"; echo "oldver=$OLD"; echo "newver=$VER"; echo "time=$(date +%Y-%m-%dT%H:%M:%S%z)"; } > "$OC/CURRENT"
  cp -p "$OLDDIR/civicrm/civicrm.settings.php" "$PL/civicrm/civicrm.settings.php" || { restore_code; die "could not copy inner settings; old code put back"; }
  if [ -d "$OLDDIR/civicrm/civicrm/ext" ]; then for e in "$OLDDIR"/civicrm/civicrm/ext/*; do n=$(basename "$e"); [ -e "$PL/civicrm/civicrm/ext/$n" ] || { echo "carry extension $n"; cp -a "$e" "$PL/civicrm/civicrm/ext/"; }; done; fi
  guard; clear_tc; echo "OK new code in place. Next: bash ~/bin/civi-patch.sh $SITE $VER db  (load no site page first)";;
db)
  guard; echo "== upgrading database"; yes | $WP civicrm core update-db --yes
  $WP civicrm cache flush 2>/dev/null || $WP civicrm flush 2>/dev/null || true; clear_tc
  echo "== $(ver)"; echo "OK db step finished. Expect: code $VER | db $VER";;
check)
  guard; FAIL=0; T=$H/.inps-check.$$; echo "== automated checks: $SITE (expect $VER)"
  M=$(maint_state); [ "$M" = 1 ] && echo "== maintenance mode is ON: public pages must answer 503"
  V=$(ver); if [ "$V" = "code $VER | db $VER" ]; then echo "PASS version: $V"; else echo "FAIL version: $V"; FAIL=1; fi
  BASE=$($WP option get home 2>/dev/null | tail -1); BASE=${BASE%/}
  for p in "" donate/ membership/ rare-plant-conference/ go-here-now/ wp-json/; do
    code=$(curl -s -L -o "$T" -w "%{http_code}" "$BASE/$p")
    if [ "$M" = 1 ]; then
      if [ "$code" = 503 ]; then echo "PASS /$p -> 503 (maintenance page)"; else echo "WARN /$p -> $code while maintenance mode is ON"; fi
    elif [ "$code" != 200 ]; then echo "FAIL /$p -> $code"; FAIL=1
    elif grep -qiE "fatal error|parse error|uncaught|<b>warning</b>|<b>notice</b>|Warning: [a-z_]+\(" "$T"; then echo "FAIL /$p -> 200 but PHP error text on page"; FAIL=1
    else echo "PASS /$p -> 200"; fi
  done
  A=$($WP eval 'civicrm_initialize(); $r=civicrm_api4("Contact","get",["select"=>["id"],"limit"=>1,"checkPermissions"=>FALSE]); echo count($r)>0?"api-ok":"api-empty";' 2>&1 | tail -1)
  if [ "$A" = api-ok ]; then echo "PASS CiviCRM API4 Contact.get"; else echo "FAIL CiviCRM API4: $A"; FAIL=1; fi
  rm -f "$T"
  if [ "$FAIL" = 0 ]; then echo "RESULT: PASS"; [ "$SITE" = staging ] && touch "$BK/PASSED-staging-$VER"; exit 0; else echo "RESULT: FAIL"; exit 1; fi;;
promote)
  guard; CUR=$(codever); [[ "$CUR" =~ ^6\.[0-9]+\.[0-9]+$ ]] || die "could not read current version"
  [ "$CUR" = "$VER" ] && die "$SITE is already on $VER"
  if [ "$SITE" = live ]; then
    [ -f "$BK/PASSED-staging-$VER" ] || die "staging has not passed checks on $VER yet; run: civi-patch.sh staging $VER check"
  fi
  if [ "${CUR%.*}" = "${VER%.*}" ]; then MODE=patch; else MODE=minor; fi
  echo "== promote $SITE: $CUR -> $VER ($MODE jump)"
  M=$(maint_state)
  if [ "$MODE" = minor ] && [ "$SITE" = live ] && [ "$M" != 1 ]; then die "minor-version jump on live: turn maintenance mode ON first, then re-run"; fi
  need_backup
  take_dbsnap
  S="bash $0 $SITE $VER"
  $S swap || die "swap failed (see messages; old code is in $OC)"
  rb(){ echo "== $1, rolling back"; ROLLBACK_YES=1 $S rollback; echo "== health after rollback:"; bash "$H/bin/inps-health.sh" "$SITE" || true; die "rolled back to $CUR"; }
  $S db || rb "DB step failed"
  $S check || rb "checks FAILED"
  bash "$H/bin/inps-health.sh" "$SITE" || rb "health check FAILED"
  echo "OK promoted $SITE to $VER. Full backup is off-server (Mac). Old $CUR code kept on Acorn at $(sed -n 's/^path=//p' "$OC/CURRENT")"
  [ "$(maint_state)" = 1 ] && echo "Maintenance mode is still ON: turn it OFF, then run: bash ~/bin/inps-health.sh $SITE --normal  and do the signed-in browser check."
  echo "When happy: bash ~/bin/civi-patch.sh $SITE $VER finalize   (frees ~190 MB of old code)";;
rollback)
  SRC=${4:-}
  OLDV=$(sed -n 's/^oldver=//p' "$OC/CURRENT" 2>/dev/null | head -1)
  if [ -d "$SRC" ]; then OLDV=$(cat "$SRC/oldver.txt" 2>/dev/null); DBSRC=$SRC/civicrm.sql.gz; elif [ "$SRC" = - ]; then DBSRC=-; else DBSRC=$SNAP/civicrm.sql.gz; fi
  [ "$DBSRC" = - ] || [ -s "$DBSRC" ] || die "no DB source ($DBSRC). Use: rollback <folder with civicrm.sql.gz>, or from the Mac: inps-restore-offsite.sh $SITE <backup folder>"
  [[ "$OLDV" =~ ^6\.[0-9]+\.[0-9]+$ ]] || OLDV=$(cat "$SNAP/oldver.txt" 2>/dev/null)
  echo "This puts back ${OLDV:-the previous} code and the $CIVIDB database from ${DBSRC/#$H/~}"
  if [ "${ROLLBACK_YES:-}" = 1 ]; then a=ROLLBACK; else read -r -p "Type ROLLBACK to continue: " a; fi; [ "$a" = ROLLBACK ] || die "cancelled"
  restore_code "$SRC"
  restore_db_from "$DBSRC"; clear_tc
  echo "== $(ver)"; echo "OK rolled back. Check the site (and turn maintenance mode off only after the checks pass).";;
finalize)
  P=$(sed -n 's/^path=//p' "$OC/CURRENT" 2>/dev/null | head -1)
  echo "This REMOVES from Acorn: old code $P and other copies under $OC; and the DB snapshot $SNAP"
  du -sh "$OC" "$SNAP" 2>/dev/null
  [ "$(codever)" = "$VER" ] || die "installed code is $(codever), not $VER"
  read -r -p "Type FINALIZE to delete them (the full backup stays on the Mac): " a; [ "$a" = FINALIZE ] || die "cancelled"
  rm -rf "$OC" "$SNAP"; echo "OK removed";;
*) echo "usage: bash ~/bin/civi-patch.sh staging|live <version> status|swap|db|check|promote|rollback [folder|-]|finalize|backup-local [lean]";;
esac
