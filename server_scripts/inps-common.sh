#!/bin/bash
# inps-common.sh - shared helpers for the INPS server scripts (Acorn). SOURCE this file, do not run it.
# Holds NO secrets. DB credentials are read at run time from the sites' own config files into
# short-lived 0600 option files that are removed on exit.
H=/home/idaho997
WPCLI=$H/inps-clone/wp-cli.phar          # WP-CLI 2.12.0. NEVER use $H/wp-cli.phar (broken on PHP 8.4)
BK=$H/inps-backups
LIVE_ROOT=$H/domains/idahonativeplants.org/public_html
STG_ROOT=$H/domains/stagingtestupgrades.idahonativeplants.org/public_html
QUOTA_KB=5242880                          # Acorn account limit: 5 GB

inps_set_site(){
  case "${1:-}" in
    live)    SITE=live;    ROOT=$LIVE_ROOT; CIVIDB=idaho997_civicrm;        WPDB=idaho997_wpinps;    HOSTN=idahonativeplants.org;;
    staging) SITE=staging; ROOT=$STG_ROOT;  CIVIDB=idaho997_civicrmstaging; WPDB=idaho997_wpstaging; HOSTN=stagingtestupgrades.idahonativeplants.org;;
    *) return 1;;
  esac
  PL=$ROOT/wp-content/plugins
  WP="php $WPCLI --path=$ROOT"
  CNF=$H/.inps-$SITE.cnf                  # civicrm DB option file ($CNF.wp = wordpress DB)
}

die(){ echo "STOP: $*" >&2; rm -f "${CNF:-/nonexistent}" "${CNF:-/nonexistent}.wp" "$H/.inps-$SITE.names" 2>/dev/null; exit 1; }
warn(){ echo "WARN: $*" >&2; }

# Remove DEFINER=`user`@`host` from a SQL dump stream (Acorn's DB user cannot create objects with a foreign
# DEFINER: ERROR 1227). Data rows (INSERT INTO ...) are never touched.
strip_definer(){ LC_ALL=C sed -E '/^INSERT INTO /!s/DEFINER=`[^`]+`@`[^`]+`//g'; }

# Version of the CiviCRM code on disk, read from the file (no WordPress boot, works in maintenance mode)
code_version_of(){ sed -n 's:.*<version_no>\(.*\)</version_no>.*:\1:p' "$1/civicrm/xml/version.xml" 2>/dev/null | head -1; }
code_version(){ code_version_of "$PL/civicrm"; }

# Inner settings file is the one WordPress loads: wp-content/plugins/civicrm/civicrm.settings.php
inner_settings(){ echo "$PL/civicrm/civicrm.settings.php"; }

guard(){
  local f; f=$(inner_settings)
  [ -f "$f" ] || die "inner settings file missing: $f"
  grep -E "^[[:space:]]*define\([[:space:]]*'CIVICRM_DSN'" "$f" | grep -q "/$CIVIDB?" || die "inner settings do not point at $CIVIDB"
  if [ "$SITE" = live ]; then
    grep -q "staging" "$f" && die "live settings mention staging"
  else
    # staging must never reference the live databases, live URL or live paths
    grep -vE '^[[:space:]]*(//|\*|#|/\*)' "$f" | grep -qE "idaho997_(civicrm|wpinps)[?'\"/ ]|https?://idahonativeplants\.org|/domains/idahonativeplants\.org/" && die "staging settings reference LIVE (db/url/path): $f"
  fi
}

# Write mysql option files from the inner CiviCRM settings (civicrm DB) and wp-config.php (wordpress DB).
mkcnf(){
  CIVI_S=$(inner_settings) WP_C="$ROOT/wp-config.php" CNF_OUT="$CNF" php -r '
    $s=file_get_contents(getenv("CIVI_S")); $w=file_get_contents(getenv("WP_C")); $o=getenv("CNF_OUT");
    if(!preg_match("#^[ \\t]*define\\(\\s*.CIVICRM_DSN.\\s*,\\s*.mysql(?:i)?://([^:]+):([^@]*)@([^/]+)/([^?\\x27\"]+)#m",$s,$m)){fwrite(STDERR,"no civicrm DSN\n");exit(1);}
    $q=function($p){return "\"".addcslashes($p,"\\\"")."\"";};
    file_put_contents($o,"[client]\nuser=".$m[1]."\npassword=".$q(urldecode($m[2]))."\nhost=".$m[3]."\n");
    $v=[];
    foreach(["DB_NAME","DB_USER","DB_PASSWORD","DB_HOST"] as $k){ preg_match("#define\\(\\s*.".$k.".\\s*,\\s*([\\x27\"])(.*?)\\1#",$w,$x); $v[$k]=$x[2]??""; }
    file_put_contents($o.".wp","[client]\nuser=".$v["DB_USER"]."\npassword=".$q($v["DB_PASSWORD"])."\nhost=".$v["DB_HOST"]."\n");
    echo "CIVIDB=".$m[4]."\nWPDB=".$v["DB_NAME"]."\n";
  ' > "$H/.inps-$SITE.names" || die "could not read DB settings"
  chmod 600 "$CNF" "$CNF.wp" 2>/dev/null
  grep -qx "CIVIDB=$CIVIDB" "$H/.inps-$SITE.names" || die "civicrm DB is not $CIVIDB"
  grep -qx "WPDB=$WPDB" "$H/.inps-$SITE.names" || die "wordpress DB is not $WPDB"
  rm -f "$H/.inps-$SITE.names"
}
rmcnf(){ rm -f "$CNF" "$CNF.wp" "$H/.inps-$SITE.names" 2>/dev/null; }

# Does the live-site maintenance plugin (LightStart / wp-maintenance-mode) say it is ON?  prints 1 or 0
maint_state(){
  local r; r=$($WP eval '$o=get_option("wpmm_settings"); echo (is_array($o) && !empty($o["general"]["status"])) ? "MAINT=1" : "MAINT=0";' 2>/dev/null | grep -o 'MAINT=[01]' | tail -1)
  echo "${r#MAINT=}"
}

clear_tc(){ rm -rf "$PL"/files/civicrm/templates_c/* "$ROOT"/wp-content/uploads/civicrm/templates_c/* 2>/dev/null; }

used_kb(){ du -sk "$H" 2>/dev/null | cut -f1; }
# need_space <kb>: refuse if the account would pass (quota - margin). Margin default 250 MB; SPACE_MARGIN_MB=<n> overrides.
need_space(){
  local u; u=$(used_kb); [ -n "$u" ] || die "cannot measure disk usage"
  local m=$(( ${SPACE_MARGIN_MB:-250} * 1024 ))
  [ $(( u + $1 )) -lt $(( QUOTA_KB - m )) ] || die "not enough room under the 5 GB quota: used $((u/1024)) MB, need $(( $1/1024 )) MB more (+$((m/1024)) MB margin). Free space first (see: du -sh ~/inps-backups/* ~/inps-clone/*.zip)"
}

# key=value stats of a database, for before/after comparison. args: <option-file> <db> [civicrm]
dbstats(){
  local c=$1 d=$2
  mysql --defaults-file="$c" -N "$d" -e "
    SELECT CONCAT('tables=',COUNT(*))   FROM information_schema.tables   WHERE table_schema=DATABASE() AND table_type='BASE TABLE';
    SELECT CONCAT('views=',COUNT(*))    FROM information_schema.tables   WHERE table_schema=DATABASE() AND table_type='VIEW';
    SELECT CONCAT('triggers=',COUNT(*)) FROM information_schema.triggers WHERE trigger_schema=DATABASE();
    SELECT CONCAT('routines=',COUNT(*)) FROM information_schema.routines WHERE routine_schema=DATABASE() AND SUBSTRING_INDEX(definer,'@',1)=SUBSTRING_INDEX(CURRENT_USER(),'@',1);
    SELECT CONCAT('routines_foreign=',COUNT(*)) FROM information_schema.routines WHERE routine_schema=DATABASE() AND SUBSTRING_INDEX(definer,'@',1)<>SUBSTRING_INDEX(CURRENT_USER(),'@',1);" 2>&1 || echo "stats_error=1"
  if [ "${3:-}" = civicrm ]; then
    mysql --defaults-file="$c" -N "$d" -e "SELECT CONCAT('domain_version=',version) FROM civicrm_domain LIMIT 1;" 2>/dev/null || echo "domain_version=NONE"
    mysql --defaults-file="$c" -N "$d" -e "SELECT CONCAT('contacts=',COUNT(*)) FROM civicrm_contact;" 2>/dev/null || echo "contacts=NONE"
  fi
}

# Drop every table, view and routine in a DB by piping the SQL on stdin (never "mysql -e '... source ...'").
dropall(){
  local c=$1 d=$2 views tabs rout
  views=$(mysql --defaults-file="$c" -N "$d" -e "SELECT CONCAT('DROP VIEW IF EXISTS \`',table_name,'\`;') FROM information_schema.tables WHERE table_schema=DATABASE() AND table_type='VIEW'") || return 1
  tabs=$(mysql --defaults-file="$c" -N "$d" -e "SELECT CONCAT('DROP TABLE IF EXISTS \`',table_name,'\`;') FROM information_schema.tables WHERE table_schema=DATABASE() AND table_type='BASE TABLE'") || return 1
  rout=$(mysql --defaults-file="$c" -N "$d" -e "SELECT CONCAT('DROP ',routine_type,' IF EXISTS \`',routine_name,'\`;') FROM information_schema.routines WHERE routine_schema=DATABASE()") || return 1
  printf 'SET FOREIGN_KEY_CHECKS=0;\n%s\n%s\n%s\nSET FOREIGN_KEY_CHECKS=1;\n' "$views" "$tabs" "$rout" | mysql --defaults-file="$c" "$d"
}

# Fresh off-server backup marker check. Echo nothing; return 0 if OFFSITE-<site>.txt is status=ok, <90 min old, and
# was taken of the CiviCRM version now on disk.
offsite_fresh(){
  local f=$BK/OFFSITE-$SITE.txt ep now cv
  [ -s "$f" ] || return 1
  grep -qx 'status=ok' "$f" || return 1
  ep=$(sed -n 's/^epoch=//p' "$f" | head -1); now=$(date +%s)
  [[ "$ep" =~ ^[0-9]+$ ]] || return 1
  [ $(( now - ep )) -le 5400 ] || return 1
  cv=$(sed -n 's/^code_version=//p' "$f" | head -1)
  [ "$cv" = "$(code_version)" ] || return 1
  return 0
}

# mysqldump of one DB to stdout, DEFINER NOT yet stripped (pipe through strip_definer). Routines whose DEFINER is another
# MySQL user (e.g. live's civicrm_strip_non_numeric, re-created by the cPanel user in the Dec 10 manual restore) cannot be
# read by the app user: mysqldump --routines would abort with exit 2 and TRUNCATE the dump. Those are skipped with a NOTE;
# CiviCRM re-creates the function itself (System.flush triggers=1, see ensure_sql_function).
# usage: civi_dump <option-file> <db> [extra mysqldump flags]
civi_dump(){
  local c=$1 d=$2; shift 2; local foreign flags="--single-transaction --quick --triggers"
  foreign=$(mysql --defaults-file="$c" -N "$d" -e "SELECT GROUP_CONCAT(routine_name) FROM information_schema.routines WHERE routine_schema=DATABASE() AND SUBSTRING_INDEX(definer,'@',1)<>SUBSTRING_INDEX(CURRENT_USER(),'@',1)" 2>/dev/null)
  if [ -n "$foreign" ] && [ "$foreign" != NULL ]; then
    echo "NOTE: routine(s) [$foreign] in $d have a different DEFINER and cannot be dumped by this DB user: skipped. CiviCRM re-creates them (System.flush triggers=1)." >&2
    flags="$flags --skip-routines"
  else flags="$flags --routines"; fi
  mysqldump --defaults-file="$c" $flags "$@" "$d"
}

# After a restore the civicrm_strip_non_numeric SQL function may be missing (dropall removes it; a dump taken by the app user
# may not contain it). Ask CiviCRM to rebuild triggers+functions. usage: ensure_sql_function <option-file> <db> "<wp-cli command>"
ensure_sql_function(){
  local n; n=$(mysql --defaults-file="$1" -N "$2" -e "SELECT COUNT(*) FROM information_schema.routines WHERE routine_schema=DATABASE() AND routine_name='civicrm_strip_non_numeric'" 2>/dev/null)
  [ "$n" = 1 ] && { echo "== SQL function civicrm_strip_non_numeric present"; return 0; }
  echo "== SQL function civicrm_strip_non_numeric missing: asking CiviCRM to rebuild triggers + functions"
  $3 eval 'civicrm_initialize(); civicrm_api4("System","flush",["triggers"=>TRUE,"session"=>FALSE,"checkPermissions"=>FALSE]); echo "flush-done\n";' 2>&1 | tail -2
  n=$(mysql --defaults-file="$1" -N "$2" -e "SELECT COUNT(*) FROM information_schema.routines WHERE routine_schema=DATABASE() AND routine_name='civicrm_strip_non_numeric'" 2>/dev/null)
  [ "$n" = 1 ] && echo "== function re-created" || echo "WARN: function still missing; in CiviCRM: Administer > System Settings > System Status > 'Rebuild SQL Triggers and Functions'"
}
