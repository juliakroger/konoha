#!/usr/bin/env bash
# terminal-dev.sh — start the terminal app of a worktree with working REST and sockets.
#
# In order, and it stops at the first problem:
#   1. the worktree's env.local has every key the app needs (worktree-setup.sh writes them), and
#      the main checkout's env.<gateway> has the address and the Origin that the proxy uses;
#   2. the socket proxy runs (gateway-ws-proxy.cjs, one for all worktrees, port 8080). The hosted
#      gateways answer 403 to a browser socket from localhost, and the order button then stays on
#      "Loading…". The proxy outlives this script, because other worktrees use it too;
#   3. the gateway accepts a socket through the proxy, and REST and the catalog answer;
#   4. .next goes when env.local changed since the last start: Next inlines the URLs at build time;
#   5. the workspace packages are built, then `next dev` runs in the foreground.
#
# Usage: terminal-dev.sh <worktree> [--port <n>] [--check]
#   --port   default: the first free port from 3010
#   --check  steps 1 to 3 only
#
# Exit codes: 0 ok; 1 usage; 2 an env file is missing or incomplete; 3 a dev server already runs from
#   this worktree, or the port is taken; 4 another process holds port 8080, or the proxy did not
#   start; 5 the gateway or the catalog does not answer.
set -euo pipefail

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROXY_PORT=8080
PROXY_ID="konoha-gateway-ws-proxy"
PROXY_LOG="$HOME/.konoha/gateway-ws-proxy.log"

usage() { sed -n '2,20p' "$0" >&2; exit 1; }
die() { code="$1"; shift; echo "terminal-dev: $*" >&2; exit "$code"; }
warn() { echo "terminal-dev: warning: $*" >&2; }

TARGET=""; PORT_ARG=""; CHECK_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --port) [ $# -ge 2 ] || usage; PORT_ARG="$2"; shift 2 ;;
    --check) CHECK_ONLY=1; shift ;;
    -*) echo "unknown arg: $1" >&2; usage ;;
    *) [ -z "$TARGET" ] || usage; TARGET="$1"; shift ;;
  esac
done
[ -n "$TARGET" ] || usage
[[ "$PORT_ARG" =~ ^[0-9]*$ ]] || usage

WT="$(git -C "$TARGET" rev-parse --show-toplevel)" || die 1 "not a git worktree: $TARGET"
[ -d "$WT/apps/terminal" ] || die 1 "$WT has no apps/terminal"
MAIN="$(git -C "$WT" worktree list --porcelain | sed -n '1s/^worktree //p')"
ENV_FILE="$WT/env.local"
[ -f "$ENV_FILE" ] || die 2 "$WT has no env.local. Run worktree-setup.sh first."
[ -d "$WT/node_modules/ws" ] || die 2 "$WT has no node_modules. Run worktree-setup.sh first."

export PATH="$HOME/.bun/bin:$PATH"
if [ -f "$WT/.nvmrc" ]; then
  NODE_BIN="$HOME/.nvm/versions/node/$(cat "$WT/.nvmrc")/bin"
  [ ! -x "$NODE_BIN/node" ] || export PATH="$NODE_BIN:$PATH"
fi

env_value() { sed -n "s/^$1=//p" "${2:-$ENV_FILE}" | tail -1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/"; }
port_pid() { lsof -nP -iTCP:"$1" -sTCP:LISTEN -t 2>/dev/null | head -1 || true; }
http_code() { curl -s -o /dev/null -m 10 -w '%{http_code}' "$@" || true; }

# 1. env.local
missing=""
for key in APP_ENV GATEWAY_ENDPOINT WS_GATEWAY_ENDPOINT REOWN_PROJECT_ID FIREBASE_API_KEY FIREBASE_DATABASE_URL FIREBASE_PROJECT_ID; do
  [ -n "$(env_value "$key")" ] || missing="$missing $key"
done
[ -z "$missing" ] || die 2 "env.local has no value for:$missing. Run worktree-setup.sh $WT."
CATALOG="$(env_value CATALOG_ENDPOINT)"
if [ -z "$CATALOG" ] || [ -z "$(env_value WS_CATALOG_ENDPOINT)" ]; then
  warn "no catalog URL for APP_ENV=$(env_value APP_ENV): the market list does not load. Staging has no catalog host; test on preprod."
fi

if [ "$(env_value DEV_APP)" = "true" ]; then
  echo "backend: synthetic (DEV_APP=true), no gateway checks"
else
  WS_URL="$(env_value WS_GATEWAY_ENDPOINT)"
  case "$WS_URL" in
    "ws://localhost:$PROXY_PORT/preprod"|"ws://localhost:$PROXY_PORT/staging") ;;
    *) die 2 "WS_GATEWAY_ENDPOINT is $WS_URL, which does not go through the proxy. Run worktree-setup.sh $WT." ;;
  esac

  GATEWAY_FILE="$MAIN/env.${WS_URL##*/}"
  [ -f "$GATEWAY_FILE" ] || die 2 "$GATEWAY_FILE is missing. The proxy reads the gateway from it."
  case "$(env_value WS_GATEWAY_ENDPOINT "$GATEWAY_FILE")" in
    wss://*) ;;
    *) die 2 "$GATEWAY_FILE needs the gateway's wss:// address in WS_GATEWAY_ENDPOINT" ;;
  esac
  [ -n "$(env_value WS_GATEWAY_ORIGIN "$GATEWAY_FILE")" ] \
    || die 2 "$GATEWAY_FILE needs WS_GATEWAY_ORIGIN: the https:// address of that environment's terminal"

  # 2. the proxy
  proxy_is_up() { [ "$(curl -s -m 2 "http://127.0.0.1:$PROXY_PORT/" || true)" = "$PROXY_ID" ]; }
  if proxy_is_up; then
    echo "proxy: already running on port $PROXY_PORT"
  else
    holder="$(port_pid "$PROXY_PORT")"
    [ -z "$holder" ] || die 4 "port $PROXY_PORT is held by pid $holder: $(ps -o command= -p "$holder"). Stop it first."
    mkdir -p "$(dirname "$PROXY_LOG")"
    # Not from the worktree: worktree-cleanup.sh refuses while a process runs there.
    (cd "$HOME/.konoha" && ENV_DIR="$MAIN" WS_MODULE="$WT/node_modules/ws" PORT="$PROXY_PORT" \
      nohup node "$SCRIPTS/gateway-ws-proxy.cjs" >>"$PROXY_LOG" 2>&1 </dev/null &)
    for _ in $(seq 1 25); do proxy_is_up && break; sleep 0.2; done
    proxy_is_up || die 4 "the proxy did not start. See $PROXY_LOG"
    echo "proxy: started on port $PROXY_PORT, log $PROXY_LOG"
  fi

  # 3. the gateway. With no token it refuses the stream, but not with 403: that is the Origin check.
  code="$(http_code --http1.1 -H 'Origin: http://localhost:3010' -H 'Connection: Upgrade' \
    -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
    -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' "http${WS_URL#ws}/stream")"
  case "$code" in
    101|400|401) echo "sockets: the gateway accepts the origin ($code without a token)" ;;
    403) die 5 "the gateway refuses the proxy's Origin (403). Check WS_GATEWAY_ORIGIN in $GATEWAY_FILE." ;;
    *) die 5 "no usable answer from the gateway through the proxy ($code). See $PROXY_LOG" ;;
  esac
  code="$(http_code "$(env_value GATEWAY_ENDPOINT)/markets?page=0")"
  [ "$code" = 200 ] || die 5 "GET /markets on GATEWAY_ENDPOINT answered $code"
  echo "rest: the gateway answers"
  if [ -n "$CATALOG" ]; then
    code="$(http_code "$CATALOG/chains")"
    [ "$code" = 200 ] || die 5 "GET /chains on CATALOG_ENDPOINT answered $code"
    echo "catalog: answers"
  fi
fi
[ "$CHECK_ONLY" -eq 0 ] || { echo "check ok: $WT"; exit 0; }

# 4. one server per worktree: two share .next and break each other.
running="$(lsof -a -c node -d cwd -Fpn 2>/dev/null | awk -v dir="$WT/apps/terminal" '
  /^p/ { pid = substr($0, 2) } $0 == "n" dir { print pid; exit }' || true)"
[ -z "$running" ] || die 3 "pid $running already runs from $WT/apps/terminal. Stop it first; it keeps the env values it started with."

if [ -n "$PORT_ARG" ]; then
  DEV_PORT="$PORT_ARG"
  [ -z "$(port_pid "$DEV_PORT")" ] || die 3 "port $DEV_PORT is taken by pid $(port_pid "$DEV_PORT")"
else
  DEV_PORT=3010
  while [ -n "$(port_pid "$DEV_PORT")" ]; do DEV_PORT=$((DEV_PORT + 1)); done
fi

NEXT_DIR="$WT/apps/terminal/.next"
STAMP="$NEXT_DIR/.terminal-dev-env"
ENV_HASH="$(shasum -a 256 "$ENV_FILE" | cut -d' ' -f1)"
if [ -d "$NEXT_DIR" ] && [ "$(cat "$STAMP" 2>/dev/null || true)" != "$ENV_HASH" ]; then
  rm -rf "$NEXT_DIR"
  echo "cache: .next removed, env.local changed since it was built"
fi
mkdir -p "$NEXT_DIR"
echo "$ENV_HASH" > "$STAMP"

# 5. worktree-setup.sh installs with no lifecycle script, so nothing has built the packages.
(cd "$WT" && node_modules/.bin/turbo run build --filter='@tplus/terminal^...' --output-logs=errors-only --ui=stream)
echo "url: http://localhost:$DEV_PORT"
cd "$WT/apps/terminal"
PORT="$DEV_PORT" exec bun run dev
