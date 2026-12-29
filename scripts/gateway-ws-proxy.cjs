#!/usr/bin/env node
// Local-only socket proxy between a terminal dev server and the hosted api-gateways.
// Each gateway refuses a browser socket from any Origin but its own terminal (403), localhost
// included. This proxy listens on 127.0.0.1:8080, opens each socket with the Origin the gateway
// expects, and pipes both ways. The first path segment picks the gateway, so one proxy serves every
// worktree: WS_GATEWAY_ENDPOINT=ws://localhost:8080/preprod or ws://localhost:8080/staging.
// terminal-dev.sh starts it. See docs/local-preprod-dev.md.
//
// This repo is public, so no address is in it. Each gateway comes from the terminal's gitignored
// env.<name>: WS_GATEWAY_ENDPOINT (its address) and WS_GATEWAY_ORIGIN (the Origin it accepts).
//
// Usage: ENV_DIR=<main checkout> WS_MODULE=<worktree>/node_modules/ws node gateway-ws-proxy.cjs
// Env:   PORT (8080: the terminal CSP allows ws://localhost:8080 and 8020 only)
const { readFileSync } = require('node:fs');
const http = require('node:http');
const path = require('node:path');
const { parseEnv } = require('node:util');
const { WebSocket, WebSocketServer } = require(process.env.WS_MODULE || 'ws');

const PORT = Number(process.env.PORT || 8080);
// Production is left out on purpose.
const GATEWAYS = ['preprod', 'staging'];
const ENV_DIR = process.env.ENV_DIR;
if (!ENV_DIR) {
  console.error('gateway-ws-proxy: ENV_DIR is not set');
  process.exit(1);
}
const LOCAL_HOSTS = new Set(['localhost', '127.0.0.1', '[::1]']);

const log = (...parts) => console.log(new Date().toISOString(), ...parts);

function isLocalPage(origin) {
  try {
    return LOCAL_HOSTS.has(new URL(origin).hostname);
  } catch {
    return false;
  }
}

// Read for each socket, so an edit of the env file needs no restart.
function readGateway(name) {
  const env = parseEnv(readFileSync(path.join(ENV_DIR, `env.${name}`), 'utf8'));
  const target = (env.WS_GATEWAY_ENDPOINT || '').replace(/\/+$/, '');
  // A ws:// address can be this proxy, which would then call itself.
  if (!target.startsWith('wss://')) throw new Error(`env.${name} has no wss:// WS_GATEWAY_ENDPOINT`);
  if (!env.WS_GATEWAY_ORIGIN) throw new Error(`env.${name} has no WS_GATEWAY_ORIGIN`);
  return { target, origin: env.WS_GATEWAY_ORIGIN };
}

function refuse(socket, status, reason) {
  socket.end(`HTTP/1.1 ${status} ${http.STATUS_CODES[status] || 'Error'}\r\nConnection: close\r\nContent-Length: 0\r\n\r\n`);
  log('refuse', status, reason);
}

// terminal-dev.sh reads this body to tell the proxy from another process on the port.
const server = http.createServer((_request, response) => response.end('konoha-gateway-ws-proxy\n'));
const sockets = new WebSocketServer({
  noServer: true,
  handleProtocols: (_offered, request) => request.selectedProtocol || false,
});

server.on('upgrade', (request, socket, head) => {
  socket.on('error', () => socket.destroy());
  // Any website can open a socket to localhost, and this proxy vouches for the Origin.
  if (!isLocalPage(request.headers.origin)) {
    return refuse(socket, 403, `origin ${request.headers.origin}`);
  }
  const [, name, route] = /^\/([^/?]+)(.*)$/.exec(request.url) || [];
  if (!GATEWAYS.includes(name)) {
    return refuse(socket, 404, `${request.url.split('?')[0]}: the path must start with /preprod or /staging`);
  }
  let gateway;
  try {
    gateway = readGateway(name);
  } catch (error) {
    return refuse(socket, 500, error.message);
  }

  // The app sends its session token as a sub-protocol. Never log the header.
  const offered = (request.headers['sec-websocket-protocol'] || '')
    .split(',')
    .map((protocol) => protocol.trim())
    .filter(Boolean);
  const label = `/${name}${route.split('?')[0]}`;
  const upstream = new WebSocket(gateway.target + route, offered, { headers: { Origin: gateway.origin } });
  const abandon = () => upstream.terminate();
  socket.once('close', abandon);

  // The page gets the gateway's own answer: a refused handshake stays a refused handshake.
  let answered = false;
  upstream.on('unexpected-response', (_req, response) => {
    answered = true;
    refuse(socket, response.statusCode, `${label}: the gateway's answer`);
    upstream.terminate();
  });
  upstream.on('error', (error) => {
    if (!answered) refuse(socket, 502, `${label}: ${error.message}`);
    answered = true;
  });
  upstream.on('open', () => {
    answered = true;
    socket.off('close', abandon);
    request.selectedProtocol = upstream.protocol;
    sockets.handleUpgrade(request, socket, head, (client) => pipe(client, upstream, label));
  });
});

function pipe(client, upstream, label) {
  log('open', label);
  const forward = (from, to) =>
    from.on('message', (data, isBinary) => {
      if (to.readyState === WebSocket.OPEN) to.send(data, { binary: isBinary });
    });
  forward(client, upstream);
  forward(upstream, client);

  const closeWith = (other) => (code, reason) => {
    log('close', label, code);
    // 1005 and 1006 are never sent on the wire; a dropped connection stays a dropped connection.
    if (code === 1005) other.close();
    else if (code === 1006) other.terminate();
    else other.close(code, reason);
  };
  client.once('close', closeWith(upstream));
  upstream.once('close', closeWith(client));
  client.on('error', (error) => log('client error', label, error.message));
}

server.on('error', (error) => {
  console.error(`gateway-ws-proxy: ${error.message}`);
  process.exit(1);
});
server.listen(PORT, '127.0.0.1', () => log(`gateway ws proxy on ws://127.0.0.1:${PORT}/{${GATEWAYS.join(',')}}`));
