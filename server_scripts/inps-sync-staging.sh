#!/bin/bash
# inps-sync-staging.sh - refresh STAGING from LIVE, in place. Replaces ~/clone.sh.
#   * reads live only; writes only staging (guarded: every DB write goes to a *staging DB)
#   * NO staging snapshot of any kind (the 5 GB Acorn quota cannot hold it); staging is disposable
#   * files: live -> staging overwritten in place + files that no longer exist on live are removed (rsync --delete
#     semantics; Acorn has no rsync, so tar + sorted file lists are used). No temp copy of the tree.
#   * databases: mysqldump live | strip DEFINER | mysql staging (nothing written to disk), after a dry dump test
#   * then staging's own settings are re-applied and ASSERTED so staging can never point at live
# Usage: bash ~/bin/inps-sync-staging.sh check    (read-only report, changes nothing)
#        bash ~/bin/inps-sync-staging.sh run
set -uo pipefail
H=/home/idaho997
. "$H/bin/inps-common.sh" 2>/dev/null || . "$(dirname "$(readlink -f "$0")")/inps-common.sh"
MODE=${1:-check}; TS=$(date +%Y%m%d-%H%M%S)
LIVE=$LIVE_ROOT; STG=$STG_ROOT
LIVE_URL=https://idahonativeplants.org; STG_URL=https://stagingtestupgrades.idahonativeplants.org
LCNF=$H/.inps-live.cnf; SCNF=$H/.inps-staging.cnf
W=$H/inps-clone/sync-$TS; KEEP=$W/keep
log(){ echo "[$(date +%H:%M:%S)] $*"; }
fail(){ echo "STOP: $*"; exit 1; }
cleanup(){ rm -f "$LCNF" "$LCNF.wp" "$SCNF" "$SCNF.wp" "$H/.inps-live.names" "$H/.inps-staging.names"; rm -rf "$W/lists"; rm -f "$W/fixsettings.php"; rmdir "$KEEP" "$W" 2>/dev/null; }
trap cleanup EXIT
[ "$MODE" = check ] || [ "$MODE" = run ] || fail "usage: inps-sync-staging.sh check|run"
exec 9>"$H/.inps-sync.lock"; flock -n 9 || fail "another sync is running"
mkdir -p "$W/lists" "$KEEP"; chmod 700 "$W" "$KEEP"

# ---- credentials: from each site's own config, never printed ----
inps_set_site live;    guard; mkcnf; L_PL=$PL; LWP="$WP"; L_CIVIDB=$CIVIDB; L_WPDB=$WPDB
inps_set_site staging; guard; mkcnf; S_PL=$PL; SWP="$WP"; S_CIVIDB=$CIVIDB; S_WPDB=$WPDB
[ "$L_CIVIDB" = idaho997_civicrm ] && [ "$L_WPDB" = idaho997_wpinps ] || fail "unexpected live DB names"
[ "$S_CIVIDB" = idaho997_civicrmstaging ] && [ "$S_WPDB" = idaho997_wpstaging ] || fail "unexpected staging DB names"
# write guard: only staging DBs
swrite(){ local c=$1 db=$2; case "$db" in *staging) mysql --defaults-file="$c" "$db";; *) echo "ABORT: write to non-staging $db" >&2; return 1;; esac; }
q(){ mysql --defaults-file="$1" -N "$2" -e "$3"; }

log "connect test"
q "$LCNF" "$L_CIVIDB" "SELECT CONCAT('live civicrm db version ',version) FROM civicrm_domain LIMIT 1" || fail "live civicrm DB"
q "$SCNF" "$S_CIVIDB" "SELECT CONCAT('staging civicrm db version ',version) FROM civicrm_domain LIMIT 1" || fail "staging civicrm DB"
q "$LCNF.wp" "$L_WPDB" "SELECT 'live wp ok'" >/dev/null || fail "live wp DB"; q "$SCNF.wp" "$S_WPDB" "SELECT 'staging wp ok'" >/dev/null || fail "staging wp DB"
HAVE_AUTH=1; grep -qE '^\s*(AuthName|AuthType|AuthUserFile|require valid-user)' "$STG/.htaccess" || { HAVE_AUTH=0; echo "WARNING: staging .htaccess has NO HTTP basic-auth block: staging (a copy of the member data) is reachable without a password. Not changed by this script."; }
LCODE=$(code_version_of "$L_PL/civicrm"); SCODE=$(code_version_of "$S_PL/civicrm"); echo "code: live $LCODE, staging $SCODE"

# ---- file lists (NUL-separated, sorted) ----
PROT='^\./(wp-config\.php|\.htaccess|error_log)$|/error_log$|^\./wp-content/plugins/civicrm\.settings\.php$|^\./wp-content/plugins/civicrm/civicrm\.settings\.php$|^\./wp-content/mu-plugins/zz-staging-safety\.php$|/templates_c/|^\./wp-content/cache/'
( cd "$LIVE" && find . \( -type f -o -type l \) -print0 | LC_ALL=C sort -z ) > "$W/lists/live.f"
( cd "$STG"  && find . \( -type f -o -type l \) -print0 | LC_ALL=C sort -z ) > "$W/lists/stg.f"
( cd "$LIVE" && find . -type d -print0 | LC_ALL=C sort -z ) > "$W/lists/live.d"
( cd "$STG"  && find . -type d -print0 | LC_ALL=C sort -z ) > "$W/lists/stg.d"
[ "$(tr -cd '\0' < "$W/lists/live.f" | wc -c)" -gt 1000 ] || fail "live file list suspiciously short"
LC_ALL=C comm -z -13 "$W/lists/live.f" "$W/lists/stg.f" | grep -zvE "$PROT" > "$W/lists/del.f"
LC_ALL=C comm -z -13 "$W/lists/live.d" "$W/lists/stg.d" | grep -zvE '/templates_c|^\./wp-content/cache' | LC_ALL=C sort -zr > "$W/lists/del.d"
ND=$(tr -cd '\0' < "$W/lists/del.f" | wc -c); NDD=$(tr -cd '\0' < "$W/lists/del.d" | wc -c)
echo "staging-only files to remove: $ND, staging-only empty dirs: $NDD"
[ "$ND" -lt 20000 ] || fail "refusing to delete $ND files from staging (looks wrong)"

if [ "$MODE" = check ]; then
  U=$(used_kb); echo "disk now: $((U/1024)) MB of $((QUOTA_KB/1024)) MB"
  [ "$ND" -gt 0 ] && { echo "sample of files that would be removed:"; tr '\0' '\n' < "$W/lists/del.f" | head -10; }
  log "CHECK OK, nothing changed"; exit 0
fi

need_space 300000
# dry dump test (schema only) so a broken live dump cannot leave staging empty
n=$(mysqldump --defaults-file="$LCNF" --no-data --routines --triggers "$L_CIVIDB" | wc -c) || fail "dry dump of $L_CIVIDB failed"; [ "$n" -gt 10000 ] || fail "dry dump of $L_CIVIDB too small"
n=$(mysqldump --defaults-file="$LCNF.wp" --no-data --routines --triggers "$L_WPDB" | wc -c) || fail "dry dump of $L_WPDB failed"; [ "$n" -gt 10000 ] || fail "dry dump of $L_WPDB too small"

log "1/7 keep staging-only files (small, in $KEEP)"
for f in wp-config.php .htaccess wp-content/plugins/civicrm.settings.php wp-content/plugins/civicrm/civicrm.settings.php wp-content/mu-plugins/zz-staging-safety.php; do
  [ -f "$STG/$f" ] && { mkdir -p "$KEEP/$(dirname "$f")"; cp -p "$STG/$f" "$KEEP/$f"; }
done
[ -f "$KEEP/wp-config.php" ] && [ -f "$KEEP/wp-content/plugins/civicrm/civicrm.settings.php" ] || fail "staging config files missing"

log "2/7 files: remove staging-only files, copy live over staging in place (no snapshot)"
[ "$ND" -gt 0 ] && xargs -0 -a "$W/lists/del.f" rm -f --
[ "$NDD" -gt 0 ] && xargs -0 -a "$W/lists/del.d" -I{} rmdir "$STG/{}" 2>/dev/null
tar -C "$LIVE" -cf - --exclude=./wp-config.php --exclude=./.htaccess --exclude=error_log \
    --exclude=./wp-content/plugins/civicrm.settings.php --exclude=./wp-content/plugins/civicrm/civicrm.settings.php \
    --exclude='./wp-content/plugins/files/civicrm/templates_c/*' --exclude='./wp-content/uploads/civicrm/templates_c/*' --exclude='./wp-content/cache/*' . \
  | tar -C "$STG" -xpf - --overwrite
rc=("${PIPESTATUS[@]}"); [ "${rc[0]}" -le 1 ] && [ "${rc[1]}" = 0 ] || fail "file copy failed (tar exit ${rc[*]})"

log "3/7 databases: live -> staging (pipe, DEFINER stripped)"
syncdb(){ # <live cnf> <live db> <staging cnf> <staging db>
  local lc=$1 ld=$2 sc=$3 sd=$4 a b rc
  case "$sd" in *staging) ;; *) fail "write guard: $sd";; esac
  dropall "$sc" "$sd" || fail "could not empty staging $sd"
  mysqldump --defaults-file="$lc" --single-transaction --quick --routines --triggers "$ld" | strip_definer | swrite "$sc" "$sd"
  rc=("${PIPESTATUS[@]}"); [ "${rc[0]}${rc[1]}${rc[2]}" = 000 ] || fail "import into $sd failed (exit ${rc[*]}); staging DB is incomplete, just re-run"
  a=$(q "$lc" "$ld" "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema=DATABASE()"); b=$(q "$sc" "$sd" "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema=DATABASE()")
  echo "   $sd: $b tables (live $a)"; [ "$a" = "$b" ] || fail "table count differs for $sd"
}
syncdb "$LCNF" "$L_CIVIDB" "$SCNF" "$S_CIVIDB"
syncdb "$LCNF.wp" "$L_WPDB" "$SCNF.wp" "$S_WPDB"

log "4/7 staging's own config files back in place"
cp -p "$KEEP/wp-config.php" "$STG/wp-config.php"
cp -p "$KEEP/wp-content/plugins/civicrm/civicrm.settings.php" "$STG/wp-content/plugins/civicrm/civicrm.settings.php"
cp -p "$STG/wp-content/plugins/civicrm/civicrm.settings.php" "$STG/wp-content/plugins/civicrm.settings.php"   # outer copy = inner, so a stale outer file cannot mislead tools
{ grep -E '^\s*(AuthName|AuthType|AuthGroupFile|AuthUserFile|require valid-user|ErrorDocument 401)' "$KEEP/.htaccess"; echo; cat "$LIVE/.htaccess"; } > "$STG/.htaccess"
if [ $HAVE_AUTH = 1 ]; then grep -q AuthUserFile "$STG/.htaccess" || fail "staging auth lost from .htaccess"; fi
LP=$(sed -n "s/^\\\$table_prefix *= *'\\(.*\\)'.*/\\1/p" "$LIVE/wp-config.php" | head -1); SP=$(sed -n "s/^\\\$table_prefix *= *'\\(.*\\)'.*/\\1/p" "$STG/wp-config.php" | head -1)
[ -n "$LP" ] || fail "cannot read live table prefix"; [ "$LP" = "$SP" ] || { sed -i -E "s/^\\\$table_prefix\s*=.*/\$table_prefix = '$LP';/" "$STG/wp-config.php"; echo "   staging table prefix set to $LP"; }

log "5/7 staging safety: no outgoing mail, test payments, jobs off, noindex"
mkdir -p "$STG/wp-content/mu-plugins"
if [ -f "$KEEP/wp-content/mu-plugins/zz-staging-safety.php" ]; then cp -p "$KEEP/wp-content/mu-plugins/zz-staging-safety.php" "$STG/wp-content/mu-plugins/"; else
cat > "$STG/wp-content/mu-plugins/zz-staging-safety.php" <<'PHPX'
<?php
// STAGING ONLY: block all outgoing WordPress mail.
add_filter('pre_wp_mail', '__return_false');
PHPX
fi
grep -q 'STAGING SAFETY' "$STG/wp-content/plugins/civicrm/civicrm.settings.php" || cat >> "$STG/wp-content/plugins/civicrm/civicrm.settings.php" <<'PHPX'

// STAGING SAFETY: CiviCRM outbound mail disabled.
global $civicrm_setting;
$civicrm_setting['domain']['mailing_backend'] = ['outBound_option' => 2];
PHPX
cp -p "$STG/wp-content/plugins/civicrm/civicrm.settings.php" "$STG/wp-content/plugins/civicrm.settings.php"
echo "UPDATE civicrm_job SET is_active=0;
UPDATE civicrm_payment_processor l JOIN civicrm_payment_processor t ON t.name=l.name AND t.domain_id=l.domain_id AND t.is_test=1
 SET l.user_name=t.user_name,l.password=t.password,l.signature=t.signature,l.subject=t.subject,l.url_site=t.url_site,l.url_api=t.url_api,l.url_recur=t.url_recur,l.url_button=t.url_button
 WHERE l.is_test=0;
DELETE FROM civicrm_cache;" | swrite "$SCNF" "$S_CIVIDB" || fail "staging civicrm safety SQL failed"
cat > "$W/fixsettings.php" <<'PHPX'
<?php
$c=parse_ini_file($argv[1]); $db=new mysqli($c["host"],$c["user"],$c["password"],$argv[2]);
$r=$db->query("SELECT id,value FROM civicrm_setting WHERE value LIKE '%idahonativeplants.org%'");
$from=["https://idahonativeplants.org","http://idahonativeplants.org","/domains/idahonativeplants.org/"];
$to=["https://stagingtestupgrades.idahonativeplants.org","https://stagingtestupgrades.idahonativeplants.org","/domains/stagingtestupgrades.idahonativeplants.org/"];
$f=function($x) use (&$f,$from,$to){ if(is_array($x)) return array_map($f,$x); return is_string($x)? str_replace($from,$to,$x):$x; };
$n=0; while($row=$r->fetch_assoc()){ $v=@unserialize($row["value"]); if($v===false) continue;
  $new=serialize($f($v)); if($new===$row["value"]) continue; $st=$db->prepare("UPDATE civicrm_setting SET value=? WHERE id=?"); $st->bind_param("si",$new,$row["id"]); $st->execute(); $n++; }
echo "   civicrm_setting rows rewritten for staging: $n\n";
PHPX
php "$W/fixsettings.php" "$SCNF" "$S_CIVIDB" || fail "fixsettings failed"

log "6/7 WordPress URLs/paths -> staging, noindex"
SWPC="php $WPCLI --path=$STG --skip-plugins --skip-themes"
$SWPC search-replace "$LIVE_URL" "$STG_URL" --all-tables-with-prefix --precise --report-changed-only
$SWPC search-replace "http://idahonativeplants.org" "$STG_URL" --all-tables-with-prefix --precise --report-changed-only
$SWPC search-replace "/domains/idahonativeplants.org/" "/domains/stagingtestupgrades.idahonativeplants.org/" --all-tables-with-prefix --precise --report-changed-only
$SWPC option update blog_public 0
clear_tc

log "7/7 ASSERT staging cannot reach live"
inps_set_site staging; guard                                   # inner settings: staging DBs only, no live url/path
bad=0; chk(){ if [ "$2" = "$3" ]; then echo "   ok: $1"; else echo "   FAIL: $1 (got '$2', want '$3')"; bad=1; fi; }
chk "wp-config DB_NAME"        "$(sed -n "s/.*define( *'DB_NAME', *'\\([^']*\\)'.*/\\1/p" "$STG/wp-config.php" | head -1)" idaho997_wpstaging
chk "wp-config DB_USER"        "$(sed -n "s/.*define( *'DB_USER', *'\\([^']*\\)'.*/\\1/p" "$STG/wp-config.php" | head -1)" idaho997_wpstaging
chk "WP siteurl"               "$($SWPC option get siteurl 2>/dev/null | tail -1)" "$STG_URL"
chk "WP home"                  "$($SWPC option get home 2>/dev/null | tail -1)" "$STG_URL"
chk "blog_public"              "$($SWPC option get blog_public 2>/dev/null | tail -1)" 0
chk "civicrm settings rows still naming live URL/path" "$(q "$SCNF" "$S_CIVIDB" "SELECT COUNT(*) FROM civicrm_setting WHERE value LIKE '%https://idahonativeplants.org%' OR value LIKE '%/domains/idahonativeplants.org/%'")" 0
chk "active scheduled jobs"    "$(q "$SCNF" "$S_CIVIDB" "SELECT COUNT(*) FROM civicrm_job WHERE is_active=1")" 0
chk "CiviCRM outbound mail disabled in settings file" "$(grep -c 'outBound_option. => 2' "$STG/wp-content/plugins/civicrm/civicrm.settings.php")" 1
chk "mu-plugin mail block present" "$(grep -c pre_wp_mail "$STG/wp-content/mu-plugins/zz-staging-safety.php")" 1
chk "staging HTTP auth kept as before (had auth: $HAVE_AUTH)" "$(grep -q AuthUserFile "$STG/.htaccess" && echo 1 || echo 0)" "$HAVE_AUTH"
[ $bad = 0 ] || fail "staging isolation assertions failed (see above). Do not use staging until fixed."

echo "== result: staging WP $($SWPC core version 2>/dev/null | tail -1); code live $LCODE -> staging $(code_version_of "$S_PL/civicrm"); civicrm db version live $(q "$LCNF" "$L_CIVIDB" "SELECT version FROM civicrm_domain LIMIT 1") staging $(q "$SCNF" "$S_CIVIDB" "SELECT version FROM civicrm_domain LIMIT 1")"
rm -rf "$KEEP"
log "DONE. Staging is a fresh copy of live (no snapshot kept). Next: civi-patch.sh staging <ver> promote"
