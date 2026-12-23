# Playbook — Backup rotation & off-site verification (quarterly)

**Goal:** prove the backup *chain* is intact: fresh snapshots, verifiable
hashes, off-box copies reachable, and (critically) that the restore drill
has been run recently. This is a 30-minute quarterly ceremony, not a fire
drill.

## Preconditions

- You are on the bastion/ops VM with read access to `$BAO_TARGET`
  (default `/mnt/backups/openbao`) and SSH to the backup server.
- Calendar: no restore drill in the last 35 days is itself a finding —
  run `playbooks/restore-drill.md` first if so.

## Steps

1. **Freshness.**
   ```bash
   ls -lt /mnt/backups/openbao/cluster/ | head -3
   ls -lt /mnt/backups/openbao/seal/    | head -3
   ```
   Newest cluster snapshot ≤ 8 days, seal ≤ 3 days (CheckMK's
   `check_openbao_backups` encodes the same thresholds; a WARN here means
   the cron broke — check `/var/log/openbao-backup.log` on the bastion and
   the cron mail/agent for the failure reason).

2. **Integrity.** Pick the newest manifest and re-verify:
   ```bash
   cd /mnt/backups/openbao/manifests && f=$(ls -1t openbao-manifest-*.txt | head -1)
   sed -n 's/.*sha256=//p' $f | while read -r sum path; do
     [ -f "$path" ] && echo "$sum" | sha256sum -c -
   done
   ```
   Any mismatch → treat as **CRIT**: the backup target is compromised or
   corrupt; re-run `openbao-backup.sh` immediately and investigate the
   storage (fsck, SMART, backup-server logs).

3. **Off-box reachability.** Confirm the backup root is NOT on any OpenBao
   host or the seal host:
   ```bash
   for h in ca-wpg-openbao-{01,02,03,04,05}.richardson.ca; do
     ssh -o BatchMode=yes root@$h "test -e /mnt/backups/openbao" \
       && echo "!! $h has the backup root mounted" || echo "ok: $h"
   done
   ```
   (If you intentionally NFS the backup root, flip the test: verify the
   backup server holds a *second* independent copy — see step 4.)

4. **Off-site copy (recommended).** A copy on the same storage as the
   originals dies with it. If you have a second location (another backup
   server, object storage, tape):
   - nightly `rsync -a --delete /mnt/backups/openbao/ backup2:/openbao/`
     (or your object-store sync), **or**
   - `rclone copy /mnt/backups/openbao remote:openbao/` with the same
     retention flags.
   - Quarterly, verify one file end-to-end: `sha256sum` both sides,
     compare. Record the result below.

5. **Key custody check (annual, combine with this).**
   - Seal Shamir shares: 3 of 5 in Bitwarden, holders confirmed (two
     named people, or one + you). No share file exists on any server —
     verify: `grep -rl "unseal" /opt/openbao-ha/bao-seal/ 2>/dev/null`
     returns nothing but the share files *if you stage them for a drill*.
   - Cluster recovery keys: 3 of 5 in Bitwarden, same check.
   - Seal root token: on the seal host only, 0600.
   - Any share found in an unexpected place: rotate the whole share set
     (`bao operator rotate-shamir-keys` on the seal; cluster:
     `bao operator rotate-recovery-keys`) and treat the old shares as
     compromised.

## Log

Append to `drill/reports/backup-rotation-<date>.txt`:

```
Backup rotation check — <date> — <PASS|FAIL>
- newest cluster snapshot: <age>
- newest seal snapshot:    <age>
- manifest re-verify:      <ok|FAILED>
- off-box check:           <ok|FAIL>
- off-site copy verify:    <ok|not-configured>
- key custody:             <ok|<finding>>
```
