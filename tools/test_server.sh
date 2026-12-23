#!/usr/bin/env bash
# Prueba supabase/schema.sql en un Postgres local desechable (no toca Supabase).
# Requiere PostgreSQL 15+ instalado (apt-get install postgresql).
# LB_UI=1 prueba en cambio las pantallas (Playwright) contra ese Postgres, sin Supabase.
# LB_BASE=<commit> prueba en cambio el schema.sql de ese commit más supabase/migrations/.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$(ls -d /usr/lib/postgresql/*/bin | sort -V | tail -1)"
DIR="$(mktemp -d)"; PORT=${LB_PORT:-55432}   # otro puerto permite correr varias a la vez
trap 'run "\"$BIN/pg_ctl\" -D \"$DIR/data\" stop -m immediate" >/dev/null 2>&1 || true; rm -rf "$DIR"' EXIT
run(){ if [ "$(id -u)" = 0 ]; then su postgres -s /bin/bash -c "$*"; else bash -c "$*"; fi; }
chmod 777 "$DIR"
run "'$BIN/initdb' -D '$DIR/data' -U postgres -A trust >/dev/null"
run "'$BIN/pg_ctl' -D '$DIR/data' -o '-p $PORT -k $DIR' -l '$DIR/log' start -w >/dev/null"
export PGOPTIONS="-c client_min_messages=warning"
PSQL=(psql -h "$DIR" -p $PORT -U postgres -d postgres -v ON_ERROR_STOP=1 -q)
"${PSQL[@]}" -f "$ROOT/supabase/tests/stub_supabase.sql"
if [ -n "${LB_BASE:-}" ]; then                  # modo actualización: esquema viejo + migraciones
  git -C "$ROOT" show "$LB_BASE:supabase/schema.sql" > "$DIR/base.sql"
  "${PSQL[@]}" -f "$DIR/base.sql"
  for m in "$ROOT"/supabase/migrations/*.sql; do "${PSQL[@]}" -f "$m"; "${PSQL[@]}" -f "$m"; done
else
  "${PSQL[@]}" -f "$ROOT/supabase/schema.sql"
  "${PSQL[@]}" -f "$ROOT/supabase/schema.sql"   # dos veces: debe poder re-ejecutarse
fi
"${PSQL[@]}" -f "$ROOT/supabase/seed_menu.sql"
if [ -n "${LB_UI:-}" ]; then                    # modo pantallas: la app real contra este Postgres
  LB_PG_DIR="$DIR" LB_PG_PORT=$PORT node "$ROOT/tools/test_ui_local.js"; exit
fi
PGOPTIONS= "${PSQL[@]}" -f "$ROOT/supabase/tests/test_flow.sql" 2>&1 >/dev/null | sed 's/^psql:[^ ]* NOTICE:  /  /'
