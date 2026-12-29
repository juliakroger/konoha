#!/usr/bin/env bash
# worktree-setup.sh — make a worktree of the terminal repo runnable. Safe to run again.
#
# A worktree inherits no untracked file, and its submodules stay empty. The script:
#   - copies the env files from the main checkout, and never over one that the worktree already has.
#     Two layouts:
#       root (a tracked env.example, terminal#1546 on): scripts/with-env.mjs loads one root file,
#         env.local for `bun run dev`. Service URLs live in that file, so APP_ENV alone does not
#         pick a backend. The script copies env.local, env.dev, env.staging, env.preprod, env.prod.
#         Then it completes env.local: a service URL that is missing comes from the main checkout's
#         env.<profile> of its APP_ENV, and WS_GATEWAY_ENDPOINT goes through the local socket proxy,
#         because the hosted gateways refuse a socket from localhost (docs/local-preprod-dev.md).
#       per-app (an older branch): a tracked apps/<app>/.env.example marks the folder whose .env
#         `next dev` reads. When the main checkout has no apps/<app>/.env any more, the script
#         copies the main checkout's root env.local there instead.
#   - writes each submodule at the commit that the worktree pins, with no .git, so git sees nothing
#     to commit. The commit comes from the main checkout's submodule, which gets it over HTTPS when
#     it lacks it: `git submodule update` uses SSH, which pops the YubiKey dialog.
#   - installs node_modules in the worktree. A symlink to the main checkout resolves @tplus/* to
#     the main checkout's packages/. The install runs no lifecycle script, because /exam reads a
#     colleague's PR, and uses a scratch HOME, because Bun sends the tokens in ~/.npmrc.
#
# Usage:
#   worktree-setup.sh <worktree> [--app-env <development|staging|preprod|production>] [--build]
#       root layout: the worktree's env.local becomes a copy of the main checkout's env.<profile>
#         (staging -> env.staging, preprod -> env.preprod, production -> env.prod), APP_ENV set.
#       per-app layout: writes APP_ENV to apps/terminal/.env.
#       Without it the copied files stay as they are.
#       --build also builds the workspace packages. Typecheck and the UI specs need their dist/.
#         It runs the branch's own build scripts, so /exam does not pass it.
#
# Exit codes: 0 ok; 1 usage; 2 no env file to take the profile from, or the write failed;
#   3 the install failed; 4 the setup changed `git status`, so it can reach a commit or a review;
#   5 a submodule is not at its pin; 6 the package build failed.
set -euo pipefail

LEGACY_APP_ENV_FILE="apps/terminal/.env"
ROOT_ENV_FILES="env.local env.dev env.staging env.preprod env.prod"

usage() { sed -n '2,34p' "$0" >&2; exit 1; }
die() { code="$1"; shift; echo "worktree-setup: $*" >&2; exit "$code"; }
warn() { echo "worktree-setup: warning: $*" >&2; }

TARGET=""; APP_ENV_VALUE=""; BUILD=0
while [ $# -gt 0 ]; do
  case "$1" in
    --app-env) [ $# -ge 2 ] || usage; APP_ENV_VALUE="$2"; shift 2 ;;
    --build) BUILD=1; shift ;;
    -*) echo "unknown arg: $1" >&2; usage ;;
    *) [ -z "$TARGET" ] || usage; TARGET="$1"; shift ;;
  esac
done
[ -n "$TARGET" ] || usage

# resolveEnvName turns an unknown name into staging without a word, so a typo must stop here.
case "$APP_ENV_VALUE" in
  ""|development|staging|preprod|production) ;;
  *) die 1 "unknown APP_ENV: $APP_ENV_VALUE" ;;
esac

WT="$(git -C "$TARGET" rev-parse --show-toplevel)" || die 1 "not a git worktree: $TARGET"
MAIN="$(git -C "$WT" worktree list --porcelain | sed -n '1s/^worktree //p')"
[ "$WT" != "$MAIN" ] || die 1 "$WT is the main checkout, not a worktree"

ROOT_LAYOUT=0
git -C "$WT" ls-files --error-unmatch env.example >/dev/null 2>&1 && ROOT_LAYOUT=1

PROFILE_FILE=""
if [ -n "$APP_ENV_VALUE" ] && [ "$ROOT_LAYOUT" -eq 1 ]; then
  case "$APP_ENV_VALUE" in
    staging) PROFILE_FILE="env.staging" ;;
    preprod) PROFILE_FILE="env.preprod" ;;
    production) PROFILE_FILE="env.prod" ;;
    development) die 1 "the root env layout has no development profile; pick staging or preprod" ;;
  esac
  [ -f "$MAIN/$PROFILE_FILE" ] || die 2 "the main checkout has no $PROFILE_FILE to copy"
fi
if [ -n "$APP_ENV_VALUE" ] && [ "$ROOT_LAYOUT" -eq 0 ] && [ ! -f "$WT/$LEGACY_APP_ENV_FILE" ] \
  && [ ! -f "$MAIN/$LEGACY_APP_ENV_FILE" ] && [ ! -f "$MAIN/env.local" ]; then
  die 2 "the main checkout has neither $LEGACY_APP_ENV_FILE nor env.local to copy"
fi

STATUS_BEFORE="$(git -C "$WT" status --porcelain)"

if [ "$ROOT_LAYOUT" -eq 1 ]; then
  for name in $ROOT_ENV_FILES; do
    if [ -e "$WT/$name" ]; then
      echo "env: $name kept"
    elif [ -f "$MAIN/$name" ]; then
      cp -p "$MAIN/$name" "$WT/$name"
      echo "env: $name copied"
    fi
  done
else
  git -C "$WT" ls-files '*.env.example' | while IFS= read -r example; do
    dir="$(dirname "$example")"
    if [ -e "$WT/$dir/.env" ]; then
      echo "env: $dir/.env kept"
    elif [ -f "$MAIN/$dir/.env" ]; then
      cp -p "$MAIN/$dir/.env" "$WT/$dir/.env"
      echo "env: $dir/.env copied"
    elif [ -f "$MAIN/env.local" ]; then
      cp -p "$MAIN/env.local" "$WT/$dir/.env"
      echo "env: $dir/.env copied from the main checkout's env.local"
    else
      echo "env: $dir/.env not in the main checkout"
    fi
  done
fi

if [ -n "$APP_ENV_VALUE" ]; then
  if [ "$ROOT_LAYOUT" -eq 1 ]; then
    APP_ENV_FILE="env.local"
    cp -p "$MAIN/$PROFILE_FILE" "$WT/$APP_ENV_FILE"
    echo "env: env.local is a copy of the main checkout's $PROFILE_FILE"
  else
    APP_ENV_FILE="$LEGACY_APP_ENV_FILE"
  fi
  env_file="$WT/$APP_ENV_FILE"
  [ -f "$env_file" ] || die 2 "$APP_ENV_FILE was not copied"
  if grep -q '^APP_ENV=' "$env_file"; then
    sed -i '' "s/^APP_ENV=.*/APP_ENV=$APP_ENV_VALUE/" "$env_file"
  else
    # The leading newline protects a last line that has no newline of its own.
    printf '\nAPP_ENV=%s\n' "$APP_ENV_VALUE" >> "$env_file"
  fi
  grep -qx "APP_ENV=$APP_ENV_VALUE" "$env_file" || die 2 "APP_ENV was not written to $APP_ENV_FILE"
  echo "env: APP_ENV=$APP_ENV_VALUE in $APP_ENV_FILE"
fi

# A copy can predate a key, and the app then fails with no clear error ("Loading…", no markets).
# Only branches with the api-gateway read these keys.
if [ "$ROOT_LAYOUT" -eq 1 ] && [ -f "$WT/env.local" ] && grep -q '^WS_GATEWAY_ENDPOINT=' "$WT/env.example"; then
  env_file="$WT/env.local"
  env_value() { sed -n "s/^$1=//p" "$2" | tail -1; }
  profile="$(env_value APP_ENV "$env_file")"
  case "$profile" in
    production) source_file="$MAIN/env.prod" ;;
    *) source_file="$MAIN/env.${profile:-staging}" ;;
  esac
  for key in GATEWAY_ENDPOINT WS_GATEWAY_ENDPOINT CATALOG_ENDPOINT WS_CATALOG_ENDPOINT; do
    [ -z "$(env_value "$key" "$env_file")" ] || continue
    value=""
    [ ! -f "$source_file" ] || value="$(env_value "$key" "$source_file")"
    if [ -n "$value" ]; then
      printf '\n%s=%s\n' "$key" "$value" >> "$env_file"
      echo "env: $key added to env.local from $(basename "$source_file")"
    else
      warn "env.local has no $key, and neither does the main checkout's $(basename "$source_file")."
    fi
  done
  # The address picks the gateway, not APP_ENV: the two can differ. Production has no proxy.
  ws_url="$(env_value WS_GATEWAY_ENDPOINT "$env_file" | sed 's#/*$##')"
  gateway=""
  [ "$ws_url" != "ws://localhost:8080" ] || gateway="${profile:-staging}"
  for name in preprod staging; do
    [ -n "$ws_url" ] && [ -f "$MAIN/env.$name" ] || continue
    [ "$ws_url" != "$(env_value WS_GATEWAY_ENDPOINT "$MAIN/env.$name" | sed 's#/*$##')" ] || gateway="$name"
  done
  [ -z "$gateway" ] \
    || sed -i '' "s#^WS_GATEWAY_ENDPOINT=.*#WS_GATEWAY_ENDPOINT=ws://localhost:8080/$gateway#" "$env_file"
  echo "env: sockets use $(env_value WS_GATEWAY_ENDPOINT "$env_file")"
fi

# matches_pin <objects> <folder> <sha>: the folder has the files of the commit, unchanged. Build
# output does not count.
matches_pin() {
  local objects="$1" folder="$2" sha="$3" index result=1
  index="$(mktemp -u)"
  if GIT_INDEX_FILE="$index" git --git-dir="$objects" read-tree "$sha" 2>/dev/null; then
    pin_git() { GIT_INDEX_FILE="$index" git --git-dir="$objects" --work-tree="$folder" -c core.bare=false -C "$folder" "$@"; }
    pin_git update-index -q --refresh >/dev/null 2>&1 || true
    if [ -z "$(pin_git diff-files --name-only)" ] \
      && [ -z "$(pin_git ls-files --others --exclude-standard -x .turbo -x dist -x node_modules)" ]; then
      result=0
    fi
  fi
  rm -f "$index"
  return "$result"
}

# The staged gitlink, not HEAD's: during a merge the index already has the incoming pin.
while read -r pinned sub; do
  [ -n "$sub" ] || continue
  if [ -e "$WT/$sub/.git" ]; then
    copied="$(git -C "$WT/$sub" rev-parse HEAD)"
    [ "$pinned" = "$copied" ] || warn "$sub is an initialized submodule at $copied, but the pin is $pinned."
    continue
  fi
  # .git must be there: without it git answers for the terminal repo around the empty folder.
  [ -e "$MAIN/$sub/.git" ] || die 5 "$sub is not initialized in the main checkout, so there is no source for $pinned"
  objects="$(git -C "$MAIN/$sub" rev-parse --absolute-git-dir)"
  if ! git -C "$MAIN/$sub" cat-file -e "$pinned^{commit}" 2>/dev/null; then
    # HTTPS with the gh login: SSH pops the YubiKey dialog. The URL is the main checkout's, because
    # .gitmodules can come from a colleague's PR. The main checkout stays on its commit.
    url="$(git -C "$MAIN/$sub" remote get-url origin | sed -E 's#^(ssh://)?git@github\.com[:/]#https://github.com/#')"
    GIT_TERMINAL_PROMPT=0 git -C "$MAIN/$sub" -c credential.helper= \
      -c 'credential.helper=!gh auth git-credential' fetch --quiet --no-tags "$url" "$pinned" \
      || die 5 "cannot fetch $sub at $pinned from $url"
    echo "submodule: $sub $pinned fetched"
  fi
  if [ -n "$(ls -A "$WT/$sub" 2>/dev/null)" ]; then
    if matches_pin "$objects" "$WT/$sub" "$pinned"; then
      echo "submodule: $sub is at its pin ${pinned:0:9}"
      continue
    fi
    # The old copy can hold hand edits that git never saw, so it moves away instead of going.
    aside="$HOME/.konoha/replaced-submodules/$(basename "$WT")-$(basename "$sub")-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$(dirname "$aside")"
    mv "$WT/$sub" "$aside"
    find "$aside" -name node_modules -prune -exec rm -rf {} +
    echo "submodule: $sub was not at its pin; the old copy is in $aside"
  fi
  mkdir -p "$WT/$sub"
  git -C "$MAIN/$sub" archive "$pinned" | tar -x -C "$WT/$sub"
  matches_pin "$objects" "$WT/$sub" "$pinned" || die 5 "$sub does not match $pinned after the copy"
  echo "submodule: $sub copied at its pin ${pinned:0:9}"
done < <(git -C "$WT" ls-files -s | awk '$1 == "160000" { sha = $2; sub(/^[^\t]*\t/, ""); print sha " " $0 }')

if [ -f "$WT/bun.lock" ]; then
  REAL_HOME="$HOME"
  SCRATCH_HOME="$(mktemp -d)"
  trap 'rm -rf "$SCRATCH_HOME"' EXIT
  (
    cd "$WT" || exit 1
    export BUN_INSTALL_CACHE_DIR="${BUN_INSTALL_CACHE_DIR:-$REAL_HOME/.bun/install/cache}"
    export PATH="$REAL_HOME/.bun/bin:$PATH"
    export HOME="$SCRATCH_HOME"
    bun install --frozen-lockfile --ignore-scripts
  ) || die 3 "bun install failed in $WT"
else
  warn "$WT has no bun.lock, so nothing was installed."
fi

if [ "$BUILD" -eq 1 ]; then
  (
    cd "$WT" || exit 1
    [ ! -f .nvmrc ] || PATH="$HOME/.nvm/versions/node/$(cat .nvmrc)/bin:$PATH"
    export PATH="$HOME/.bun/bin:$PATH"
    node_modules/.bin/turbo run build --filter='@tplus/terminal^...' --output-logs=errors-only --ui=stream
  ) || die 6 "the package build failed in $WT"
  echo "packages: built"
fi

[ "$(git -C "$WT" status --porcelain)" = "$STATUS_BEFORE" ] \
  || die 4 "the setup changed git status in $WT. Do not commit it. Run: git -C $WT status"

# Node 26 has its own Web Storage global, and the storage specs fail on it with no real defect.
if [ -f "$WT/.nvmrc" ]; then
  NODE_BIN="$HOME/.nvm/versions/node/$(cat "$WT/.nvmrc")/bin"
  if [ -x "$NODE_BIN/node" ]; then
    echo "node: run gates and specs with PATH=\"$NODE_BIN:\$PATH\""
  else
    warn "the .nvmrc Node is not at $NODE_BIN, so specs can fail with no real defect."
  fi
fi

echo "ready: $WT"
echo "start: $(cd "$(dirname "$0")" && pwd)/terminal-dev.sh $WT"
