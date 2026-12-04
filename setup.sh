#!/usr/bin/env bash
# ARTIFEX setup: from a fresh checkout to a running, configured console in one command.
#
# When this script finishes:
#   - PostgreSQL is running and the schema is created
#   - ARTIFEX is built and running in the background (and restarts on failure)
#   - the admin password is set (saved to .artifex/credentials, mode 600)
#   - an LLM is ready: a local model through Ollama (default, no API key or
#     internet needed after setup), or a cloud API key if you pass one
#   - the console answers on http://127.0.0.1:8787
#
# Usage:
#   ./setup.sh [options]           install / reinstall and start
#   ./setup.sh status|start|stop|restart|logs   manage an existing install
#   ./setup.sh run                 run in the foreground (used by the Windows autostart)
#   ./setup.sh update [--force]    pull your branch and the original project, rebuild, restart
#   ./setup.sh rollback            go back to the version before the last update
#   ./setup.sh rebuild             rebuild and restart without changing the code
#
# Run ./setup.sh --help for all options. Re-running is safe: generated passwords
# are reused from .artifex/state.env and nothing that exists is overwritten
# without reason.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"
# Tools installed by --with-tools and the local toolchains must be on PATH for the
# app (and so for the agents' commands), however this script was started.
export PATH="$HOME/.local/bin:$ROOT/.toolchain/node/bin:$ROOT/.toolchain/go/bin:$PATH"

STATE_DIR="$ROOT/.artifex"
STATE_FILE="$STATE_DIR/state.env"
CRED_FILE="$STATE_DIR/credentials"
LOG_FILE="$STATE_DIR/artifex.log"
PID_FILE="$STATE_DIR/artifex.pid"
TOOLCHAIN_DIR="$ROOT/.toolchain"

GO_VERSION="1.27.3"          # matches go.mod
NODE_MAJOR="24"              # LTS used by the Dockerfile; 20 and 22 also build
NODE_MIN_MAJOR="20"
PG_CONTAINER="artifex-pg"
PG_DOCKER_PORT="5433"        # avoids clashing with a system Postgres on 5432
PROFILE_NAME="Setup default"
DEFAULT_LOCAL_MODEL="qwen3:8b"   # supports tool calling; ~5 GB download, needs ~8 GB free RAM
DEFAULT_LOCAL_CTX=32768          # Ollama's default context is far too small for agents
SERVICE_NAME="artifex"

# ── defaults (flags override, env vars seed) ──────────────────────────────
MODE=""                                  # docker | native (auto when empty)
DB_MODE=""                               # docker | system | dsn (native only)
PG_DSN="${ARTIFEX_PG_DSN:-}"
ADMIN_PASSWORD="${ARTIFEX_ADMIN_PASSWORD:-}"
ANTHROPIC_KEY="${ANTHROPIC_API_KEY:-}"
OPENAI_KEY="${OPENAI_API_KEY:-}"
LLM_MODEL="${ARTIFEX_LLM_MODEL:-}"
LLM_BASE_URL="${ARTIFEX_LLM_BASE_URL:-}"
LLM_SOURCE=""                            # local | anthropic | openai | none (auto when empty)
LOCAL_MODEL="${ARTIFEX_LOCAL_MODEL:-$DEFAULT_LOCAL_MODEL}"
LOCAL_CTX="$DEFAULT_LOCAL_CTX"
OLLAMA_URL="${OLLAMA_URL:-}"            # empty: install and run Ollama on this machine
SKIP_LLM=0
NO_SERVICE=0
WITH_TOOLS=0
API_TIMEOUT=120
SKIP_LLM_TEST=0
SKIP_BUILD=0
EXPOSE=0
PORT=8787
PROXY_PORT=8788
ASSUME_YES=0

# ── output helpers ─────────────────────────────────────────────────────────
if [ -t 1 ]; then C_I=$'\033[36m'; C_OK=$'\033[32m'; C_W=$'\033[33m'; C_E=$'\033[31m'; C_B=$'\033[1m'; C_0=$'\033[0m'
else C_I=""; C_OK=""; C_W=""; C_E=""; C_B=""; C_0=""; fi
info(){ printf '%s[*]%s %s\n' "$C_I" "$C_0" "$*"; }
ok(){   printf '%s[+]%s %s\n' "$C_OK" "$C_0" "$*"; }
warn(){ printf '%s[!]%s %s\n' "$C_W" "$C_0" "$*" >&2; }
die(){  printf '%s[x]%s %s\n' "$C_E" "$C_0" "$*" >&2; exit 1; }
step(){ printf '\n%s== %s ==%s\n' "$C_B" "$*" "$C_0"; }
have(){ command -v "$1" >/dev/null 2>&1; }
interactive(){ [ "$ASSUME_YES" -eq 0 ] && [ -t 0 ]; }
rand(){ LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c "${1:-24}" || true; }

usage(){
  cat <<'EOF'
ARTIFEX setup

Usage: ./setup.sh [options]
       ./setup.sh status | start | stop | restart | logs
       ./setup.sh update [--force] | rollback | rebuild

Updates: "update" merges your git branch and the original project
(github.com/sebastian93921/ARTIFEX), then rebuilds and restarts. Your database,
settings, model and password are kept. If the update clashes with the setup
changes, nothing is changed. "rollback" returns to the version before the last
update. "rebuild" rebuilds the current code without updating it.

Install modes:
  --mode docker          App and Postgres in Docker. Bundles the scanning tools
                         (nmap, ripgrep, playwright...). Default when Docker runs.
  --mode native          Build a native binary. Default when Docker is not running.

Database (native mode):
  --db docker            Postgres in a Docker container on 127.0.0.1:5433 (default
                         when Docker runs)
  --db system            Install/start the system PostgreSQL and create the database
  --db dsn --pg-dsn URL  Use an existing database, e.g.
                         postgres://user:pass@host:5432/artifex?sslmode=require

Admin account:
  --admin-password PW    Admin password (default: random, saved to
                         .artifex/credentials). Env: ARTIFEX_ADMIN_PASSWORD

LLM (stored as an LLM profile in the app, not in environment files).
Default: a local model through Ollama, with no API key and no data leaving the machine.
  --local-model NAME     Ollama model to download and use (default: qwen3:8b).
                         Bigger models are much better agents but need more memory,
                         e.g. qwen3:14b (~10 GB RAM) or qwen3:32b (~22 GB, GPU advised).
  --local-context N      Context window in tokens (default: 32768)
  --ollama-url URL       Use an Ollama already running elsewhere, e.g. http://127.0.0.1:11434
  --anthropic-key KEY    Use Anthropic's API instead. Env: ANTHROPIC_API_KEY
  --openai-key KEY       Use OpenAI's API instead. Env: OPENAI_API_KEY
  --model ID             Cloud model (default: claude-opus-5-5 or gpt-4o)
  --base-url URL         Another OpenAI-compatible endpoint (vLLM, LM Studio...)
  --no-llm               Skip LLM setup
  --skip-llm-test        Do not send a test request after saving the profile

Network:
  --port N               Console port (default 8787)
  --proxy-port N         Traffic-capture proxy port (default 8788)
  --expose               Listen on all interfaces instead of 127.0.0.1.
                         Only do this on a trusted, firewalled network.

Other:
  --skip-build           Native mode: reuse the existing ./artifex binary
  --with-tools           Native mode: also install the agents' tools (nmap, ripgrep,
                         dig, jq, Playwright + Chromium), like the Docker image has
  --no-service           Native mode: don't install a systemd/launchd service; start a
                         plain background process (another supervisor takes over)
  -y, --yes              Never prompt; use defaults
  -h, --help             Show this help
EOF
}

# ── state (generated secrets survive re-runs) ─────────────────────────────
load_state(){ [ -f "$STATE_FILE" ] && . "$STATE_FILE" || true; }
save_state(){ # save_state KEY VALUE
  mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
  touch "$STATE_FILE"; chmod 600 "$STATE_FILE"
  local tmp; tmp="$(mktemp "$STATE_DIR/.state.XXXXXX")"
  grep -v "^$1=" "$STATE_FILE" >"$tmp" || true
  printf "%s='%s'\n" "$1" "$2" >>"$tmp"
  mv "$tmp" "$STATE_FILE"; chmod 600 "$STATE_FILE"
}

# ── tiny JSON helpers (no jq dependency) ──────────────────────────────────
json_str(){ # quote a value for JSON; rejects control characters
  local s="$1"
  case "$s" in *[$'\n\r\t']*) die "Value contains a newline or tab; refusing to send it" ;; esac
  s=${s//\\/\\\\}; s=${s//\"/\\\"}
  printf '"%s"' "$s"
}
json_get(){ # json_get FIELD  (reads one JSON object on stdin; first match)
  sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\{0,1\}\([^\",}]*\)\"\{0,1\}.*/\1/p" | head -n1
}

BASE_URL=""
TOKEN=""
api(){ # api METHOD PATH [JSON]  → prints body; returns non-zero on HTTP >= 400
  local method="$1" path="$2" body="${3:-}" out code
  local args=(-sS -X "$method" -H 'Content-Type: application/json' -w '\n%{http_code}' --max-time "$API_TIMEOUT")
  [ -n "$TOKEN" ] && args+=(-H "Authorization: Bearer $TOKEN")
  [ -n "$body" ] && args+=(--data-binary @-)
  out="$(printf '%s' "$body" | curl "${args[@]}" "$BASE_URL$path")" || return 1
  code="${out##*$'\n'}"; out="${out%$'\n'*}"
  printf '%s' "$out"
  [ "$code" -lt 400 ]
}

# ── platform ───────────────────────────────────────────────────────────────
detect_platform(){
  case "$(uname -s)" in
    Linux) OS=linux ;; Darwin) OS=darwin ;;
    *) die "Unsupported OS $(uname -s). On Windows, use WSL2 or the prebuilt release archive." ;;
  esac
  case "$(uname -m)" in
    x86_64|amd64) ARCH=amd64; NODE_ARCH=x64 ;;
    aarch64|arm64) ARCH=arm64; NODE_ARCH=arm64 ;;
    *) die "Unsupported CPU architecture $(uname -m)" ;;
  esac
  have curl || die "curl is required. Install it with your package manager and re-run."
}

SUDO=""
need_root(){ # sets SUDO for commands that need root
  if [ "$(id -u)" -eq 0 ]; then SUDO=""
  elif have sudo; then SUDO="sudo"
  else die "This step needs root and sudo is not installed: $*"; fi
}

APT_UPDATED=0
apt_install(){ # apt_install PKG...  (refreshes package lists once per run)
  need_root "install $*"
  if [ "$APT_UPDATED" -eq 0 ]; then
    $SUDO env DEBIAN_FRONTEND=noninteractive apt-get update -q; APT_UPDATED=1
  fi
  $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends "$@"
}

sha256_of(){ if have sha256sum; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

docker_ready(){ have docker && docker info >/dev/null 2>&1; }
compose_ready(){ docker_ready && docker compose version >/dev/null 2>&1; }

port_busy(){ # port_busy PORT
  if have ss; then ss -ltnH "( sport = :$1 )" 2>/dev/null | grep -q .
  elif have lsof; then lsof -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1
  else (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; fi
}

# ── toolchains (native mode) ───────────────────────────────────────────────
ensure_go(){
  if have go; then
    # Go >= 1.21 fetches the go.mod toolchain automatically (GOTOOLCHAIN=auto).
    local v; v="$(go env GOVERSION 2>/dev/null | sed 's/^go//')"
    local major minor; major="${v%%.*}"; minor="$(echo "$v" | cut -d. -f2)"
    if [ "${major:-0}" -gt 1 ] || { [ "${major:-0}" -eq 1 ] && [ "${minor:-0}" -ge 21 ]; }; then
      ok "Go $v found (go.mod's Go $GO_VERSION is fetched automatically if needed)"
      return
    fi
    warn "Go $v is too old; installing Go $GO_VERSION locally"
  fi
  if [ -x "$TOOLCHAIN_DIR/go/bin/go" ]; then
    export PATH="$TOOLCHAIN_DIR/go/bin:$PATH"; ok "Using Go from $TOOLCHAIN_DIR/go"; return
  fi
  info "Downloading Go $GO_VERSION to $TOOLCHAIN_DIR/go"
  local tgz="go${GO_VERSION}.${OS}-${ARCH}.tar.gz" tmp; tmp="$(mktemp -d)"
  curl -fsSL "https://dl.google.com/go/$tgz" -o "$tmp/$tgz"
  curl -fsSL "https://dl.google.com/go/$tgz.sha256" -o "$tmp/sum"
  [ "$(sha256_of "$tmp/$tgz")" = "$(tr -d ' \n' <"$tmp/sum")" ] || die "Go download failed its checksum"
  mkdir -p "$TOOLCHAIN_DIR"; rm -rf "$TOOLCHAIN_DIR/go"
  tar -C "$TOOLCHAIN_DIR" -xzf "$tmp/$tgz"; rm -rf "$tmp"
  export PATH="$TOOLCHAIN_DIR/go/bin:$PATH"
  ok "Go $GO_VERSION installed (checksum verified)"
}

ensure_node(){
  if have node && have npm; then
    local major; major="$(node -p 'process.versions.node.split(".")[0]')"
    if [ "$major" -ge "$NODE_MIN_MAJOR" ]; then ok "Node.js $(node -v) found"; return; fi
    warn "Node.js $(node -v) is too old; installing Node.js $NODE_MAJOR locally"
  fi
  if [ -x "$TOOLCHAIN_DIR/node/bin/node" ]; then
    export PATH="$TOOLCHAIN_DIR/node/bin:$PATH"; ok "Using Node.js from $TOOLCHAIN_DIR/node"; return
  fi
  info "Downloading Node.js $NODE_MAJOR LTS to $TOOLCHAIN_DIR/node"
  local base="https://nodejs.org/dist/latest-v${NODE_MAJOR}.x" tmp line file sum
  tmp="$(mktemp -d)"
  curl -fsSL "$base/SHASUMS256.txt" -o "$tmp/SHASUMS256.txt"
  line="$(grep " node-v[0-9.]*-${OS}-${NODE_ARCH}\.tar\.gz\$" "$tmp/SHASUMS256.txt" | head -n1)"
  [ -n "$line" ] || die "No Node.js build found for ${OS}-${NODE_ARCH}"
  sum="${line%% *}"; file="${line##* }"
  curl -fsSL "$base/$file" -o "$tmp/$file"
  [ "$(sha256_of "$tmp/$file")" = "$sum" ] || die "Node.js download failed its checksum"
  mkdir -p "$TOOLCHAIN_DIR"; rm -rf "$TOOLCHAIN_DIR/node"; mkdir "$TOOLCHAIN_DIR/node"
  tar -C "$TOOLCHAIN_DIR/node" --strip-components=1 -xzf "$tmp/$file"; rm -rf "$tmp"
  export PATH="$TOOLCHAIN_DIR/node/bin:$PATH"
  ok "Node.js $(node -v) installed (checksum verified)"
}

# ── database (native mode) ─────────────────────────────────────────────────
db_docker(){
  docker_ready || die "--db docker needs a running Docker daemon"
  DB_PASS="${DB_PASS:-$(rand 24)}"; save_state DB_PASS "$DB_PASS"
  if docker ps -a --format '{{.Names}}' | grep -qx "$PG_CONTAINER"; then
    info "Reusing container $PG_CONTAINER"
    docker start "$PG_CONTAINER" >/dev/null
  else
    port_busy "$PG_DOCKER_PORT" && die "Port $PG_DOCKER_PORT is in use; free it or use --db system / --db dsn"
    info "Starting PostgreSQL 16 in container $PG_CONTAINER (127.0.0.1:$PG_DOCKER_PORT)"
    docker run -d --name "$PG_CONTAINER" --restart unless-stopped \
      -p "127.0.0.1:$PG_DOCKER_PORT:5432" \
      -e POSTGRES_USER=artifex -e POSTGRES_PASSWORD="$DB_PASS" -e POSTGRES_DB=artifex \
      -v artifex-pg:/var/lib/postgresql/data postgres:16-alpine >/dev/null
  fi
  info "Waiting for PostgreSQL"
  local i; for i in $(seq 1 60); do
    docker exec "$PG_CONTAINER" pg_isready -U artifex -d artifex >/dev/null 2>&1 && break
    [ "$i" -eq 60 ] && die "PostgreSQL did not become ready; check: docker logs $PG_CONTAINER"
    sleep 1
  done
  # Keep the stored password in sync with a reused volume.
  docker exec -i "$PG_CONTAINER" psql -q -U artifex -d artifex \
    -c "ALTER USER artifex WITH PASSWORD '$DB_PASS';" >/dev/null
  PG_DSN="postgres://artifex:${DB_PASS}@127.0.0.1:${PG_DOCKER_PORT}/artifex?sslmode=disable"
  ok "PostgreSQL ready"
}

pg_sql(){ # pg_sql "SQL"  → runs as the database superuser, prints tuples only
  local psql_cmd='cd / && psql -X -v ON_ERROR_STOP=1 -q -tA -d postgres'
  if [ "$OS" = darwin ]; then printf '%s\n' "$1" | sh -c "$psql_cmd"
  elif [ "$(id -u)" -eq 0 ]; then printf '%s\n' "$1" | su postgres -s /bin/sh -c "$psql_cmd"
  else printf '%s\n' "$1" | sudo -u postgres sh -c "$psql_cmd"; fi
}

db_system(){
  if ! have psql || { [ "$OS" = linux ] && ! ls /usr/lib/postgresql/*/bin/postgres >/dev/null 2>&1 && ! have postgres; }; then
    info "Installing PostgreSQL"
    if [ "$OS" = darwin ]; then
      have brew || die "Install Homebrew (https://brew.sh) or use --db docker / --db dsn"
      brew install postgresql@16 && brew link --force postgresql@16
    elif have apt-get; then apt_install postgresql
    elif have dnf; then need_root "install postgresql"; $SUDO dnf install -y postgresql-server; $SUDO postgresql-setup --initdb || true
    elif have pacman; then need_root "install postgresql"; $SUDO pacman -S --noconfirm postgresql
    else die "No supported package manager found; use --db docker or --db dsn"; fi
  fi
  info "Starting PostgreSQL"
  if [ "$OS" = darwin ]; then brew services start postgresql@16 >/dev/null
  else
    need_root "start postgresql"
    if have systemctl && [ -d /run/systemd/system ]; then $SUDO systemctl enable --now postgresql >/dev/null 2>&1 || true
    elif have service; then $SUDO service postgresql start >/dev/null 2>&1 || true
    fi
  fi
  local i; for i in $(seq 1 30); do
    pg_sql 'SELECT 1' >/dev/null 2>&1 && break
    [ "$i" -eq 30 ] && die "Could not reach the local PostgreSQL as its superuser"
    sleep 1
  done
  DB_PASS="${DB_PASS:-$(rand 24)}"; save_state DB_PASS "$DB_PASS"
  pg_sql "DO \$\$ BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='artifex') THEN CREATE ROLE artifex LOGIN PASSWORD '$DB_PASS';
    ELSE ALTER ROLE artifex WITH LOGIN PASSWORD '$DB_PASS'; END IF; END \$\$;"
  if ! pg_sql "SELECT 1 FROM pg_database WHERE datname='artifex'" | grep -q 1; then
    pg_sql "CREATE DATABASE artifex OWNER artifex;"
  fi
  local port; port="$(pg_sql 'SHOW port' | tr -d ' ')"
  PG_DSN="postgres://artifex:${DB_PASS}@127.0.0.1:${port:-5432}/artifex?sslmode=disable"
  ok "PostgreSQL ready (database 'artifex' on port ${port:-5432})"
}

# ── agent tools (optional, native mode) ───────────────────────────────────
# The same command-line tools the Docker image bundles, so agents have them here too.
install_agent_tools(){
  info "Installing the agents' command-line tools"
  if [ "$OS" = darwin ]; then
    have brew && brew install ripgrep jq nmap wget || warn "Install Homebrew to get ripgrep, jq, nmap and wget"
  elif have apt-get; then
    apt_install ca-certificates ripgrep curl wget vim git jq unzip dnsutils iputils-ping netcat-openbsd \
      inetutils-telnet whois nmap python3 python3-pip python3-venv
  else
    warn "Automatic tool install supports apt and Homebrew only; install nmap, ripgrep, jq and dig yourself"
  fi
  info "Installing Playwright and Chromium for the browser skills"
  mkdir -p "$HOME/.local"
  npm install -g --prefix "$HOME/.local" --no-audit --no-fund --loglevel=error @playwright/cli playwright \
    || { warn "Playwright install failed; browser skills won't work until it is installed"; return 0; }
  if "$HOME/.local/bin/playwright" install chromium; then
    if [ "$OS" = linux ]; then
      need_root "install Chromium's system libraries"
      $SUDO env "PATH=$PATH" "$HOME/.local/bin/playwright" install-deps chromium \
        || warn "Could not install Chromium's system libraries"
    fi
    ok "Agent tools installed"
  else
    warn "Chromium download failed; browser skills won't work until 'playwright install chromium' succeeds"
  fi
}

# ── build (native mode) ────────────────────────────────────────────────────
build_native(){
  if [ "$SKIP_BUILD" -eq 1 ] && [ -x ./artifex ]; then ok "Reusing existing ./artifex"; return; fi
  info "Building the web console (npm ci + static export)"
  ( cd web && npm ci --no-audit --no-fund --loglevel=error && npm run build:static )
  mkdir -p server/webui/dist
  rm -rf server/webui/dist/* server/webui/dist/.[!.]* 2>/dev/null || true
  cp -R web/out/. server/webui/dist/
  info "Compiling the single binary"
  local ver; ver="$(git describe --tags --always --dirty 2>/dev/null || echo dev)"
  CGO_ENABLED=0 go build -tags embedui -trimpath \
    -ldflags "-s -w -X main.version=$ver" -o artifex ./cmd/artifex
  ok "Built ./artifex ($ver)"
}

write_config(){
  local tmp; tmp="$(mktemp "$ROOT/.config.XXXXXX")"
  cat >"$tmp" <<JSON
{
  "database": {
    "dsn": "$PG_DSN"
  }
}
JSON
  chmod 600 "$tmp"; mv "$tmp" config.json
  ok "Wrote config.json (mode 600)"
}

# ── run (native mode) ──────────────────────────────────────────────────────
listen_addrs(){
  if [ "$EXPOSE" -eq 1 ]; then ADDR=":$PORT"; PROXY_ADDR=":$PROXY_PORT"
  else ADDR="127.0.0.1:$PORT"; PROXY_ADDR="127.0.0.1:$PROXY_PORT"; fi
}

systemd_user_ok(){ [ "$OS" = linux ] && have systemctl && systemctl --user show-environment >/dev/null 2>&1; }

native_stop(){
  if systemd_user_ok && systemctl --user list-unit-files "$SERVICE_NAME.service" >/dev/null 2>&1 \
     && [ -f "$HOME/.config/systemd/user/$SERVICE_NAME.service" ]; then
    systemctl --user stop "$SERVICE_NAME" 2>/dev/null || true
  fi
  if [ "$OS" = darwin ] && [ -f "$HOME/Library/LaunchAgents/com.artifex.console.plist" ]; then
    launchctl unload "$HOME/Library/LaunchAgents/com.artifex.console.plist" 2>/dev/null || true
  fi
  if [ -f "$PID_FILE" ]; then
    local pid; pid="$(cat "$PID_FILE")"
    if kill -0 "$pid" 2>/dev/null; then
      kill -TERM "$pid" 2>/dev/null || true
      local i; for i in $(seq 1 20); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
      kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null || true
    fi
    rm -f "$PID_FILE"
  fi
}

native_start(){
  listen_addrs
  mkdir -p "$STATE_DIR"
  if [ "$NO_SERVICE" -eq 0 ] && systemd_user_ok; then
    local unit="$HOME/.config/systemd/user/$SERVICE_NAME.service"
    mkdir -p "$(dirname "$unit")"
    cat >"$unit" <<EOF
[Unit]
Description=ARTIFEX console
After=network-online.target

[Service]
WorkingDirectory=$ROOT
ExecStart=$ROOT/start.sh -addr $ADDR -proxy $PROXY_ADDR
Environment=ARTIFEX_LANGUAGE=en
Environment=PATH=$PATH
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
EOF
    systemctl --user daemon-reload
    systemctl --user enable --now "$SERVICE_NAME" >/dev/null 2>&1
    systemctl --user restart "$SERVICE_NAME"
    save_state RUNNER systemd
    ok "Running as systemd user service '$SERVICE_NAME'"
    if have loginctl && ! loginctl show-user "$(id -un)" -p Linger 2>/dev/null | grep -q yes; then
      warn "The service stops when you log out. To keep it running: loginctl enable-linger $(id -un)"
    fi
  elif [ "$NO_SERVICE" -eq 0 ] && [ "$OS" = darwin ]; then
    local plist="$HOME/Library/LaunchAgents/com.artifex.console.plist"
    mkdir -p "$(dirname "$plist")"
    cat >"$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.artifex.console</string>
  <key>WorkingDirectory</key><string>$ROOT</string>
  <key>ProgramArguments</key><array>
    <string>$ROOT/start.sh</string><string>-addr</string><string>$ADDR</string>
    <string>-proxy</string><string>$PROXY_ADDR</string>
  </array>
  <key>EnvironmentVariables</key><dict><key>ARTIFEX_LANGUAGE</key><string>en</string></dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$LOG_FILE</string>
  <key>StandardErrorPath</key><string>$LOG_FILE</string>
</dict></plist>
EOF
    launchctl unload "$plist" 2>/dev/null || true
    launchctl load -w "$plist"
    save_state RUNNER launchd
    ok "Running as launchd agent com.artifex.console"
  else
    ARTIFEX_LANGUAGE=en nohup ./start.sh -addr "$ADDR" -proxy "$PROXY_ADDR" >>"$LOG_FILE" 2>&1 &
    echo $! >"$PID_FILE"
    save_state RUNNER nohup
    ok "Running in the background (pid $(cat "$PID_FILE"), log $LOG_FILE)"
  fi
}

# ── docker mode ────────────────────────────────────────────────────────────
set_env_var(){ # set_env_var KEY VALUE  (in .env; replaces active or commented line)
  local tmp; tmp="$(mktemp "$ROOT/.env.XXXXXX")"
  awk -v k="$1" -v v="$2" '
    BEGIN { done = 0 }
    $0 ~ "^[#[:space:]]*" k "=" { if (!done) { print k "=" v; done = 1 }; next }
    { print }
    END { if (!done) print k "=" v }' .env >"$tmp"
  chmod 600 "$tmp"; mv "$tmp" .env
}

install_docker_mode(){
  compose_ready || die "Docker with the compose plugin is required for --mode docker (or use --mode native)"
  listen_addrs
  [ -f .env ] || cp .env.example .env
  chmod 600 .env
  local pw; pw="$(sed -n 's/^POSTGRES_PASSWORD=//p' .env | head -n1)"
  if [ -z "$pw" ] || [ "$pw" = "change-me-please" ]; then
    set_env_var POSTGRES_PASSWORD "$(rand 24)"; ok "Generated a Postgres password in .env"
  fi
  set_env_var ARTIFEX_BIND_ADDR "$ADDR"
  set_env_var ARTIFEX_PROXY_ADDR "$PROXY_ADDR"
  if port_busy 5432 && ! docker compose ps --status running postgres 2>/dev/null | grep -q postgres; then
    die "Port 5432 is already in use (a local Postgres?). Stop it, or use --mode native."
  fi
  info "Building the image and starting containers (first build takes several minutes)"
  docker compose up -d --build
  save_state RUNNER docker
  ok "Containers started"
}

# ── post-start configuration (both modes) ──────────────────────────────────
wait_health(){
  info "Waiting for ARTIFEX to answer on $BASE_URL"
  local i; for i in $(seq 1 180); do
    if curl -fsS --max-time 3 "$BASE_URL/api/health" 2>/dev/null | grep -q '"ok":true'; then
      ok "ARTIFEX is up"; return
    fi
    sleep 1
  done
  warn "ARTIFEX did not answer within 3 minutes. Recent log output:"
  show_logs 40 || true
  die "Startup failed"
}

setup_admin(){
  local status initialized resp
  status="$(api GET /api/auth/status)" || die "Could not read admin status: $status"
  initialized="$(printf '%s' "$status" | json_get initialized)"
  if [ "$initialized" = "false" ]; then
    ADMIN_PASSWORD="${ADMIN_PASSWORD:-${SAVED_ADMIN_PASSWORD:-$(rand 20)}}"
    [ "${#ADMIN_PASSWORD}" -ge 8 ] || die "The admin password must be at least 8 characters"
    resp="$(api POST /api/auth/init "{\"password\":$(json_str "$ADMIN_PASSWORD")}")" \
      || die "Could not set the admin password: $resp"
    TOKEN="$(printf '%s' "$resp" | json_get token)"
    save_state SAVED_ADMIN_PASSWORD "$ADMIN_PASSWORD"
    ok "Admin password set"
  else
    [ -n "$ADMIN_PASSWORD" ] || ADMIN_PASSWORD="${SAVED_ADMIN_PASSWORD:-}"
    if [ -z "$ADMIN_PASSWORD" ]; then
      warn "An admin password already exists and this script doesn't know it."
      warn "Pass --admin-password to configure the LLM here, or reset it with ./reset-password.sh"
      return
    fi
    resp="$(api POST /api/auth/login "{\"username\":\"ARTIFEX\",\"password\":$(json_str "$ADMIN_PASSWORD")}")" \
      || { warn "Login with the known admin password failed: $resp"; ADMIN_PASSWORD=""; return; }
    TOKEN="$(printf '%s' "$resp" | json_get token)"
    save_state SAVED_ADMIN_PASSWORD "$ADMIN_PASSWORD"
    ok "Logged in with the existing admin password"
  fi
  mkdir -p "$STATE_DIR"
  umask 077
  cat >"$CRED_FILE" <<EOF
ARTIFEX console: $BASE_URL
Username:        ARTIFEX
Password:        $ADMIN_PASSWORD
EOF
  chmod 600 "$CRED_FILE"
}

choose_llm_source(){
  [ -n "$LLM_SOURCE" ] && return 0
  if [ "$SKIP_LLM" -eq 1 ]; then LLM_SOURCE=none
  elif [ -n "$ANTHROPIC_KEY" ]; then LLM_SOURCE=anthropic
  elif [ -n "$OPENAI_KEY$LLM_BASE_URL" ]; then LLM_SOURCE=openai
  elif interactive; then
    printf '\nWhich model should the agents use?\n'
    printf '  1) Local model through Ollama: no API key, nothing leaves this machine (default)\n'
    printf '  2) Anthropic API key\n  3) OpenAI API key\n  4) Decide later in the console\n'
    local choice key; read -rp "Choose [1]: " choice || true
    case "${choice:-1}" in
      2|3)
        read -rsp "API key (input hidden): " key || true; echo
        if [ -z "$key" ]; then LLM_SOURCE=none
        elif [ "$choice" = 2 ]; then ANTHROPIC_KEY="$key"; LLM_SOURCE=anthropic
        else OPENAI_KEY="$key"; LLM_SOURCE=openai; fi ;;
      4) LLM_SOURCE=none ;;
      *) LLM_SOURCE=local ;;
    esac
  else LLM_SOURCE=local
  fi
  return 0
}

# ── local model (Ollama) ───────────────────────────────────────────────────
ollama_ok(){ curl -fsS --max-time 3 "$OLLAMA_URL/api/version" >/dev/null 2>&1; }

start_ollama_bg(){
  mkdir -p "$STATE_DIR"
  OLLAMA_HOST=127.0.0.1:11434 nohup ollama serve >>"$STATE_DIR/ollama.log" 2>&1 &
  echo $! >"$STATE_DIR/ollama.pid"
  save_state OLLAMA_SELF_MANAGED 1
}

ensure_ollama(){
  if [ -n "$OLLAMA_URL" ]; then
    ollama_ok || die "No Ollama answering at $OLLAMA_URL"
    ok "Using Ollama at $OLLAMA_URL"; save_state SAVED_OLLAMA_URL "$OLLAMA_URL"; return 0
  fi
  OLLAMA_URL="http://127.0.0.1:11434"
  if ! have ollama; then
    info "Installing Ollama"
    if [ "$OS" = darwin ]; then
      have brew || die "Install Ollama from https://ollama.com/download (or install Homebrew) and re-run"
      brew install ollama
    else
      need_root "install Ollama"
      have zstd || ! have apt-get || apt_install zstd   # the installer unpacks .tar.zst archives
      local tmp; tmp="$(mktemp -d)"
      # Ollama's official Linux installer, saved to a file first so it can be inspected.
      curl -fsSL https://ollama.com/install.sh -o "$tmp/install.sh"
      $SUDO sh "$tmp/install.sh"
      rm -rf "$tmp"
    fi
  fi
  if ! ollama_ok; then
    if [ "$OS" = darwin ]; then brew services start ollama >/dev/null 2>&1 || true
    elif have systemctl && [ -d /run/systemd/system ] && systemctl cat ollama >/dev/null 2>&1; then
      need_root "start Ollama"; $SUDO systemctl enable --now ollama >/dev/null 2>&1 || true
    fi
  fi
  local i; for i in $(seq 1 10); do ollama_ok && break; sleep 1; done
  ollama_ok || start_ollama_bg          # no service manager: run it ourselves
  for i in $(seq 1 30); do ollama_ok && break; sleep 1; done
  ollama_ok || die "Ollama did not start; see $STATE_DIR/ollama.log"
  save_state SAVED_OLLAMA_URL "$OLLAMA_URL"
  ok "Ollama is running at $OLLAMA_URL"
}

ollama_pull(){ # ollama_pull MODEL  (streams progress)
  info "Downloading $1 (several GB the first time; later runs reuse it)"
  local line status completed total last="" pct lastpct=-1
  while IFS= read -r line; do
    case "$line" in *'"error"'*) die "Model download failed: $(printf '%s' "$line" | json_get error)" ;; esac
    status="$(printf '%s' "$line" | json_get status)"
    completed="$(printf '%s' "$line" | json_get completed)"; total="$(printf '%s' "$line" | json_get total)"
    if [ -n "$total" ] && [ -n "$completed" ] && [ "$total" -gt 0 ] 2>/dev/null; then
      pct=$((completed * 100 / total))
      if [ -t 1 ]; then printf '\r    %-28s %3d%%' "${status:0:28}" "$pct"
      elif [ $((pct / 25)) -ne $((lastpct / 25)) ]; then printf '    %s %d%%\n' "${status:0:28}" "$pct"; fi
      lastpct=$pct
    elif [ -n "$status" ] && [ "$status" != "$last" ]; then
      [ -t 1 ] && printf '\r%60s\r' ''
      printf '    %s\n' "$status"
    fi
    last="$status"
  done < <(curl -sSN --max-time 0 -X POST "$OLLAMA_URL/api/pull" -d "{\"model\":$(json_str "$1")}")
  [ -t 1 ] && printf '\r%60s\r' ''
  curl -fsS -X POST "$OLLAMA_URL/api/show" -d "{\"model\":$(json_str "$1")}" >/dev/null 2>&1 \
    || die "Model $1 is not available after the download. Check the name at https://ollama.com/library"
  ok "Model $1 is ready"
}

ollama_variant(){ # make a copy of LOCAL_MODEL with a usable context window → sets LOCAL_VARIANT
  LOCAL_VARIANT="artifex-$(printf '%s' "$LOCAL_MODEL" | tr '[:upper:]' '[:lower:]' | tr ':/.' '---')"
  local resp
  resp="$(curl -sS -X POST "$OLLAMA_URL/api/create" -d "{\"model\":$(json_str "$LOCAL_VARIANT"),\"from\":$(json_str "$LOCAL_MODEL"),\"parameters\":{\"num_ctx\":$LOCAL_CTX},\"stream\":false}" 2>&1 || true)"
  if ! printf '%s' "$resp" | grep -q '"success"'; then
    have ollama || die "Could not create $LOCAL_VARIANT: $resp"
    local mf; mf="$(mktemp)"
    printf 'FROM %s\nPARAMETER num_ctx %s\n' "$LOCAL_MODEL" "$LOCAL_CTX" >"$mf"
    OLLAMA_HOST="${OLLAMA_URL#http://}" ollama create "$LOCAL_VARIANT" -f "$mf" >/dev/null || die "Could not create $LOCAL_VARIANT"
    rm -f "$mf"
  fi
  ok "Created $LOCAL_VARIANT ($LOCAL_MODEL with a ${LOCAL_CTX}-token context)"
}

ollama_warmup(){ # load the model now so the first real request doesn't time out
  info "Loading the model into memory (can take a minute on CPU)"
  curl -sS --max-time 600 -X POST "$OLLAMA_URL/api/generate" \
    -d "{\"model\":$(json_str "$LOCAL_VARIANT"),\"prompt\":\"\",\"keep_alive\":\"30m\"}" >/dev/null 2>&1 || true
}

setup_llm(){
  local format key model base_url="$LLM_BASE_URL" ctxk=0 maxconc=0 timeout=900
  case "$LLM_SOURCE" in
    none) info "Skipping LLM setup. Add one later in the console: LLM configuration → New."; return 0 ;;
    anthropic) format=anthropic; key="$ANTHROPIC_KEY"; model="${LLM_MODEL:-claude-opus-5-5}" ;;
    openai) format=openai; key="$OPENAI_KEY"; model="${LLM_MODEL:-gpt-4o}" ;;
    local)
      # Ollama speaks the OpenAI format. It ignores the key, but the app's failover
      # pool only uses profiles with a non-empty key, so store a placeholder.
      format=openai; key=ollama; model="$LOCAL_VARIANT"; base_url="$OLLAMA_URL/v1"
      ctxk=$((LOCAL_CTX / 1024)); maxconc=1; timeout=3600 ;;
  esac
  [ -n "$TOKEN" ] || { warn "Not logged in, so the LLM profile was not created"; return 0; }

  # Update our own profile on re-runs instead of piling up duplicates.
  local list id="" body resp
  list="$(api GET /api/llm/profiles)" || list=""
  id="$(printf '%s' "$list" | tr '{' '\n' | grep "\"name\":\"$PROFILE_NAME\"" | json_get id || true)"
  body="{"
  [ -n "$id" ] && body+="\"id\":$id,"
  body+="\"name\":$(json_str "$PROFILE_NAME"),\"format\":\"$format\",\"model\":$(json_str "$model"),"
  body+="\"api_key\":$(json_str "$key"),\"streaming\":true,\"context_window_k\":$ctxk,"
  body+="\"max_concurrent\":$maxconc,\"max_timeout_seconds\":$timeout"
  [ -n "$base_url" ] && body+=",\"base_url\":$(json_str "$base_url")"
  body+="}"
  resp="$(api POST /api/llm/profiles "$body")" || die "Could not save the LLM profile: $resp"
  id="$(printf '%s' "$resp" | json_get id)"
  resp="$(api POST /api/llm/profiles/active "{\"id\":$id}")" || die "Could not activate the LLM profile: $resp"
  ok "LLM profile '$PROFILE_NAME' saved and active ($format, $model)"

  if [ "$SKIP_LLM_TEST" -eq 0 ]; then
    [ "$LLM_SOURCE" = local ] && ollama_warmup
    info "Sending one small test request to the model"
    # The test endpoint takes the connection settings from the request; profile_id only
    # supplies the stored key.
    local tbody="{\"profile_id\":$id,\"provider\":\"$format\",\"model\":$(json_str "$model"),\"streaming\":true"
    [ -n "$base_url" ] && tbody+=",\"base_url\":$(json_str "$base_url")"
    tbody+="}"
    if resp="$(API_TIMEOUT=600 api POST /api/llm/test "$tbody")" && ! printf '%s' "$resp" | grep -q '"ok":false'; then
      ok "The model answered"
    else
      warn "The test request failed. Check the key and model in LLM configuration. Response: ${resp:0:300}"
    fi
  fi
}

verify(){
  step "Checking the install"
  local s
  curl -fsS "$BASE_URL/api/health" | grep -q '"ok":true' && ok "Console answers at $BASE_URL" || warn "Health check failed"
  [ "$(api GET /api/auth/status | json_get initialized)" = true ] && ok "Admin account is set" || warn "Admin account is not set"
  if [ -n "$TOKEN" ]; then
    s="$(api GET /api/stats || true)"
    if [ "$(printf '%s' "$s" | json_get llm_configured)" = true ]; then ok "An LLM is configured"
    else warn "No LLM configured yet: agents will not explore until you add one"; fi
  fi
}

summary(){
  printf '\n%sARTIFEX is ready.%s\n\n' "$C_B" "$C_0"
  printf '  Console    %s\n' "$BASE_URL"
  printf '  Username   ARTIFEX\n'
  if [ -n "$ADMIN_PASSWORD" ]; then printf '  Password   saved in %s\n' "$CRED_FILE"; fi
  printf '  Proxy      %s (traffic capture)\n\n' "$PROXY_ADDR"
  printf '  Manage it: ./setup.sh status | stop | start | restart | logs\n'
  [ "$EXPOSE" -eq 0 ] && printf '  It listens on 127.0.0.1 only. From another machine: ssh -L %s:127.0.0.1:%s <this-host>\n' "$PORT" "$PORT"
  printf '\n  Next: sign in, set an asset scope, and create a task. See docs/local-guide.md.\n'
  printf '  Only test systems you own or are authorized to test.\n\n'
}

# ── management subcommands ─────────────────────────────────────────────────
show_logs(){
  local n="${1:-100}"; load_state
  case "${RUNNER:-}" in
    docker)  docker compose logs --tail "$n" artifex ;;
    systemd) journalctl --user -u "$SERVICE_NAME" -n "$n" --no-pager ;;
    *)       [ -f "$LOG_FILE" ] && tail -n "$n" "$LOG_FILE" ;;
  esac
}

run_foreground(){ # used by supervisors such as the Windows logon task
  detect_platform; load_state
  PORT="${SAVED_PORT:-8787}"; PROXY_PORT="${SAVED_PROXY_PORT:-8788}"; EXPOSE="${SAVED_EXPOSE:-0}"
  listen_addrs
  [ -x ./artifex ] || die "./artifex is missing; run ./setup.sh first"
  OLLAMA_URL="${SAVED_OLLAMA_URL:-}"
  if [ "${OLLAMA_SELF_MANAGED:-0}" = 1 ] && [ -n "$OLLAMA_URL" ] && ! ollama_ok; then start_ollama_bg; fi
  [ "${DB_MODE_SAVED:-}" = docker ] && docker start "$PG_CONTAINER" >/dev/null 2>&1 || true
  mkdir -p "$STATE_DIR"
  native_stop
  echo $$ >"$PID_FILE"
  save_state RUNNER foreground
  ARTIFEX_LANGUAGE=en exec ./start.sh -addr "$ADDR" -proxy "$PROXY_ADDR" >>"$LOG_FILE" 2>&1
}

manage(){
  detect_platform; load_state
  BASE_URL="http://127.0.0.1:${SAVED_PORT:-8787}"
  case "$1" in
    status)
      if curl -fsS --max-time 3 "$BASE_URL/api/health" 2>/dev/null | grep -q '"ok":true'; then
        ok "Running (${RUNNER:-unknown}) at $BASE_URL"
      else warn "Not answering at $BASE_URL (runner: ${RUNNER:-unknown})"; exit 1; fi ;;
    stop)
      case "${RUNNER:-}" in docker) docker compose stop ;; *) native_stop ;; esac
      ok "Stopped" ;;
    start|restart)
      PORT="${SAVED_PORT:-8787}"; PROXY_PORT="${SAVED_PROXY_PORT:-8788}"; EXPOSE="${SAVED_EXPOSE:-0}"
      case "${RUNNER:-}" in
        docker) docker compose up -d ;;
        "") die "Nothing installed yet; run ./setup.sh first" ;;
        foreground) die "This install is started by another supervisor (on Windows: setup-windows.cmd -Start)" ;;
        *) [ "$RUNNER" = nohup ] && NO_SERVICE=1
           native_stop; [ "${DB_MODE_SAVED:-}" = docker ] && docker start "$PG_CONTAINER" >/dev/null 2>&1 || true; native_start ;;
      esac
      wait_health ;;
    logs) show_logs 200 ;;
  esac
}

# ── main ───────────────────────────────────────────────────────────────────
# ── updates ────────────────────────────────────────────────────────────────
UPSTREAM_URL="https://github.com/sebastian93921/ARTIFEX.git"
UPSTREAM_BRANCH="main"

require_clean_checkout(){
  have git || die "git is needed for updates. Install it with your package manager."
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || die "This folder isn't a git checkout, so it can't update. Get it with: git clone -b <branch> <repository URL>"
  local dirty; dirty="$(git status --porcelain --untracked-files=no)"
  if [ -n "$dirty" ]; then
    warn "These files were changed locally, and updating could overwrite them:"
    printf '%s\n' "$dirty" | sed 's/^/      /' >&2
    die "Commit or undo those changes (git checkout -- <file>) and run the update again."
  fi
}

update_code(){ # sets UPDATED=1 when new code was merged
  UPDATED=0
  require_clean_checkout
  local branch prev ident=() src out conflicts
  branch="$(git rev-parse --abbrev-ref HEAD)"
  [ "$branch" != HEAD ] || die "Not on a branch; check out your branch (git checkout <branch>) first."
  if ! git remote get-url upstream >/dev/null 2>&1; then
    git remote add upstream "$UPSTREAM_URL"; info "Added the original project as git remote 'upstream'"
  fi
  prev="$(git rev-parse HEAD)"
  info "Checking for updates"
  if git remote get-url origin >/dev/null 2>&1; then
    git fetch --quiet origin || warn "Couldn't fetch your branch from origin; updating from the original project only"
  fi
  git fetch --quiet upstream "$UPSTREAM_BRANCH" || die "Couldn't reach $UPSTREAM_URL"
  # Merge commits need an author; use a neutral one if git has none configured.
  if [ -z "$(git config user.name || true)" ] || [ -z "$(git config user.email || true)" ]; then
    ident=(-c "user.name=ARTIFEX updater" -c "user.email=updater@localhost")
  fi
  # First your own branch (setup fixes), then the original project.
  for src in "origin/$branch" "upstream/$UPSTREAM_BRANCH"; do
    git rev-parse --verify -q "$src" >/dev/null || continue
    if ! out="$(git ${ident[@]+"${ident[@]}"} merge --no-edit "$src" 2>&1)"; then
      conflicts="$(git diff --name-only --diff-filter=U || true)"
      git merge --abort >/dev/null 2>&1 || true
      git reset --quiet --hard "$prev"
      if [ -n "$conflicts" ]; then
        warn "The update from $src clashes with the local setup changes in:"
        printf '%s\n' "$conflicts" | sed 's/^/      /' >&2
      else
        warn "Merging the update from $src failed: $(printf '%s' "$out" | tail -n 1)"
      fi
      die "Nothing was changed, and ARTIFEX keeps running the current version."
    fi
  done
  if [ "$(git rev-parse HEAD)" = "$prev" ]; then return 0; fi
  save_state LAST_GOOD_COMMIT "$prev"
  UPDATED=1
  ok "Updated $(git rev-parse --short "$prev") -> $(git rev-parse --short HEAD). New in this update:"
  git log --no-merges --format='      %s' "$prev..HEAD" | head -n 20
}

rebuild_and_restart(){
  load_state
  PORT="${SAVED_PORT:-8787}"; PROXY_PORT="${SAVED_PROXY_PORT:-8788}"; EXPOSE="${SAVED_EXPOSE:-0}"
  BASE_URL="http://127.0.0.1:$PORT"
  case "${RUNNER:-}" in
    "") die "Nothing installed yet; run ./setup.sh first" ;;
    docker)
      step "Rebuilding"
      docker compose up -d --build
      wait_health; ok "ARTIFEX is rebuilt and running"; return 0 ;;
  esac
  step "Rebuilding"
  ensure_go; ensure_node
  SKIP_BUILD=0; build_native
  case "$RUNNER" in
    foreground) ok "Built. Its supervisor starts the new version (on Windows: update-windows.cmd does this)." ;;
    *)
      step "Restarting"
      [ "$RUNNER" = nohup ] && NO_SERVICE=1
      listen_addrs
      native_stop
      [ "${DB_MODE_SAVED:-}" = docker ] && docker start "$PG_CONTAINER" >/dev/null 2>&1 || true
      native_start
      wait_health; ok "ARTIFEX is rebuilt and running at $BASE_URL" ;;
  esac
}

update_cmd(){
  detect_platform; load_state
  [ -n "${RUNNER:-}" ] || die "Nothing installed yet; run ./setup.sh first"
  step "Updating the code"
  update_code
  if [ "$UPDATED" -eq 0 ]; then
    ok "Already up to date"
    [ "${1:-}" = --force ] || return 0
  fi
  # Rebuild with the freshly updated script, so its fixes apply right away.
  exec "$ROOT/setup.sh" rebuild
}

rollback_cmd(){
  detect_platform; load_state
  [ -n "${LAST_GOOD_COMMIT:-}" ] || die "No earlier version is recorded; rollback is available after an update."
  require_clean_checkout
  step "Rolling back"
  git reset --quiet --hard "$LAST_GOOD_COMMIT"
  ok "Back on $(git rev-parse --short HEAD)"
  exec "$ROOT/setup.sh" rebuild
}

case "${1:-}" in
  status|start|stop|restart|logs) manage "$1"; exit ;;
  run) run_foreground ;;
  update) update_cmd "${2:-}"; exit ;;
  rollback) rollback_cmd; exit ;;
  rebuild) detect_platform; rebuild_and_restart; exit ;;
esac

while [ $# -gt 0 ]; do
  case "$1" in
    --mode) MODE="$2"; shift ;;
    --db) DB_MODE="$2"; shift ;;
    --pg-dsn) PG_DSN="$2"; DB_MODE="${DB_MODE:-dsn}"; shift ;;
    --admin-password) ADMIN_PASSWORD="$2"; shift ;;
    --anthropic-key) ANTHROPIC_KEY="$2"; shift ;;
    --openai-key) OPENAI_KEY="$2"; shift ;;
    --model) LLM_MODEL="$2"; shift ;;
    --base-url) LLM_BASE_URL="$2"; shift ;;
    --no-llm) SKIP_LLM=1 ;;
    --local-model) LOCAL_MODEL="$2"; LLM_SOURCE=local; shift ;;
    --local-context) LOCAL_CTX="$2"; shift ;;
    --ollama-url) OLLAMA_URL="${2%/}"; LLM_SOURCE=local; shift ;;
    --no-service) NO_SERVICE=1 ;;
    --with-tools) WITH_TOOLS=1 ;;
    --skip-llm-test) SKIP_LLM_TEST=1 ;;
    --skip-build) SKIP_BUILD=1 ;;
    --expose) EXPOSE=1 ;;
    --port) PORT="$2"; shift ;;
    --proxy-port) PROXY_PORT="$2"; shift ;;
    -y|--yes) ASSUME_YES=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "Unknown option: $1" ;;
  esac
  shift
done

detect_platform
load_state   # restores generated secrets (SAVED_ADMIN_PASSWORD, DB_PASS) from earlier runs
BASE_URL="http://127.0.0.1:$PORT"

printf '%sARTIFEX setup%s\n' "$C_B" "$C_0"
cat <<'EOF'
ARTIFEX runs LLM agents that execute shell commands on this machine.
Use an isolated machine or VM, and only test systems you are authorized to test.
EOF

if [ -z "$MODE" ]; then
  if compose_ready; then MODE=docker; else MODE=native; fi
fi
case "$MODE" in docker|native) ;; *) die "--mode must be docker or native" ;; esac
info "Install mode: $MODE"

port_busy "$PORT" && ! curl -fsS --max-time 2 "$BASE_URL/api/health" 2>/dev/null | grep -q artifex \
  && die "Port $PORT is used by another program; pick another with --port"

choose_llm_source

if [ "$LLM_SOURCE" = local ]; then
  step "Local model"
  ensure_ollama
  ollama_pull "$LOCAL_MODEL"
  ollama_variant
fi

if [ "$MODE" = docker ]; then
  step "Starting ARTIFEX in Docker"
  install_docker_mode
else
  step "Toolchains"
  ensure_go
  ensure_node
  [ "$WITH_TOOLS" -eq 1 ] && install_agent_tools
  step "Database"
  if [ -z "$DB_MODE" ]; then
    if [ -n "$PG_DSN" ]; then DB_MODE=dsn; elif docker_ready; then DB_MODE=docker; else DB_MODE=system; fi
  fi
  case "$DB_MODE" in
    docker) db_docker ;;
    system) db_system ;;
    dsn) [ -n "$PG_DSN" ] || die "--db dsn needs --pg-dsn"; ok "Using the database from --pg-dsn" ;;
    *) die "--db must be docker, system or dsn" ;;
  esac
  save_state DB_MODE_SAVED "$DB_MODE"
  write_config
  step "Building"
  build_native
  step "Starting"
  native_stop
  native_start
fi
save_state SAVED_PORT "$PORT"
save_state SAVED_PROXY_PORT "$PROXY_PORT"
save_state SAVED_EXPOSE "$EXPOSE"

wait_health
step "Configuring"
setup_admin
setup_llm
verify
summary
