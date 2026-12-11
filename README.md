# inps_updates

Non-secret helper files for the INPS site (idahonativeplants.org). Never put passwords, tokens or DB credentials here.

* `php_files/` + `MANIFEST` - PHP helpers, pulled on the server with `bash ~/bin/getfiles.sh`
* `server_scripts/` + `MANIFEST` - Acorn scripts, pulled into `~/bin` with `bash ~/bin/getfiles.sh scripts`
  (`GETFILES_REF=<commit sha>` skips GitHub's raw-cache lag right after a push)
* `mac_scripts/` + `MANIFEST` - run on Ed's Mac (`~/bin`)

## Upgrade flow (backups never touch Acorn's 5 GB)

1. Mac: `inps-backup-offsite.sh live` - streams DBs (DEFINER stripped), plugin code and files to `~/INPS-backups/<ts>-live/`, verifies them,
   then writes a tiny `~/inps-backups/OFFSITE-live.txt` marker on Acorn. `civi-patch.sh` needs a marker < 90 minutes old.
2. Server: `inps-sync-staging.sh check|run` (live -> staging in place, no snapshot, staging settings re-asserted),
   then `civi-patch.sh staging <ver> promote`, then `inps-health.sh staging`, then the signed-in browser check.
3. Live: maintenance mode ON, Mac backup of live again (marker must be fresh), `civi-patch.sh live <ver> promote`.
   `promote` = ~8 MB local DB snapshot + swap + db + check + health; any failure triggers an automatic rollback.
   `inps-health.sh` auto-detects maintenance mode (503 on public pages is OK then). Turn maintenance OFF, run
   `inps-health.sh live --normal`, do the browser check, then `civi-patch.sh live <ver> finalize` to free the old code copy.
4. Restore from the Mac: `inps-restore-offsite.sh live|staging <backup dir> [--wp] [--code]` (piped SQL, DEFINER stripped, verified).

| file | where | purpose |
|---|---|---|
| `inps-common.sh` | server | shared helpers (sourced) |
| `inps-stream.sh` | server | streams backups to stdout / restores from stdin |
| `civi-patch.sh` | server | swap / db / check / promote / rollback / finalize |
| `inps-health.sh` | server | health check, maintenance-aware |
| `inps-sync-staging.sh` | server | replaces `clone.sh` |
| `inps-backup-offsite.sh`, `inps-restore-offsite.sh` | Mac | off-server backup and restore |
