#!/usr/bin/env bash
# =============================================================================
# Menjalankan skema KATUP di cluster PostgreSQL sekali pakai, lalu menguji.
# Tidak menyentuh database apa pun yang sudah ada.
#
#   ./scripts/db-test.sh              # cluster sementara, dibuang setelah selesai
#   ./scripts/db-test.sh --keep       # cluster dibiarkan hidup untuk diperiksa
#
# Kalau ingin memakai server yang sudah jalan, set PGHOST/PGPORT/PGUSER dan
# jalankan dengan --use-existing (butuh hak superuser untuk membuat database).
# =============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KEEP=0
USE_EXISTING=0
for arg in "$@"; do
  case "$arg" in
    --keep)         KEEP=1 ;;
    --use-existing) USE_EXISTING=1 ;;
    *) echo "opsi tidak dikenal: $arg" >&2; exit 2 ;;
  esac
done

PGBIN="$(pg_config --bindir 2>/dev/null || echo /usr/lib/postgresql/16/bin)"
DB=katup_test

if [[ $USE_EXISTING -eq 0 ]]; then
  TMPDIR_PG="$(mktemp -d)"
  PORT=$(( 55000 + RANDOM % 2000 ))
  export PGHOST=/tmp PGPORT=$PORT PGUSER=postgres

  cleanup() {
    [[ $KEEP -eq 1 ]] && { echo "Cluster dibiarkan hidup di $TMPDIR_PG (port $PORT)"; return; }
    "$PGBIN/pg_ctl" -D "$TMPDIR_PG/data" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$TMPDIR_PG"
  }
  trap cleanup EXIT

  # initdb menolak berjalan sebagai root; pakai user postgres kalau perlu.
  RUN=""
  if [[ "$(id -u)" -eq 0 ]] && id -u postgres >/dev/null 2>&1; then
    chmod 777 "$TMPDIR_PG"
    mkdir -p "$TMPDIR_PG/data"
    chown postgres:postgres "$TMPDIR_PG/data"
    RUN="su postgres -c"
  fi

  echo "==> initdb (port $PORT)"
  if [[ -n "$RUN" ]]; then
    $RUN "$PGBIN/initdb -D $TMPDIR_PG/data -A trust -U postgres" >/dev/null
    $RUN "$PGBIN/pg_ctl -D $TMPDIR_PG/data -l $TMPDIR_PG/pg.log -o '-k /tmp -p $PORT -c listen_addresses=' -w start" >/dev/null
  else
    "$PGBIN/initdb" -D "$TMPDIR_PG/data" -A trust -U postgres >/dev/null
    "$PGBIN/pg_ctl" -D "$TMPDIR_PG/data" -l "$TMPDIR_PG/pg.log" \
      -o "-k /tmp -p $PORT -c listen_addresses=" -w start >/dev/null
  fi
fi

psql -q -c "drop database if exists $DB" -c "create database $DB" postgres

run() {
  echo "==> $1"
  psql -q -v ON_ERROR_STOP=1 -d "$DB" -f "$ROOT/$1"
}

run db/migrations/0001_init.sql
run db/migrations/0002_hardening.sql
run db/roles_and_grants.sql
run db/seed/dev_seed.sql

echo "==> uji skema"
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f "$ROOT/db/tests/schema_test.sql"
