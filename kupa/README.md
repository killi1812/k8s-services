# Kupa Backups & Restore

Automated backups run via [40-backup-cronjob.yaml](./40-backup-cronjob.yaml) (`CronJob/kupa-backup` in namespace `kupa`, daily at `03:00` UTC) and store archives on the K3s node at `/var/backups/kupa`.

---

## 1. Backup Schema

Each week is stored in its own self-contained folder under `/var/backups/kupa`:

```text
/var/backups/kupa/
└── week-20261206/
    ├── snapshot.snar                         # GNU tar incremental state for /wp-content
    ├── 00-full-20261206-030000-db.sql.gz     # Full gzipped MySQL dump (kupa DB)
    ├── 00-full-20261206-030000-files.tar.gz  # Full /var/www/html/wp-content archive
    ├── 01-inc-20261207-030000-db.sql.gz      # Daily fresh MySQL dump
    └── 01-inc-20261207-030000-files.tar.gz   # Daily wp-content delta (added/modified/deleted)
```

- **Sunday (or first run):** Starts a new `week-YYYYMMDD/` folder with `00-full-*`.
- **Mon–Sat:** Appends `NN-inc-*` to the latest `week-*` folder (`snapshot.snar` is updated atomically only after `gzip -t` passes).
- **Exclusions:** `./cache/*`, `./ai1wm-backups/*.wpress`, `./upgrade-temp-backup/*`.
- **Retention:** Keeps the latest **3 complete `week-*` folders** (15–21 days of history); whole expired weeks are pruned only after a backup succeeds.

---

## 2. Triggering a Manual Backup

```bash
kubectl create job --from=cronjob/kupa-backup kupa-backup-manual -n kupa
kubectl logs -n kupa job/kupa-backup-manual -c dump-db -f
kubectl logs -n kupa job/kupa-backup-manual -c backup -f
kubectl delete job kupa-backup-manual -n kupa
```

---

## 3. Restoring with `restore.sh`

Run [restore.sh](./restore.sh) on the K3s host (`KUBECTL="sudo k3s kubectl"` if `kubectl` requires `sudo k3s`):

```bash
# 1. List available weeks and daily restore points
./kupa/restore.sh --list

# 2. Restore the latest backup (both MySQL DB and wp-content)
./kupa/restore.sh

# 3. Point-in-time restore to a specific day (replays 00-full through target in order)
./kupa/restore.sh /var/backups/kupa/week-20261206/02-inc-20261208-030000

# 4. Restore only the database or only wp-content
./kupa/restore.sh --db-only /var/backups/kupa/week-20261206/02-inc-20261208-030000
./kupa/restore.sh --files-only /var/backups/kupa/week-20261206/02-inc-20261208-030000
```

What `restore.sh` does:
1. Validates every archive in the chain (`00-full` through target) with `gzip -t` before modifying anything.
2. Restores `<target>-db.sql.gz` into `deploy/db` (`kupa` database).
3. Reconstructs `wp-content` by extracting `00-full` through `<target>` in order with `tar --listed-incremental=/dev/null` (so deleted files stay deleted), streams it into `deploy/kupa:/var/www/html/wp-content`, and runs `chown -R www-data:www-data`.
4. Restarts `deploy/kupa` and checks `siteurl` / `home` in `wp_options`.

---

## 4. Manual Restore Reference (Without `restore.sh`)

```bash
# Database
gunzip -c /var/backups/kupa/week-20261206/02-inc-20261208-030000-db.sql.gz \
  | kubectl exec -i -n kupa deploy/db -- sh -c \
    'mysql --default-character-set=utf8mb4 -u root -p"$MYSQL_ROOT_PASSWORD" kupa'

# wp-content (extract 00-full -> target in order with --listed-incremental=/dev/null)
STAGE="$(mktemp -d)"
for f in /var/backups/kupa/week-20261206/00-full-*-files.tar.gz \
         /var/backups/kupa/week-20261206/01-inc-*-files.tar.gz \
         /var/backups/kupa/week-20261206/02-inc-*-files.tar.gz; do
  tar --listed-incremental=/dev/null -xzf "$f" -C "$STAGE"
done
tar -czf - -C "$STAGE" . \
  | kubectl exec -i -n kupa deploy/kupa -- sh -c '
      find /var/www/html/wp-content -mindepth 1 -maxdepth 1 -exec rm -rf {} + &&
      tar -xzf - -C /var/www/html/wp-content &&
      chown -R www-data:www-data /var/www/html/wp-content
    '
rm -rf "$STAGE"
kubectl rollout restart -n kupa deploy/kupa
```
