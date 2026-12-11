#!/bin/bash
# INPS post-change health check (read-only).
# Usage: bash ~/bin/inps-health.sh live|staging [--maintenance|--normal]
#   (default)       auto-detect LightStart/wp-maintenance-mode (WP option wpmm_settings, general.status 1 = ON)
#   --maintenance   expect maintenance mode: public pages must answer 503 (that is OK, not a failure)
#   --normal        expect a normally served site: public pages must answer 200
# Always checked: disk, /tmp, empty CiviCRM cache/asset files, CiviCRM boot (code version == DB version, contacts),
# generated JS/CSS assets, new PHP fatals. Exit 0 = healthy.
H=/home/idaho997
SITE=${1:-live}; FLAG=${2:-auto}
. "$H/bin/inps-common.sh" 2>/dev/null || . "$(dirname "$(readlink -f "$0")")/inps-common.sh"
inps_set_site "$SITE" || { echo "usage: inps-health.sh live|staging [--maintenance|--normal]"; exit 1; }
R=$ROOT; F=$R/wp-content/plugins/files/civicrm; fail=0
bad(){ echo "FAIL: $*"; fail=1; }; ok(){ echo "ok:   $*"; }; note(){ echo "note: $*"; }

case "$FLAG" in
  --maintenance) MAINT=1;; --normal) MAINT=0;;
  auto|"") MAINT=$(maint_state); [[ "$MAINT" =~ ^[01]$ ]] || { bad "could not read maintenance status (wpmm_settings)"; MAINT=0; };;
  *) echo "usage: inps-health.sh live|staging [--maintenance|--normal]"; exit 1;;
esac
[ "$MAINT" = 1 ] && note "MAINTENANCE MODE: public pages are expected to answer 503" || note "normal mode: public pages are expected to answer 200"
[ "$FLAG" != auto ] && [ "$FLAG" != "" ] && { A=$(maint_state); [ "$A" = "$MAINT" ] || note "forced $FLAG but the site actually reports maintenance=$A"; }

U=$(used_kb); G=$(awk "BEGIN{printf \"%.1f\", $U/1048576}")
if [ "$U" -gt 5085593 ]; then bad "disk $G GB of 5 GB (over 4.85: the account is about to hit its limit)"; elif [ "$U" -gt 4718592 ]; then ok "disk $G GB of 5 GB"; note "disk is over 4.5 GB: free space soon (old code copies in ~/inps-backups/oldcode-*, old backups, old zips in ~/inps-clone)"; else ok "disk $G GB of 5 GB"; fi
T=$(mktemp /tmp/inps-health.XXXXXX 2>/dev/null) && { echo x > "$T" && rm -f "$T" && ok "/tmp writable"; } || bad "cannot write /tmp"
Z=$(find $F/persist $F/templates_c -type f -size 0 \( -name "*.js" -o -name "*.css" -o -name "*.php" -o -name "*.json" \) 2>/dev/null | wc -l)
[ "$Z" -eq 0 ] && ok "no empty CiviCRM cache/asset files" || bad "$Z empty CiviCRM cache/asset files (run cache flush)"
V=$($WP eval 'civicrm_initialize(); echo CRM_Utils_System::version()," ",CRM_Core_BAO_Domain::version()," ",CRM_Core_DAO::singleValueQuery("SELECT COUNT(*) FROM civicrm_contact");' 2>&1 | tail -1)
if [[ "$V" =~ ^(6\.[0-9]+\.[0-9]+)\ ([0-9]+\.[0-9]+\.[0-9]+)\ ([0-9]+)$ ]]; then
  ok "CiviCRM boots (code ${BASH_REMATCH[1]}, db ${BASH_REMATCH[2]}, contacts ${BASH_REMATCH[3]})"
  [ "${BASH_REMATCH[1]}" = "${BASH_REMATCH[2]}" ] || bad "CiviCRM code ${BASH_REMATCH[1]} != database ${BASH_REMATCH[2]} (upgrade not finished, or half-rolled-back)"
else bad "CiviCRM bootstrap: $V"; fi

TMP=$H/.inps-health.$$; trap 'rm -f "$TMP"' EXIT
for u in / /go-here-now/ "/civicrm/?civiwp=CiviCRM&q=civicrm/contribute/transact&reset=1&id=7" "/civicrm/?civiwp=CiviCRM&q=civicrm/contribute/transact&reset=1&id=13"; do
  c=$(curl -s -o "$TMP" -w "%{http_code} %{time_total}" -m 30 "https://$HOSTN$u"); code=${c%% *}
  if [ "$MAINT" = 1 ]; then
    if [ "$code" = 503 ]; then ok "page $u $c (503 = maintenance page, expected)"
    elif [ "$code" = 200 ]; then note "page $u answered 200 although maintenance is ON (maintenance page may be configured as 200, or this URL is exempt)"
    else bad "page $u $c (expected 503 during maintenance)"; fi
  else
    if [ "$code" = 200 ] && ! grep -qiE "fatal error|database error|disk quota|Sorry, due to an error" "$TMP"; then ok "page $u $c"; else bad "page $u $c"; fi
  fi
done
# generated JS assets: from the page HTML in normal mode, from the file system in maintenance mode (pages are not served)
if [ "$MAINT" = 1 ]; then
  n=0
  for f in $(find $F/persist/contribute/dyn -maxdepth 1 -type f \( -name "*.js" -o -name "*.css" -o -name "*.json" \) 2>/dev/null | head -20); do
    n=$((n+1)); b=$(basename "$f"); s=$(curl -s -o /dev/null -w "%{http_code} %{size_download}" -m 20 "https://$HOSTN/wp-content/plugins/files/civicrm/persist/contribute/dyn/$b")
    [ "${s%% *}" = 200 ] && [ "${s##* }" -gt 0 ] && ok "asset $b $s" || bad "asset $b $s"
  done
  [ $n -gt 0 ] || note "no generated contribute assets on disk yet (they are created on first page view)"
else
  for a in $(grep -oE "https://[^\"']*/persist/contribute/dyn/[^\"'?]*" "$TMP" | sort -u); do
    s=$(curl -s -o /dev/null -w "%{http_code} %{size_download}" -m 20 "$a"); [ "${s%% *}" = 200 ] && [ "${s##* }" -gt 0 ] && ok "asset $(basename $a) $s" || bad "asset $a $s"
  done
fi
N=$(find $R -maxdepth 3 -name error_log -mmin -60 -exec grep -l "PHP Fatal" {} + 2>/dev/null | wc -l)
[ "$N" -eq 0 ] && ok "no new PHP fatals in the last hour" || bad "PHP fatal in a recent error_log"
[ $fail = 0 ] && echo "HEALTH OK ($SITE$([ "$MAINT" = 1 ] && echo ', maintenance mode ON'))" || echo "HEALTH PROBLEMS ($SITE)"; exit $fail
