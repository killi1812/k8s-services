#!/usr/bin/env bash
set -euo pipefail

BACKUP_ROOT="${BACKUP_ROOT:-/var/backups/kupa}"
NAMESPACE="kupa"
DB_DEPLOY="deploy/db"
WP_DEPLOY="deploy/kupa"
DB_NAME="kupa"

# Override if needed, e.g.: KUBECTL="sudo k3s kubectl" ./kupa/restore.sh
read -ra KUBECTL_CMD <<< "${KUBECTL:-kubectl}"

usage() {
  cat <<EOF
Usage: $0 [options] [backup-target]

Options:
  --list          List all available weekly chains and daily restore points
  --db-only       Restore only the MySQL database
  --files-only    Restore only /var/www/html/wp-content (replays incremental chain)
  -h, --help      Show this help

Target formats:
  (omitted)                                             Latest backup point
  /var/backups/kupa/week-20261206/02-inc-20261208-030000
  /var/backups/kupa/week-20261206/02-inc-20261208-030000-files.tar.gz
  /var/backups/kupa/week-20261206/02-inc-20261208-030000-db.sql.gz
EOF
}

list_backups() {
  if [[ ! -d "$BACKUP_ROOT" ]]; then
    echo "No backup directory found at $BACKUP_ROOT"
    exit 0
  fi

  local weeks
  mapfile -t weeks < <(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name 'week-[0-9]*' | sort -r)
  if [[ ${#weeks[@]} -eq 0 ]]; then
    echo "No weekly backup folders found in $BACKUP_ROOT"
    exit 0
  fi

  for week_dir in "${weeks[@]}"; do
    echo "=== $(basename "$week_dir") ($(du -sh "$week_dir" | cut -f1)) ==="
    while IFS= read -r files_arc; do
      [[ -n "$files_arc" ]] || continue
      local prefix="${files_arc%-files.tar.gz}"
      local db_arc="${prefix}-db.sql.gz"
      local fsize dsize
      fsize="$(du -h "$files_arc" | cut -f1)"
      if [[ -f "$db_arc" ]]; then
        dsize="$(du -h "$db_arc" | cut -f1)"
      else
        dsize="MISSING"
      fi
      printf "  %s  (files: %s, db: %s)\n" "$prefix" "$fsize" "$dsize"
    done < <(find "$week_dir" -maxdepth 1 -type f -name '*-files.tar.gz' | sort)
  done
}

RESTORE_DB=true
RESTORE_FILES=true
TARGET=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --list)
      list_backups
      exit 0
      ;;
    --db-only)
      RESTORE_FILES=false
      shift
      ;;
    --files-only)
      RESTORE_DB=false
      shift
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
      TARGET="$1"
      shift
      ;;
  esac
done

if [[ "$RESTORE_DB" = false && "$RESTORE_FILES" = false ]]; then
  echo "Error: cannot combine --db-only and --files-only." >&2
  exit 1
fi

# Resolve target prefix (defaults to latest available backup)
if [[ -z "$TARGET" ]]; then
  LATEST_WEEK="$(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name 'week-[0-9]*' | sort -r | head -n 1 || true)"
  if [[ -z "$LATEST_WEEK" ]]; then
    echo "Error: no weekly backups found in $BACKUP_ROOT" >&2
    exit 1
  fi
  LATEST_FILES="$(find "$LATEST_WEEK" -maxdepth 1 -type f -name '*-files.tar.gz' | sort -r | head -n 1 || true)"
  if [[ -z "$LATEST_FILES" ]]; then
    echo "Error: no backup archives found in $LATEST_WEEK" >&2
    exit 1
  fi
  TARGET="${LATEST_FILES%-files.tar.gz}"
else
  TARGET="${TARGET%-files.tar.gz}"
  TARGET="${TARGET%-db.sql.gz}"
fi

WEEK_DIR="$(dirname "$TARGET")"
TARGET_BASE="$(basename "$TARGET")"
DB_FILE="${TARGET}-db.sql.gz"
FILES_TARGET="${TARGET}-files.tar.gz"

if [[ ! -d "$WEEK_DIR" ]]; then
  echo "Error: week directory not found: $WEEK_DIR" >&2
  exit 1
fi

# Build ordered file replay chain from 00-full up to TARGET_BASE
CHAIN=()
if [[ "$RESTORE_FILES" = true ]]; then
  if [[ ! -f "$FILES_TARGET" ]]; then
    echo "Error: target files archive not found: $FILES_TARGET" >&2
    exit 1
  fi
  while IFS= read -r arc; do
    [[ -n "$arc" ]] || continue
    CHAIN+=("$arc")
    if [[ "$(basename "$arc")" == "${TARGET_BASE}-files.tar.gz" ]]; then
      break
    fi
  done < <(find "$WEEK_DIR" -maxdepth 1 -type f -name '*-files.tar.gz' | sort)

  if [[ ${#CHAIN[@]} -eq 0 || "$(basename "${CHAIN[0]}")" != 00-full-* ]]; then
    echo "Error: backup chain in $WEEK_DIR does not start with 00-full-*" >&2
    exit 1
  fi
fi

if [[ "$RESTORE_DB" = true && ! -s "$DB_FILE" ]]; then
  echo "Error: target DB dump missing or empty: $DB_FILE" >&2
  exit 1
fi

echo "==> Verifying archive integrity before touching K3s..."
if [[ "$RESTORE_DB" = true ]]; then
  gzip -t "$DB_FILE"
fi
if [[ "$RESTORE_FILES" = true ]]; then
  for arc in "${CHAIN[@]}"; do
    gzip -t "$arc"
  done
fi

echo "==> Checking K3s deployments in namespace '$NAMESPACE'..."
if [[ "$RESTORE_DB" = true ]]; then
  "${KUBECTL_CMD[@]}" rollout status -n "$NAMESPACE" "$DB_DEPLOY" --timeout=60s
fi
if [[ "$RESTORE_FILES" = true ]]; then
  "${KUBECTL_CMD[@]}" rollout status -n "$NAMESPACE" "$WP_DEPLOY" --timeout=60s
fi

echo ""
echo "Ready to restore point: $TARGET"
if [[ "$RESTORE_DB" = true ]]; then
  echo "  Database: $DB_FILE ($(du -h "$DB_FILE" | cut -f1)) -> $NAMESPACE/$DB_DEPLOY ($DB_NAME)"
fi
if [[ "$RESTORE_FILES" = true ]]; then
  echo "  wp-content replay chain (${#CHAIN[@]} archive(s)) -> $NAMESPACE/$WP_DEPLOY:/var/www/html/wp-content:"
  for arc in "${CHAIN[@]}"; do
    echo "    - $(basename "$arc") ($(du -h "$arc" | cut -f1))"
  done
fi
echo ""
read -r -p "Press [Enter] to OVERWRITE live Kupa data, or [Ctrl+C] to cancel..."

if [[ "$RESTORE_DB" = true ]]; then
  echo "==> Restoring database '$DB_NAME'..."
  gunzip -c "$DB_FILE" \
    | "${KUBECTL_CMD[@]}" exec -i -n "$NAMESPACE" "$DB_DEPLOY" -- sh -c \
      "mysql --default-character-set=utf8mb4 -u root -p\"\$MYSQL_ROOT_PASSWORD\" $DB_NAME"
fi

if [[ "$RESTORE_FILES" = true ]]; then
  STAGE_DIR="$(mktemp -d)"
  trap 'rm -rf "$STAGE_DIR"' EXIT

  echo "==> Reconstructing incremental wp-content chain in $STAGE_DIR..."
  for arc in "${CHAIN[@]}"; do
    echo "    Extracting $(basename "$arc")..."
    tar --listed-incremental=/dev/null -xzf "$arc" -C "$STAGE_DIR"
  done

  echo "==> Streaming reconstructed wp-content into $WP_DEPLOY and fixing ownership..."
  tar -czf - -C "$STAGE_DIR" . \
    | "${KUBECTL_CMD[@]}" exec -i -n "$NAMESPACE" "$WP_DEPLOY" -- sh -c '
        find /var/www/html/wp-content -mindepth 1 -maxdepth 1 -exec rm -rf {} + &&
        tar -xzf - -C /var/www/html/wp-content &&
        chown -R www-data:www-data /var/www/html/wp-content
      '
fi

echo "==> Restarting $WP_DEPLOY..."
"${KUBECTL_CMD[@]}" rollout restart -n "$NAMESPACE" "$WP_DEPLOY"
"${KUBECTL_CMD[@]}" rollout status -n "$NAMESPACE" "$WP_DEPLOY" --timeout=120s

if [[ "$RESTORE_DB" = true ]]; then
  echo "==> Verifying siteurl / home in DB..."
  "${KUBECTL_CMD[@]}" exec -n "$NAMESPACE" "$DB_DEPLOY" -- sh -c \
    "mysql -u root -p\"\$MYSQL_ROOT_PASSWORD\" -e \"SELECT option_name, option_value FROM ${DB_NAME}.wp_options WHERE option_name IN ('siteurl','home');\"" \
    || true
fi

echo "==> Restore complete!"
