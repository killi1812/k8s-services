# WFRP5e Backups & Restore

Automated MongoDB backups run via [40-backup-cronjob.yaml](./40-backup-cronjob.yaml) (`CronJob/wfrp5e-backup` in namespace `wfrp5e`, daily at `03:15` UTC) and store gzipped `mongodump` archives on the K3s node at `/var/backups/wfrp5e`.

Because `wfrp5e-server` is stateless, restoring the `wfrp5e` MongoDB database (`users`, `character_sheets`, `sessions`) is a complete application restore.

---

## 1. Backup Schema (GFS)

```text
/var/backups/wfrp5e/
├── daily/     # Every night at 03:15 UTC — keeps latest 14
│   └── wfrp5e-20261207-031500.archive.gz
├── weekly/    # Hard-linked on Sundays (or first run) — keeps latest 4
│   └── wfrp5e-20261206-031500.archive.gz
└── monthly/   # Hard-linked on the 1st (or first run) — keeps latest 6
    └── wfrp5e-20261201-031500.archive.gz
```

- Every archive is a standalone compressed `mongodump --db=wfrp5e --archive --gzip` verified with `gzip -t` before atomic move.
- Hard-linking into `weekly/` and `monthly/` avoids duplicate disk usage on ext4 while keeping weekly/monthly files intact when `daily/` prunes old entries.

---

## 2. Triggering a Manual Backup

```bash
kubectl create job --from=cronjob/wfrp5e-backup wfrp5e-backup-manual -n wfrp5e
kubectl logs -n wfrp5e job/wfrp5e-backup-manual -f
kubectl delete job wfrp5e-backup-manual -n wfrp5e
```

---

## 3. Restoring with `restore.sh`

Run [restore.sh](./restore.sh) on the K3s host (`KUBECTL="sudo k3s kubectl"` if `kubectl` requires `sudo k3s`):

```bash
# 1. List available daily, weekly, and monthly backups
./wfrp5e/restore.sh --list

# 2. Restore the latest backup
./wfrp5e/restore.sh

# 3. Restore a specific archive
./wfrp5e/restore.sh /var/backups/wfrp5e/weekly/wfrp5e-20261206-031500.archive.gz
```

What `restore.sh` does:
1. Verifies the archive with `gzip -t` before touching the cluster.
2. Runs `mongorestore --archive --gzip --drop --noIndexRestore --nsInclude="wfrp5e.*"` into `deploy/database`.
3. Restarts `deploy/wfrp5e-server` so the Go server recreates `users` and `sessions` indexes natively, then prints collection document counts.

---

## 4. Manual Restore Reference (Without `restore.sh`)

```bash
kubectl exec -i -n wfrp5e deploy/database -- \
  mongorestore --archive --gzip --drop --noIndexRestore --nsInclude="wfrp5e.*" \
  < /var/backups/wfrp5e/daily/wfrp5e-20261207-031500.archive.gz

kubectl rollout restart -n wfrp5e deploy/wfrp5e-server
```
