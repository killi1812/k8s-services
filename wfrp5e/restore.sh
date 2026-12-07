#!/usr/bin/env bash
set -euo pipefail

BACKUP_ROOT="${BACKUP_ROOT:-/var/backups/wfrp5e}"
NAMESPACE="wfrp5e"
DB_DEPLOY="deploy/database"
APP_DEPLOY="deploy/wfrp5e-server"
DB_NAME="wfrp5e"

# Override if needed, e.g.: KUBECTL="sudo k3s kubectl" ./wfrp5e/restore.sh
read -ra KUBECTL_CMD <<< "${KUBECTL:-kubectl}"

usage() {
  cat <<EOF
Usage: $0 [options] [archive-path]

Options:
  --list          List all available daily, weekly, and monthly backups
  -h, --help      Show this help

Target formats:
  (omitted)                                                  Latest backup in daily/ (falls back to weekly/monthly)
  /var/backups/wfrp5e/daily/wfrp5e-20261207-031500.archive.gz
  /var/backups/wfrp5e/weekly/wfrp5e-20261206-031500.archive.gz
EOF
}

list_backups() {
  if [[ ! -d "$BACKUP_ROOT" ]]; then
    echo "No backup directory found at $BACKUP_ROOT"
    exit 0
  fi

  local found=false
  for tier in daily weekly monthly; do
    local dir="${BACKUP_ROOT}/${tier}"
    [[ -d "$dir" ]] || continue
    local files
    mapfile -t files < <(find "$dir" -maxdepth 1 -type f -name "${DB_NAME}-*.archive.gz" | sort -r)
    echo "=== ${tier} (${#files[@]} backup(s)) ==="
    for f in "${files[@]}"; do
      found=true
      printf "  %s  (%s)\n" "$f" "$(du -h "$f" | cut -f1)"
    done
  done

  if [[ "$found" = false ]]; then
    echo "No backup archives found in $BACKUP_ROOT"
  fi
}

ARCHIVE_FILE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --list)
      list_backups
      exit 0
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
    *)
      ARCHIVE_FILE="$1"
      shift
      ;;
  esac
done

if [[ -z "$ARCHIVE_FILE" ]]; then
  for tier in daily weekly monthly; do
    dir="${BACKUP_ROOT}/${tier}"
    [[ -d "$dir" ]] || continue
    candidate="$(find "$dir" -maxdepth 1 -type f -name "${DB_NAME}-*.archive.gz" | sort -r | head -n 1 || true)"
    if [[ -n "$candidate" ]]; then
      ARCHIVE_FILE="$candidate"
      break
    fi
  done
  if [[ -z "$ARCHIVE_FILE" ]]; then
    echo "Error: no backup archives found in $BACKUP_ROOT" >&2
    exit 1
  fi
fi

if [[ ! -s "$ARCHIVE_FILE" ]]; then
  echo "Error: backup archive missing or empty: $ARCHIVE_FILE" >&2
  exit 1
fi

echo "==> Verifying archive integrity..."
gzip -t "$ARCHIVE_FILE"

echo "==> Checking MongoDB deployment in namespace '$NAMESPACE'..."
"${KUBECTL_CMD[@]}" rollout status -n "$NAMESPACE" "$DB_DEPLOY" --timeout=60s

echo ""
echo "Ready to restore:"
echo "  Archive: $ARCHIVE_FILE ($(du -h "$ARCHIVE_FILE" | cut -f1))"
echo "  Target:  $NAMESPACE/$DB_DEPLOY (database: $DB_NAME)"
echo ""
read -r -p "Press [Enter] to DROP & OVERWRITE '$DB_NAME' in K3s, or [Ctrl+C] to cancel..."

echo "==> Restoring '$DB_NAME'..."
"${KUBECTL_CMD[@]}" exec -i -n "$NAMESPACE" "$DB_DEPLOY" -- \
  mongorestore --archive --gzip --drop --noIndexRestore --nsInclude="${DB_NAME}.*" \
  < "$ARCHIVE_FILE"

if "${KUBECTL_CMD[@]}" get -n "$NAMESPACE" "$APP_DEPLOY" >/dev/null 2>&1; then
  echo "==> Restarting $APP_DEPLOY to rebuild MongoDB indexes..."
  "${KUBECTL_CMD[@]}" rollout restart -n "$NAMESPACE" "$APP_DEPLOY"
  "${KUBECTL_CMD[@]}" rollout status -n "$NAMESPACE" "$APP_DEPLOY" --timeout=120s
fi

echo "==> Document counts in '$DB_NAME':"
"${KUBECTL_CMD[@]}" exec -n "$NAMESPACE" "$DB_DEPLOY" -- \
  mongosh --quiet "$DB_NAME" --eval \
  'db.getCollectionNames().forEach(c => print("  " + c + ": " + db.getCollection(c).countDocuments()));'

echo "==> Restore complete!"
