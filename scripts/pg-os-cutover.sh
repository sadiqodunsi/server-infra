#!/usr/bin/env bash
# =============================================================================
# Postgres OS cutover (dump → wipe volume → restore)
# =============================================================================
# Use when changing the Postgres container OS/glibc (e.g. postgis 16-3.5 bullseye
# → 16-3.7 trixie). Reusing the existing postgres-data volume after that kind of
# base-image jump can corrupt text indexes; dump/restore into a fresh volume.
#
# Default: print the plan (no changes).
# Execute:  ./scripts/pg-os-cutover.sh --run
# Wipe only (empty/disposable staging): ./scripts/pg-os-cutover.sh --run --wipe-only
#
# Expects staging compose (service: postgres, volume: postgres-data).
# Honors COMPOSE_FILE from .env when set; otherwise uses
# docker-compose.yml + docker-compose.staging.yml.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
cd "$ROOT_DIR"

if [ -f "$ROOT_DIR/.env" ]; then
  set -a
  # shellcheck disable=SC1091
  . "$ROOT_DIR/.env"
  set +a
fi

SERVICE="${PG_SERVICE:-postgres}"
VOLUME_NAME="${PG_VOLUME:-postgres-data}"
BACKUP_ROOT="${BACKUP_DIR:-$ROOT_DIR/backups/postgres}"
TIMESTAMP="$(date +%Y-%m-%d_%H-%M-%S)"
DUMP_DIR="$BACKUP_ROOT/os-cutover-$TIMESTAMP"
DUMP_FILE="$DUMP_DIR/all.sql.gz"

DO_RUN=0
WIPE_ONLY=0

usage() {
  cat <<EOF
Usage: $0 [--run] [--wipe-only]

  (default)   Print dump / wipe / restore steps for compose service "$SERVICE"
  --run       Execute the plan (destroys Docker volume "$VOLUME_NAME")
  --wipe-only Skip dump+restore; only wipe volume and recreate postgres
              (for empty or disposable staging data)

Env overrides: PG_SERVICE, PG_VOLUME, BACKUP_DIR, COMPOSE_FILE
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --run) DO_RUN=1 ;;
    --wipe-only) WIPE_ONLY=1 ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
  shift
done

compose() {
  if [ -n "${COMPOSE_FILE:-}" ]; then
    docker compose --project-directory "$ROOT_DIR" "$@"
  else
    docker compose \
      -f "$ROOT_DIR/docker-compose.yml" \
      -f "$ROOT_DIR/docker-compose.staging.yml" \
      --project-directory "$ROOT_DIR" \
      "$@"
  fi
}

compose_exec() {
  compose exec -T "$SERVICE" sh -lc "$1"
}

wait_healthy() {
  # Expand POSTGRES_* inside the container (compose sets them), not on the host.
  local attempt=0
  while [ "$attempt" -lt 60 ]; do
    if compose_exec "pg_isready -U \"\$POSTGRES_USER\" -d \"\$POSTGRES_DB\"" >/dev/null 2>&1; then
      return 0
    fi
    attempt=$((attempt + 1))
    sleep 2
  done
  echo "Timed out waiting for $SERVICE to become ready" >&2
  return 1
}

confirm_destroy() {
  if [ "${CONFIRM:-}" = "yes" ]; then
    return 0
  fi
  printf "This DESTROYS Docker volume '%s'. Type 'yes' to continue: " "$VOLUME_NAME"
  local answer
  read -r answer
  [ "$answer" = "yes" ]
}

print_plan() {
  cat <<EOF
Postgres OS cutover plan
  compose service : $SERVICE
  data volume     : $VOLUME_NAME
  POSTGRES_IMAGE  : ${POSTGRES_IMAGE:-"(unset — set in .env before --run)"}
  dump file       : $DUMP_FILE
  mode            : $([ "$WIPE_ONLY" -eq 1 ] && echo "wipe-only" || echo "dump → wipe → restore")

Steps:
EOF
  if [ "$WIPE_ONLY" -eq 0 ]; then
    cat <<EOF
  1. mkdir -p "$DUMP_DIR"
  2. docker compose exec -T $SERVICE  →  pg_dumpall | gzip  →  $DUMP_FILE
EOF
  else
    echo "  1. (skip dump — --wipe-only)"
  fi
  cat <<EOF
  $([ "$WIPE_ONLY" -eq 0 ] && echo "3" || echo "2"). docker compose stop $SERVICE
  $([ "$WIPE_ONLY" -eq 0 ] && echo "4" || echo "3"). docker compose rm -f $SERVICE
  $([ "$WIPE_ONLY" -eq 0 ] && echo "5" || echo "4"). docker volume rm $VOLUME_NAME
  $([ "$WIPE_ONLY" -eq 0 ] && echo "6" || echo "5"). docker compose pull $SERVICE
  $([ "$WIPE_ONLY" -eq 0 ] && echo "7" || echo "6"). docker compose up -d $SERVICE
  $([ "$WIPE_ONLY" -eq 0 ] && echo "8" || echo "7"). wait until pg_isready
EOF
  if [ "$WIPE_ONLY" -eq 0 ]; then
    cat <<EOF
  9. gunzip -c $DUMP_FILE | docker compose exec -T $SERVICE psql
     (duplicate role/database errors from initdb are expected and ignored)
 10. verify postgis + vector extensions in \$POSTGRES_DB
EOF
  else
    echo "  8. verify postgis + vector extensions in \$POSTGRES_DB (from initdb)"
  fi
  cat <<EOF

Before --run:
  - Update POSTGRES_IMAGE in .env to the new tag (e.g. .../postgres:16-3.7-pgvector)
  - Prefer a quiet window; apps using this DB will disconnect
  - Prefer CONFIRM=yes for non-interactive hosts

Dry-run only. Re-run with --run to execute.
EOF
}

run_dump() {
  mkdir -p "$DUMP_DIR"
  echo "Dumping all roles/databases from $SERVICE → $DUMP_FILE"
  compose_exec "pg_dumpall -U \"\$POSTGRES_USER\"" | gzip > "$DUMP_FILE"
  ls -lh "$DUMP_FILE"
}

run_wipe_and_recreate() {
  echo "Stopping $SERVICE"
  compose stop "$SERVICE"
  echo "Removing container $SERVICE"
  compose rm -f "$SERVICE"
  echo "Removing volume $VOLUME_NAME"
  docker volume rm "$VOLUME_NAME"
  echo "Pulling $SERVICE image (${POSTGRES_IMAGE:-from compose})"
  compose pull "$SERVICE"
  echo "Starting $SERVICE (fresh volume; initdb scripts run once)"
  compose up -d "$SERVICE"
  echo "Waiting for readiness..."
  wait_healthy
}

run_restore() {
  echo "Restoring $DUMP_FILE into $SERVICE"
  # Init already created the superuser + POSTGRES_DB; dumpall may emit
  # "already exists" for those — continue so object data still loads.
  gunzip -c "$DUMP_FILE" | compose_exec "psql -U \"\$POSTGRES_USER\" -d \"\$POSTGRES_DB\" -v ON_ERROR_STOP=0"
}

run_verify() {
  echo "Verifying extensions in \$POSTGRES_DB"
  compose_exec "psql -U \"\$POSTGRES_USER\" -d \"\$POSTGRES_DB\" -c \"SELECT PostGIS_Version();\""
  compose_exec "psql -U \"\$POSTGRES_USER\" -d \"\$POSTGRES_DB\" -c \"SELECT extversion FROM pg_extension WHERE extname = 'vector';\""
}

if [ "$DO_RUN" -eq 0 ]; then
  print_plan
  exit 0
fi

if [ -z "${POSTGRES_IMAGE:-}" ]; then
  echo "POSTGRES_IMAGE is unset in .env — set the new image tag before cutover." >&2
  exit 1
fi

if ! compose config --services | grep -qx "$SERVICE"; then
  echo "Compose service '$SERVICE' not found. Is staging in COMPOSE_FILE / -f list?" >&2
  exit 1
fi

confirm_destroy || {
  echo "Aborted."
  exit 1
}

if [ "$WIPE_ONLY" -eq 0 ]; then
  if ! compose ps --status running --services 2>/dev/null | grep -qx "$SERVICE"; then
    echo "Service $SERVICE is not running; cannot dump. Start it, or pass --wipe-only." >&2
    exit 1
  fi
  run_dump
fi

run_wipe_and_recreate

if [ "$WIPE_ONLY" -eq 0 ]; then
  run_restore
fi

run_verify
echo "Cutover complete. Keep $DUMP_FILE until you confirm apps are healthy."

