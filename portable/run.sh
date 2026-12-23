#!/usr/bin/env bash
# Portable launcher for MikroTik Manager (no Docker).
# Usage: ./run.sh [start|stop|status|logs]
# Data (databases, config, secrets, backups, logs) lives in MM_DATA_DIR,
# default ~/.local/share/mikrotik-manager, which must be on a filesystem that
# supports chmod (ext4/btrfs/xfs), NOT exfat/NTFS (PostgreSQL refuses it).
set -euo pipefail

BASE="$(cd "$(dirname "$0")" && pwd)"
DATA_DIR="${MM_DATA_DIR:-$HOME/.local/share/mikrotik-manager}"
RUNTIME="$DATA_DIR/runtime"
APP="$BASE/app"
WEB_PORT="${MM_WEB_PORT:-8787}"
PG_PORT="${MM_PG_PORT:-55432}"
REDIS_PORT="${MM_REDIS_PORT:-56379}"
INFLUX_PORT="${MM_INFLUX_PORT:-18086}"
NETFLOW_PORT="${MM_NETFLOW_PORT:-2055}"
CONFIG="$DATA_DIR/config.env"
RUN="$DATA_DIR/run"
LOGS="$DATA_DIR/logs"

say() { printf '%s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

need_node() {
  command -v node >/dev/null 2>&1 || die "node not found in PATH (Node.js 20+ required)"
  local major; major="$(node -p 'process.versions.node.split(".")[0]')"
  [ "$major" -ge 20 ] || die "Node.js >= 20 required, found $(node -v)"
}

gen() { openssl rand -hex "${1:-24}"; }

prepare() {
  need_node
  mkdir -p "$DATA_DIR"/{pgdata,redis,influx,secrets,backups,logs,run}
  chmod 700 "$DATA_DIR"
  # Runtime binaries live on DATA_DIR so they keep the executable bit and
  # local filesystem permissions.
  if [ ! -x "$RUNTIME/postgres/bin/postgres" ] || [ ! -x "$RUNTIME/influxd" ] || [ ! -x "$RUNTIME/redis-server" ]; then
    say "Installing runtime into $RUNTIME ..."
    rm -rf "$RUNTIME"
    mkdir -p "$RUNTIME"
    cp -r "$BASE/runtime/." "$RUNTIME/"
    chmod +x "$RUNTIME/postgres/bin/"* "$RUNTIME/redis-server" "$RUNTIME/influxd"
    # Fix library SONAME aliases in case the bundle lost symlinks (exfat).
    for f in "$RUNTIME/postgres/lib/"*.so.*.*; do
      [ -e "$f" ] || continue
      major="${f%.*}"   # libicuuc.so.60.2 -> libicuuc.so.60
      [ -e "$major" ] || cp -f "$f" "$major"
    done
  fi
  if [ ! -f "$CONFIG" ]; then
    say "Generating secrets in $CONFIG ..."
    umask 077
    cat > "$CONFIG" <<EOF
WEB_PORT=$WEB_PORT
PG_PORT=$PG_PORT
REDIS_PORT=$REDIS_PORT
INFLUX_PORT=$INFLUX_PORT
NETFLOW_PORT=$NETFLOW_PORT
DB_PASSWORD=$(gen 24)
REDIS_PASSWORD=$(gen 24)
INFLUXDB_TOKEN=$(gen 32)
INFLUXDB_ADMIN_PASSWORD=$(gen 24)
JWT_SECRET=$(gen 32)
ENCRYPTION_KEY=$(gen 16)
INFLUXDB_ORG=mikrotik-manager
INFLUXDB_BUCKET=metrics
EOF
    chmod 600 "$CONFIG"
  fi
  # shellcheck disable=SC1090
  . "$CONFIG"
}

pg_env() { LD_LIBRARY_PATH="$RUNTIME/postgres/lib" "$@"; }

start() {
  prepare
  # ── PostgreSQL ──
  if [ ! -f "$DATA_DIR/pgdata/PG_VERSION" ]; then
    say "Initializing PostgreSQL data directory ..."
    pg_env "$RUNTIME/postgres/bin/initdb" -D "$DATA_DIR/pgdata" -U mikrotik --auth=trust --encoding=UTF8 --locale=C >/dev/null
  fi
  if ! pg_env "$RUNTIME/postgres/bin/pg_ctl" -D "$DATA_DIR/pgdata" status >/dev/null 2>&1; then
    say "Starting PostgreSQL on 127.0.0.1:$PG_PORT ..."
    pg_env "$RUNTIME/postgres/bin/pg_ctl" -D "$DATA_DIR/pgdata" -l "$LOGS/postgres.log" \
      -o "-p $PG_PORT -k $RUN -c listen_addresses=127.0.0.1 -c unix_socket_directories=$RUN" -w start >/dev/null
  fi
  # Ensure the application database exists (used with @data/backend/node_modules/pg).
  (cd "$APP/backend" && PG_PORT="$PG_PORT" node -e '
    const { Client } = require("pg");
    (async () => {
      const c = new Client({ host: "127.0.0.1", port: process.env.PG_PORT, user: "mikrotik", database: "postgres" });
      await c.connect();
      const r = await c.query("SELECT 1 FROM pg_database WHERE datname = $1", ["mikrotik_manager"]);
      if (!r.rowCount) await c.query("CREATE DATABASE mikrotik_manager");
      await c.end();
    })().catch((e) => { console.error(e); process.exit(1); });
  ')

  # ── Redis ──
  if [ ! -f "$RUN/redis.pid" ] || ! kill -0 "$(cat "$RUN/redis.pid")" 2>/dev/null; then
    say "Starting Redis on 127.0.0.1:$REDIS_PORT ..."
    "$RUNTIME/redis-server" --bind 127.0.0.1 --port "$REDIS_PORT" --requirepass "$REDIS_PASSWORD" \
      --dir "$DATA_DIR/redis" --daemonize yes --pidfile "$RUN/redis.pid" --logfile "$LOGS/redis.log" --appendonly no
  fi

  # ── InfluxDB ──
  if [ ! -f "$RUN/influx.pid" ] || ! kill -0 "$(cat "$RUN/influx.pid")" 2>/dev/null; then
    say "Starting InfluxDB on 127.0.0.1:$INFLUX_PORT ..."
    nohup "$RUNTIME/influxd" --bolt-path "$DATA_DIR/influx/influxd.bolt" \
      --engine-path "$DATA_DIR/influx/engine" --sqlite-path "$DATA_DIR/influx/influxd.sqlite" \
      --http-bind-address "127.0.0.1:$INFLUX_PORT" --reporting-disabled \
      >> "$LOGS/influx.log" 2>&1 &
    echo $! > "$RUN/influx.pid"
  fi
  if [ ! -f "$DATA_DIR/influx/.setup-done" ]; then
    say "Waiting for InfluxDB and running first-time setup ..."
    for _ in $(seq 1 60); do
      curl -fsS "http://127.0.0.1:$INFLUX_PORT/health" >/dev/null 2>&1 && break
      sleep 1
    done
    code="$(curl -s -o "$LOGS/influx-setup.out" -w '%{http_code}' -X POST "http://127.0.0.1:$INFLUX_PORT/api/v2/setup" \
      -H 'Content-Type: application/json' \
      --data @- <<EOF
{"username":"admin","password":"$INFLUXDB_ADMIN_PASSWORD","org":"$INFLUXDB_ORG","bucket":"$INFLUXDB_BUCKET","token":"$INFLUXDB_TOKEN"}
EOF
)"
    case "$code" in
      201|422) touch "$DATA_DIR/influx/.setup-done" ;;
      *) die "InfluxDB setup failed (HTTP $code): $(cat "$LOGS/influx-setup.out")" ;;
    esac
  fi

  # ── Backend (serves API + built frontend) ──
  if [ -f "$RUN/backend.pid" ] && kill -0 "$(cat "$RUN/backend.pid")" 2>/dev/null; then
    say "Backend already running (pid $(cat "$RUN/backend.pid"))."
  else
    say "Starting MikroTik Manager on http://127.0.0.1:$WEB_PORT ..."
    (
      cd "$APP/backend"
      export NODE_ENV=production
      export PORT="$WEB_PORT"
      export TZ="${TZ:-UTC}"
      export DATABASE_URL="postgresql://mikrotik@127.0.0.1:$PG_PORT/mikrotik_manager"
      export DB_PASSWORD="$DB_PASSWORD"
      export REDIS_URL="redis://127.0.0.1:$REDIS_PORT"
      export REDIS_PASSWORD="$REDIS_PASSWORD"
      export INFLUXDB_URL="http://127.0.0.1:$INFLUX_PORT"
      export INFLUXDB_TOKEN="$INFLUXDB_TOKEN"
      export INFLUXDB_ORG="$INFLUXDB_ORG"
      export INFLUXDB_BUCKET="$INFLUXDB_BUCKET"
      export JWT_SECRET="$JWT_SECRET"
      export ENCRYPTION_KEY="$ENCRYPTION_KEY"
      export CORS_ORIGIN="http://127.0.0.1:$WEB_PORT,http://localhost:$WEB_PORT"
      export SECRETS_DIR="$DATA_DIR/secrets"
      export BACKUPS_DIR="$DATA_DIR/backups"
      export FRONTEND_DIST="$APP/frontend/dist"
      export NETFLOW_BIND_PORT="$NETFLOW_PORT"
      export POLLER_ROLE=all
      nohup node dist/index.js >> "$LOGS/backend.log" 2>&1 &
      echo $! > "$RUN/backend.pid"
    )
  fi
  for _ in $(seq 1 90); do
    if curl -fsS "http://127.0.0.1:$WEB_PORT/api/health" >/dev/null 2>&1; then
      say ""
      say "MikroTik Manager is running: http://127.0.0.1:$WEB_PORT"
      say "First login: admin / admin (you must change the password immediately)."
      say "Data dir: $DATA_DIR"
      return 0
    fi
    if [ -f "$RUN/backend.pid" ] && ! kill -0 "$(cat "$RUN/backend.pid")" 2>/dev/null; then
      tail -30 "$LOGS/backend.log" >&2 || true
      die "Backend exited during startup; see $LOGS/backend.log"
    fi
    sleep 1
  done
  tail -30 "$LOGS/backend.log" >&2 || true
  die "Backend did not become healthy within 90s"
}

stop() {
  [ -f "$CONFIG" ] && . "$CONFIG"
  for svc in backend influx; do
    if [ -f "$RUN/$svc.pid" ]; then
      pid="$(cat "$RUN/$svc.pid")"
      if kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null || true
        for _ in $(seq 1 20); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
        kill -9 "$pid" 2>/dev/null || true
      fi
      rm -f "$RUN/$svc.pid"
    fi
  done
  if [ -f "$RUN/redis.pid" ]; then
    pid="$(cat "$RUN/redis.pid")"
    kill "$pid" 2>/dev/null || true
    rm -f "$RUN/redis.pid"
  fi
  if [ -x "$RUNTIME/postgres/bin/pg_ctl" ] && [ -f "$DATA_DIR/pgdata/postmaster.pid" ]; then
    pg_env "$RUNTIME/postgres/bin/pg_ctl" -D "$DATA_DIR/pgdata" -m fast stop >/dev/null 2>&1 || true
  fi
  say "Stopped."
}

status() {
  [ -f "$CONFIG" ] && . "$CONFIG"
  WEB_PORT="${WEB_PORT:-$WEB_PORT}"
  printf 'backend : '; pidfile_alive "$RUN/backend.pid" && echo "up (pid $(cat "$RUN/backend.pid"))" || echo down
  printf 'postgres: '; if [ -f "$DATA_DIR/pgdata/postmaster.pid" ] && kill -0 "$(head -1 "$DATA_DIR/pgdata/postmaster.pid")" 2>/dev/null; then echo up; else echo down; fi
  printf 'redis   : '; pidfile_alive "$RUN/redis.pid" && echo "up (pid $(cat "$RUN/redis.pid"))" || echo down
  printf 'influx  : '; pidfile_alive "$RUN/influx.pid" && echo "up (pid $(cat "$RUN/influx.pid"))" || echo down
  printf 'url     : %s\n' "http://127.0.0.1:${WEB_PORT}"
}

pidfile_alive() {
  [ -f "$1" ] && kill -0 "$(cat "$1")" 2>/dev/null
}

case "${1:-start}" in
  start) start ;;
  stop) stop ;;
  restart) stop; start ;;
  status) status ;;
  logs) tail -n 100 "$LOGS/backend.log" ;;
  *) die "Usage: $0 {start|stop|restart|status|logs}" ;;
esac
