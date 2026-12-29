# Run a terminal worktree against preprod or staging locally

```bash
K=~/Projects/konoha/scripts
$K/worktree-setup.sh <worktree> --app-env preprod --build   # once, and after a merge of the base
$K/terminal-dev.sh <worktree>                               # prints the URL, Ctrl-C stops the app
```

`/mission` runs both. `terminal-dev.sh <worktree> --check` tests the backend and starts no app.
First used on FE-478 (2026-12-22); John confirmed the gateway rule the same day.

## Why there is a proxy

Each hosted api-gateway checks the browser `Origin` on a socket handshake and accepts only its own
terminal. Every localhost origin, on any port, gets 403. The symptom: the order button stays on
"Loading…" and the order stream never opens. REST works, because the Next proxy removes `Origin`.

`gateway-ws-proxy.cjs` listens on `127.0.0.1:8080` and opens each socket with the accepted Origin.
The first path segment picks the gateway, so one proxy serves all worktrees:

| `WS_GATEWAY_ENDPOINT` in the worktree | The proxy reads the gateway from |
|---|---|
| `ws://localhost:8080/preprod` | the main checkout's `env.preprod` |
| `ws://localhost:8080/staging` | the main checkout's `env.staging` |

- It refuses a page that is not on localhost. Without that, any website could use it to get past the
  gateway's Origin check.
- It returns the gateway's own handshake status and close codes, so the app reacts as it does when
  deployed.
- Production is not in it, on purpose.
- The port is 8080 because the terminal CSP allows only `ws://localhost:8080` and `8020`.

## The env files

**No address goes into this repo: it is public.** Addresses live in the terminal's `env.example` and
in the gitignored env files. The main checkout's `env.preprod` and `env.staging` each need:

- `WS_GATEWAY_ENDPOINT`: the gateway's `wss://` address. The terminal's `env.example` lists it.
- `WS_GATEWAY_ORIGIN`: the `https://` address of that environment's deployed terminal, with no path.
  Only the proxy reads it; the app ignores it.

`worktree-setup.sh` copies one to the worktree's `env.local`, adds a missing service URL from it, and
rewrites `WS_GATEWAY_ENDPOINT` to the proxy. The main checkout's own `env.local` points at the proxy
too.

- Staging has no catalog host (2026-12-28), so the market list does not load there. Test on preprod.
- `OMS_ENDPOINT`, `MDS_ENDPOINT`, `WS_SOCKET_ENDPOINT` and `WS_MDS_ENDPOINT` are unused since the
  gateway change (2026-12-11).
- `ACCESS_*` and `GITHUB_OAUTH_*` only feed the access gate. `next dev` leaves the gate open.
- Never copy secrets from a chat paste into a doc, a commit or a memory file.

## Pitfalls

- **Orders are real preprod orders** on the signed-in account. Use a small subaccount.
- **An env change needs a restart.** The app keeps the values it started with. `terminal-dev.sh`
  clears `.next` when `env.local` changed: a stale cache once put the page in a reload loop.
- **`DEV_APP=true` takes port 8080.** The synthetic backend stops whatever listens there, the proxy
  included. The other worktrees lose their sockets until `terminal-dev.sh <worktree> --check` runs.
- **Each port is its own origin.** Sign-in, layout and passkeys do not carry over from the deployed
  app.

## The proxy process

It starts on demand, runs from `~/.konoha` and stays up after the app stops, because other worktrees
use it. A reboot ends it, and the next `terminal-dev.sh` starts it again.

```bash
tail -f ~/.konoha/gateway-ws-proxy.log          # one line for each open, close and refusal
kill $(lsof -nP -iTCP:8080 -sTCP:LISTEN -t)     # stop it, for example after an edit of the script
```
