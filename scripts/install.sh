#!/usr/bin/env bash
set -euo pipefail

# ---------------------------------------------------------------------------
# 3D Scene Composer - Ubuntu Server Installer, Test Runner & Launcher
# Run from the scripts/ folder (or anywhere):
#   cd scripts && ./install.sh
#
# Optional flags / env vars:
#   --no-start        Install, build, and test without starting the server
#   PORT=3001         Override the HTTP port (default: 3001)
# ---------------------------------------------------------------------------

NO_START=false
for arg in "$@"; do
  case "$arg" in
    --no-start) NO_START=true ;;
    -h|--help)
      echo "Usage: ./install.sh [--no-start]"
      echo "  --no-start   Install dependencies, build, and run tests without starting the server."
      echo "  PORT=3001    Set the listening port (default: 3001)."
      exit 0
      ;;
    *)
      echo "Unknown option: $arg"
      echo "Run './install.sh --help' for usage."
      exit 1
      ;;
  esac
done

PORT="${PORT:-3001}"
REQUIRED_NODE_MAJOR=20
INSTALL_NODE_MAJOR=22

# Resolve project root regardless of where the script is invoked from
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_ROOT"

# Simple formatted output helpers
if [ -t 1 ]; then
  C_BLUE='\033[1;34m'
  C_GREEN='\033[1;32m'
  C_YELLOW='\033[1;33m'
  C_RED='\033[1;31m'
  C_BOLD='\033[1m'
  C_RESET='\033[0m'
else
  C_BLUE='' C_GREEN='' C_YELLOW='' C_RED='' C_BOLD='' C_RESET=''
fi

info()    { printf "${C_BLUE}[INFO]${C_RESET} %s\n" "$*"; }
ok()      { printf "${C_GREEN}[ OK ]${C_RESET} %s\n" "$*"; }
warn()    { printf "${C_YELLOW}[WARN]${C_RESET} %s\n" "$*"; }
fail()    { printf "${C_RED}[FAIL]${C_RESET} %s\n" "$*" >&2; exit 1; }
section() { printf "\n${C_BOLD}=== %s ===${C_RESET}\n" "$*"; }

# Run a command with root privileges (for apt / system packages only)
run_privileged() {
  if [ "${EUID:-$(id -u)}" -eq 0 ]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1; then
    sudo "$@"
  else
    fail "Root privileges are required to install system packages ($*). Re-run as root or install sudo."
  fi
}

# Validate project layout
if [ ! -f "$PROJECT_ROOT/package.json" ] || [ ! -f "$PROJECT_ROOT/server/package.json" ] || [ ! -f "$PROJECT_ROOT/client/package.json" ]; then
  fail "Could not find project package.json files in $PROJECT_ROOT. Make sure you downloaded the full project folder."
fi

section "3D Scene Composer - Ubuntu Server Setup"
info "Project root: $PROJECT_ROOT"
info "Target port:  $PORT"

# ---------------------------------------------------------------------------
# 1. Check & install Ubuntu system dependencies
# ---------------------------------------------------------------------------
section "1/5 Checking system dependencies"

MISSING_APT_PKGS=()
command -v curl >/dev/null 2>&1    || MISSING_APT_PKGS+=(curl)
command -v gpg >/dev/null 2>&1     || MISSING_APT_PKGS+=(gnupg)
command -v python3 >/dev/null 2>&1 || MISSING_APT_PKGS+=(python3)
command -v make >/dev/null 2>&1    || MISSING_APT_PKGS+=(build-essential)
command -v g++ >/dev/null 2>&1     || MISSING_APT_PKGS+=(build-essential)
[ -f /etc/ssl/certs/ca-certificates.crt ] || MISSING_APT_PKGS+=(ca-certificates)

if [ "${#MISSING_APT_PKGS[@]}" -gt 0 ]; then
  # Deduplicate package list
  mapfile -t UNIQUE_PKGS < <(printf '%s\n' "${MISSING_APT_PKGS[@]}" | sort -u)
  if command -v apt-get >/dev/null 2>&1; then
    info "Installing missing system packages: ${UNIQUE_PKGS[*]}"
    run_privileged apt-get update -qq
    run_privileged env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${UNIQUE_PKGS[@]}"
    ok "System packages installed."
  else
    warn "apt-get not found; please ensure these tools are installed manually: ${UNIQUE_PKGS[*]}"
  fi
else
  ok "System build tools (curl, python3, make, g++) are already installed."
fi

# ---------------------------------------------------------------------------
# 2. Check & install Node.js (v20+ required; installs Node 22 LTS if needed)
# ---------------------------------------------------------------------------
section "2/5 Checking Node.js & npm"

NEED_NODE_INSTALL=false
if command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1; then
  NODE_VERSION="$(node -v)"
  NODE_MAJOR="${NODE_VERSION#v}"
  NODE_MAJOR="${NODE_MAJOR%%.*}"
  if [ "$NODE_MAJOR" -lt "$REQUIRED_NODE_MAJOR" ]; then
    warn "Found Node.js $NODE_VERSION, but v${REQUIRED_NODE_MAJOR}+ is required."
    NEED_NODE_INSTALL=true
  else
    ok "Found Node.js $NODE_VERSION and npm $(npm -v)."
  fi
else
  info "Node.js / npm not found."
  NEED_NODE_INSTALL=true
fi

if [ "$NEED_NODE_INSTALL" = true ]; then
  if ! command -v apt-get >/dev/null 2>&1; then
    fail "apt-get not available. Please install Node.js v${INSTALL_NODE_MAJOR}+ manually and re-run."
  fi
  info "Installing Node.js ${INSTALL_NODE_MAJOR}.x LTS via NodeSource..."
  NODESOURCE_SCRIPT="$(mktemp /tmp/nodesource-setup-XXXXXX.sh)"
  trap 'rm -f "$NODESOURCE_SCRIPT"' EXIT
  curl -fsSL "https://deb.nodesource.com/setup_${INSTALL_NODE_MAJOR}.x" -o "$NODESOURCE_SCRIPT"
  run_privileged bash "$NODESOURCE_SCRIPT"
  rm -f "$NODESOURCE_SCRIPT"
  trap - EXIT
  run_privileged env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nodejs
  ok "Installed Node.js $(node -v) and npm $(npm -v)."
fi

# ---------------------------------------------------------------------------
# 3. Install project npm dependencies (root, server, client)
# ---------------------------------------------------------------------------
section "3/5 Installing project dependencies"

info "Installing root dependencies..."
npm install --no-audit --no-fund

info "Installing server dependencies (includes tsx, better-sqlite3, sharp)..."
npm --prefix server install --no-audit --no-fund

# Ensure native addons (e.g. better-sqlite3) match the active Node.js ABI
# (needed if node_modules existed before Node.js was upgraded)
if ! node -e "const D = require('./server/node_modules/better-sqlite3'); new D(':memory:').close();" >/dev/null 2>&1; then
  warn "better-sqlite3 native binary does not match Node $(node -v); rebuilding..."
  npm --prefix server rebuild better-sqlite3
  node -e "const D = require('./server/node_modules/better-sqlite3'); new D(':memory:').close();" \
    || fail "better-sqlite3 still failed to load after rebuild."
  ok "Rebuilt better-sqlite3 for Node $(node -v)."
fi

info "Installing client dependencies..."
npm --prefix client install --no-audit --no-fund

# Verify key local binaries exist
[ -x "$PROJECT_ROOT/server/node_modules/.bin/tsx" ]  || fail "tsx binary missing after server npm install."
[ -x "$PROJECT_ROOT/server/node_modules/.bin/tsc" ]  || fail "tsc binary missing after server npm install."
[ -x "$PROJECT_ROOT/client/node_modules/.bin/vite" ] || fail "vite binary missing after client npm install."

ok "All npm dependencies installed and verified ($("$PROJECT_ROOT/server/node_modules/.bin/tsx" --version | head -n 1))."

# ---------------------------------------------------------------------------
# 4. Build server & client and run automated tests
# ---------------------------------------------------------------------------
section "4/5 Building application & running tests"

info "Building server and client for production..."
npm run build

[ -f "$PROJECT_ROOT/server/dist/server/src/index.js" ] || fail "Server build output missing: server/dist/server/src/index.js"
[ -f "$PROJECT_ROOT/client/dist/index.html" ]          || fail "Client build output missing: client/dist/index.html"
ok "Production build succeeded (server + client)."

info "Running backend integration tests (using isolated /tmp data directory)..."
TEST_EXIT=0
npm test || TEST_EXIT=$?

if [ "$TEST_EXIT" -ne 0 ]; then
  fail "Backend integration tests FAILED (exit code $TEST_EXIT). See output above."
fi
ok "All backend integration tests passed."

# ---------------------------------------------------------------------------
# Summary report
# ---------------------------------------------------------------------------
section "Installation & Test Report"
ok "Node.js:          $(node -v) (npm $(npm -v))"
ok "tsx runtime:      verified in server/node_modules/.bin/tsx"
ok "Server build:     passed (server/dist/server/src/index.js)"
ok "Client build:     passed (client/dist/index.html)"
ok "API test suite:   passed (all integration tests)"

if [ "$NO_START" = true ]; then
  info "--no-start specified; skipping server startup."
  info "To start the site later, run:  cd \"$PROJECT_ROOT\" && NODE_ENV=production PORT=$PORT npm start"
  exit 0
fi

# ---------------------------------------------------------------------------
# 5. Start the site, verify health, and print URLs
# ---------------------------------------------------------------------------
section "5/5 Starting 3D Scene Composer"

# Warn early if the target port is already listening
if command -v ss >/dev/null 2>&1 && ss -tln 2>/dev/null | grep -qE "[:.]${PORT}[[:space:]]"; then
  fail "Port $PORT is already in use. Stop the existing service or re-run with PORT=3002 ./install.sh"
fi

SERVER_PID=""
cleanup_server() {
  if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
    info "Stopping server (PID $SERVER_PID)..."
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
}
trap cleanup_server INT TERM EXIT

NODE_ENV=production PORT="$PORT" npm run start &
SERVER_PID=$!

# Poll /api/health until the server is ready (up to 15 seconds)
HEALTH_URL="http://127.0.0.1:${PORT}/api/health"
READY=false
for _ in $(seq 1 30); do
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then
    fail "Server exited unexpectedly during startup."
  fi
  if curl -fsS "$HEALTH_URL" >/dev/null 2>&1; then
    READY=true
    break
  fi
  sleep 0.5
done

if [ "$READY" != true ]; then
  fail "Server did not respond on $HEALTH_URL within 15 seconds."
fi

# Collect non-loopback IPv4 addresses for remote testing
SERVER_IPS=()
if command -v hostname >/dev/null 2>&1; then
  for ip in $(hostname -I 2>/dev/null || true); do
    case "$ip" in
      127.*|*:*) ;; # skip loopback and IPv6
      *) SERVER_IPS+=("$ip") ;;
    esac
  done
fi

printf "\n${C_GREEN}${C_BOLD}3D Scene Composer is running and healthy!${C_RESET}\n"
printf "Open one of these URLs in your browser to test:\n"
printf "  Local:   ${C_BOLD}http://localhost:%s${C_RESET}\n" "$PORT"
for ip in "${SERVER_IPS[@]}"; do
  printf "  Network: ${C_BOLD}http://%s:%s${C_RESET}\n" "$ip" "$PORT"
done
printf "  Health:  http://localhost:%s/api/health\n" "$PORT"
printf "  Admin:   http://localhost:%s/admin\n" "$PORT"
printf "\nIf connecting from another machine, ensure Ubuntu firewall allows TCP port %s (e.g. sudo ufw allow %s/tcp).\n" "$PORT" "$PORT"
printf "Press Ctrl+C to stop the server.\n\n"

wait "$SERVER_PID"
