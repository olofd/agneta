import assert from 'node:assert/strict';
import { createServer } from 'node:net';
import { once } from 'node:events';
import test from 'node:test';
import {
  AgnetaClient, connect, memoryTokenStore, NeedsPairingError, NotAllowedError, NotRunningError, ProtocolError,
  UnsupportedEnvironmentError, builds
} from '../dist/index.js';
import { agnetaLike, accessReport, catalogReport, standIn } from './stand-in.mjs';

async function freePort() {
  const server = createServer().listen(0, '127.0.0.1');
  await once(server, 'listening');
  const { port } = server.address();
  await new Promise((resolve) => server.close(resolve));
  return port;
}

async function setUp(t, options = {}) {
  const behaviour = agnetaLike(options);
  const agneta = await standIn(behaviour.answer);
  t.after(() => agneta.close());
  return { agneta, state: behaviour.state };
}

test('the defaults: the release port, its open URL, memory tokens', () => {
  const client = new AgnetaClient({ name: 'Example' });
  assert.equal(client.url, 'ws://127.0.0.1:47321/acp');
  assert.equal(client.openURL, 'agneta://open');
  assert.equal(client.agnetaName, 'Agneta');
  const dev = new AgnetaClient({ name: 'Example', build: 'dev' });
  assert.equal(dev.url, `ws://127.0.0.1:${builds.dev.port}/acp`);
  assert.equal(dev.openURL, 'agneta-dev://open');
  assert.equal(dev.agnetaName, 'Agneta Dev');
  const other = new AgnetaClient({ name: 'Example', port: 47341 });
  assert.equal(other.openURL, null);
  assert.equal(other.agnetaName, 'Agneta on port 47341');
  assert.equal(client.timeouts.pair, 310_000);
  assert.equal(client.state, 'disconnected');
  assert.throws(() => new AgnetaClient({}), TypeError);
});

test('first connect pairs with the scope, shows the code, keeps a remembered token and initializes', async (t) => {
  const { agneta } = await setUp(t);
  const tokens = memoryTokenStore();
  const client = new AgnetaClient({ name: 'Example', port: agneta.port, tokens, scope: { tools: 'workspace', providers: ['claude'], sandbox: 'contained' } });
  t.after(() => client.close());
  const codes = [], states = [], paired = [];
  client.on('pairingCode', (code) => codes.push(code));
  client.on('state', (state) => states.push(state));
  client.on('paired', (result) => paired.push(result.remembered));
  const access = await client.connect();
  assert.equal(access.workspace, '/tmp/agneta-stand-in/workspace');
  assert.equal(client.workspace, access.workspace);
  assert.deepEqual(codes, ['123456']);
  assert.deepEqual(states, ['connecting', 'pairing', 'connected']);
  assert.deepEqual(paired, [true]);
  assert.equal(client.remembered, true);
  assert.equal(client.pairingCode, null, 'cleared once pairing ends');
  assert.match(await tokens.load(), /^token-/);
  const [pair] = agneta.calls('agneta/pair');
  assert.deepEqual(pair.params, { name: 'Example', scope: { tools: 'workspace', providers: ['claude'], sandbox: 'contained' } });
  const [init] = agneta.calls('initialize');
  assert.equal(init.params.protocolVersion, 1);
  assert.equal(init.params._meta.agneta.token, await tokens.load());
  assert.deepEqual(init.params.clientCapabilities, {});
  assert.equal(init.params.clientInfo.name, 'Example');
  assert.deepEqual(client.extensions, ['agneta/policy', 'agneta/access', 'agneta/result']);
  // Connecting again while connected is a no-op.
  assert.equal(await client.connect(), access);
  assert.equal(agneta.calls('agneta/pair').length, 1);
});

test('an app declares the updates beyond ACP v1\'s core it shows (shows), and nothing by default', async (t) => {
  const { agneta } = await setUp(t);
  const client = new AgnetaClient({ name: 'Example', port: agneta.port, tokens: memoryTokenStore(), shows: ['compaction', 'notices'] });
  t.after(() => client.close());
  await client.connect();
  const [init] = agneta.calls('initialize');
  assert.deepEqual(init.params.clientCapabilities, { session: { compaction: {}, notices: {} } });
});

test('Allow Once keeps nothing', async (t) => {
  const { agneta } = await setUp(t, { remembered: false });
  const tokens = memoryTokenStore();
  const client = await connect({ name: 'Example', port: agneta.port, tokens });
  t.after(() => client.close());
  assert.equal(client.remembered, false);
  assert.equal(await tokens.load(), null);
});

test('a kept token connects without pairing; one Agneta no longer accepts is forgotten', async (t) => {
  const { agneta } = await setUp(t);
  const tokens = memoryTokenStore('kept-token');
  const client = new AgnetaClient({ name: 'Example', port: agneta.port, tokens });
  await client.connect({ pair: 'never' });
  assert.equal(agneta.calls('agneta/pair').length, 0);
  assert.equal(client.remembered, true);
  client.close();

  await tokens.save('removed-token');
  const removed = [];
  client.on('accessRemoved', (error) => removed.push(error.kind));
  await assert.rejects(client.connect({ pair: 'never' }), NeedsPairingError);
  assert.deepEqual(removed, ['needsPairing']);
  assert.equal(await tokens.load(), null);
  assert.equal(client.state, 'disconnected');
  assert.equal(agneta.calls('agneta/pair').length, 0, 'a quiet connect never opens the approval window');

  // No token at all: a quiet connect stops too.
  await assert.rejects(client.connect({ pair: 'never' }), NeedsPairingError);

  // The default pairs instead.
  await tokens.save('removed-token');
  await client.connect();
  assert.equal(agneta.calls('agneta/pair').length, 1);
  client.close();
});

test('pair: "always" pairs even with a usable token (a wider scope)', async (t) => {
  const { agneta } = await setUp(t);
  const client = new AgnetaClient({ name: 'Example', port: agneta.port, tokens: memoryTokenStore('kept-token') });
  t.after(() => client.close());
  await client.connect({ pair: 'always', scope: { tools: 'read' } });
  assert.deepEqual(agneta.calls('agneta/pair')[0].params.scope, { tools: 'read' });
  assert.equal(agneta.calls('initialize').length, 1);
});

test('Don\'t Allow is NotAllowedError and leaves the client disconnected', async (t) => {
  const { agneta } = await setUp(t, { handlers: { 'agneta/pair': () => ({ error: { code: -32002, message: 'Example wasn\'t allowed to use Agneta' } }) } });
  const client = new AgnetaClient({ name: 'Example', port: agneta.port });
  await assert.rejects(client.connect(), NotAllowedError);
  assert.equal(client.state, 'disconnected');
  assert.equal(client.connection, null);
});

test('before pairing: the catalog, setup, and waiting for a provider', async (t) => {
  let connected = false;
  const { agneta } = await setUp(t, {
    handlers: {
      'agneta/catalog': () => ({ result: catalogReport(connected) }),
      'agneta/setup': (message, peer) => {
        setTimeout(() => { connected = true; peer.notify('agneta/catalogChanged', { catalog: catalogReport(true) }); }, 30);
        return { result: { shown: true } };
      }
    }
  });
  const client = new AgnetaClient({ name: 'Example', port: agneta.port });
  t.after(() => client.close());
  const catalog = await client.catalog();
  assert.equal(catalog.connected, false);
  assert.equal(client.access, null, 'not paired yet');
  const changes = [];
  client.on('catalogChanged', (value) => changes.push(value.connected));
  await client.connect({ setup: 'claude' });
  const [setup] = agneta.calls('agneta/setup');
  assert.deepEqual(setup.params, { name: 'Example', kind: 'claude' });
  assert.deepEqual(changes, [true]);
  assert.equal(agneta.calls('agneta/pair').length, 1);
  assert.equal(client.state, 'connected');
});

test('setup is skipped when a provider is connected', async (t) => {
  const { agneta } = await setUp(t);
  const client = await connect({ name: 'Example', port: agneta.port, setup: true });
  t.after(() => client.close());
  assert.equal(agneta.calls('agneta/setup').length, 0);
  assert.equal(agneta.calls('agneta/catalog').length, 1);
});

test('accessChanged keeps the access report current', async (t) => {
  const { agneta } = await setUp(t);
  const client = await connect({ name: 'Example', port: agneta.port });
  t.after(() => client.close());
  const next = accessReport({ providers: [{ ...accessReport().providers[0], paused: true }] });
  const changed = client.next('accessChanged');
  agneta.notify('agneta/accessChanged', { access: next });
  const [access] = await changed;
  assert.equal(access.providers[0].paused, true);
  assert.equal(client.access.providers[0].paused, true);
  assert.equal((await client.refreshAccess()).providers[0].paused, false, 'agneta/access reads it again');
});

test('requestAccess asks for more, shows the code, and keeps the access it gets', async (t) => {
  const more = accessReport({ scope: { tools: 'workspace', folders: ['/Users/me/Music/Klang/'], sandbox: 'developer' } });
  const { agneta } = await setUp(t, {
    handlers: {
      'agneta/requestAccess': (message, peer) => {
        peer.notify('agneta/pairingCode', { code: '654321', name: 'Example' });
        if (message.params.scope.providers?.includes('chatgpt')) return { error: { code: -32002, message: 'Example wasn\'t given more access' } };
        return { result: { changed: true, access: more, unmet: [] } };
      }
    }
  });
  const client = await connect({ name: 'Example', port: agneta.port });
  t.after(() => client.close());
  const codes = [];
  client.on('pairingCode', (code) => codes.push(code));
  const result = await client.requestAccess({ tools: 'workspace', folders: ['/Users/me/Music/Klang'], sandbox: 'developer' });
  assert.equal(result.changed, true);
  assert.deepEqual(client.access.scope, more.scope);
  assert.deepEqual(codes, ['654321']);
  assert.equal(client.pairingCode, null, 'cleared once answered');
  assert.deepEqual(agneta.calls('agneta/requestAccess')[0].params, { scope: { tools: 'workspace', folders: ['/Users/me/Music/Klang'], sandbox: 'developer' } });
  await assert.rejects(client.requestAccess({ providers: ['chatgpt'] }), NotAllowedError);
  assert.deepEqual(client.access.scope, more.scope, 'a no changes nothing');
  assert.equal(client.pairingCode, null, 'cleared after a no too');
});

test('a requestAccess refused at once keeps the waiting request\'s code, and an undefined timeout is the pair timeout', async (t) => {
  const { agneta } = await setUp(t, {
    handlers: {
      'agneta/requestAccess': () => ({ error: { code: -32600, message: 'Another request waits on this connection' } })
    }
  });
  const client = await connect({ name: 'Example', port: agneta.port });
  t.after(() => client.close());
  const shown = client.next('pairingCode');
  agneta.notify('agneta/pairingCode', { code: '111111', name: 'Example' });
  await shown;
  await assert.rejects(client.requestAccess({ tools: 'workspace' }, { timeout: undefined }));
  assert.equal(client.pairingCode, '111111', 'the waiting request\'s code is still shown');
});

test('when Agneta isn\'t running and there\'s no environment: NotRunningError, and nothing is opened', async () => {
  const port = await freePort();
  const plain = new AgnetaClient({ name: 'Example', port });
  await assert.rejects(plain.connect(), (error) => error instanceof NotRunningError && error.openURL === null);
  assert.equal(plain.state, 'disconnected');
  assert.deepEqual(await plain.presence(), { state: 'unknown' });
  // A guide needs an environment to open anything with.
  await assert.rejects(plain.connect({ guide: () => true }), TypeError);
});

test('a dropped connection ends its sessions; with reconnect, it comes back quietly', async (t) => {
  const { agneta } = await setUp(t);
  const tokens = memoryTokenStore();
  const client = await connect({ name: 'Example', port: agneta.port, tokens, reconnect: { delay: 20 } });
  t.after(() => client.close());
  const session = await client.newSession();
  const ended = session.next('ended');
  const events = [];
  client.on('disconnected', (error) => events.push(`disconnected ${error.kind}`));
  client.on('reconnecting', (attempt) => events.push(`reconnecting ${attempt}`));
  const reconnected = client.next('reconnected');
  agneta.drop();
  const [end] = await ended;
  assert.equal(end.reason, 'disconnected');
  assert.equal(end.error.kind, 'connectionClosed');
  await reconnected;
  assert.deepEqual(events, ['disconnected connectionClosed', 'reconnecting 1']);
  assert.equal(client.state, 'connected');
  assert.equal(agneta.calls('agneta/pair').length, 1, 'reconnecting never pairs');
  assert.equal(client.sessions.length, 0);
});

test('reconnect stops, with accessRemoved, when Agneta no longer accepts the token', async (t) => {
  const { agneta, state } = await setUp(t);
  const tokens = memoryTokenStore();
  const client = await connect({ name: 'Example', port: agneta.port, tokens, reconnect: { delay: 20 } });
  t.after(() => client.close());
  state.tokens.clear(); // the user removed the app in Agneta, which closes its connections
  const removed = client.next('accessRemoved');
  agneta.drop();
  await removed;
  await new Promise((resolve) => setTimeout(resolve, 50));
  assert.equal(client.state, 'disconnected');
  assert.equal(await tokens.load(), null);
});

test('no reconnect after Allow Once, or after close()', async (t) => {
  const { agneta } = await setUp(t, { remembered: false });
  const client = await connect({ name: 'Example', port: agneta.port, reconnect: { delay: 10 } });
  const reconnecting = [];
  client.on('reconnecting', () => reconnecting.push(1));
  agneta.drop();
  await client.next('disconnected');
  await new Promise((resolve) => setTimeout(resolve, 50));
  assert.deepEqual(reconnecting, []);
  client.close();
});

test('an Agneta that tells apps nothing of their access is a ProtocolError', async (t) => {
  const { agneta } = await setUp(t, { handlers: { initialize: () => ({ result: { protocolVersion: 1, _meta: {} } }) } });
  await assert.rejects(connect({ name: 'Example', port: agneta.port, tokens: memoryTokenStore('kept-token') }), ProtocolError);
});

test('in a web page it refuses at once, rather than failing as not running', async () => {
  globalThis.document = {};
  try {
    await assert.rejects(new AgnetaClient({ name: 'Example', port: 1 }).connect(), UnsupportedEnvironmentError);
  } finally {
    delete globalThis.document;
  }
});

test('the raw layer: any request, notification listeners and the message tap', async (t) => {
  const { agneta } = await setUp(t);
  const client = await connect({ name: 'Example', port: agneta.port });
  t.after(() => client.close());
  const seen = [];
  client.connection.on('message', (message, direction) => seen.push(`${direction} ${message.method ?? 'result'}`));
  await assert.rejects(client.request('engine/own', {}), (error) => error.kind === 'methodNotFound');
  assert.deepEqual(await client.request('agneta/access', {}), client.access);
  const queued = [];
  client.onNotification('agneta/queued', (params) => queued.push(params.position));
  agneta.notify('agneta/queued', { sessionId: 'nobody', position: 4 });
  await client.next('queued');
  assert.deepEqual(queued, [4]);
  assert.deepEqual(seen.slice(0, 4), ['out engine/own', 'in result', 'out agneta/access', 'in result']);
});

test('pair: "always" pairs again on a client that is already connected', async (t) => {
  const { agneta } = await setUp(t);
  const client = await connect({ name: 'Example', port: agneta.port, tokens: memoryTokenStore('kept-token') });
  t.after(() => client.close());
  assert.equal(agneta.calls('agneta/pair').length, 0);
  await client.connect({ pair: 'always', scope: { tools: 'workspace' } });
  assert.equal(agneta.calls('agneta/pair').length, 1);
  assert.equal(client.state, 'connected');
});

test('Don\'t Allow on pairing again keeps the connection that works, and its sessions', async (t) => {
  const { agneta } = await setUp(t, { handlers: { 'agneta/pair': () => ({ error: { code: -32002, message: 'Example wasn\'t allowed to use Agneta' } }) } });
  const client = await connect({ name: 'Example', port: agneta.port, tokens: memoryTokenStore('kept-token') });
  t.after(() => client.close());
  const connection = client.connection;
  await assert.rejects(client.connect({ pair: 'always', scope: { tools: 'workspace' } }), NotAllowedError);
  assert.equal(client.state, 'connected');
  assert.equal(client.connection, connection);
});

test('the message tap never shows the token: initialize\'s nor the pairing result\'s', async (t) => {
  const { agneta } = await setUp(t);
  const client = new AgnetaClient({ name: 'Example', port: agneta.port, tokens: memoryTokenStore() });
  t.after(() => client.close());
  const seen = [];
  client.on('state', () => { client.connection?.on('message', (message) => seen.push(JSON.stringify(message))); });
  await client.connect();
  const token = await client.tokens.load();
  assert.ok(seen.some((line) => line.includes('[redacted]')), 'the tap saw the pairing and initialize');
  assert.ok(token === null || !seen.some((line) => line.includes(token)), 'no token in what the tap saw');
});

test('two connects at once share one connection and one pairing', async (t) => {
  const { agneta } = await setUp(t);
  const client = new AgnetaClient({ name: 'Example', port: agneta.port });
  t.after(() => client.close());
  const [first, second] = await Promise.all([client.connect(), client.connect()]);
  assert.equal(first, second);
  assert.equal(agneta.calls('agneta/pair').length, 1);
  assert.equal(agneta.peers.length, 1);
});

test('pair() and initialize() on their own leave the state right', async (t) => {
  let refuse = true;
  const { agneta } = await setUp(t, { handlers: { 'agneta/pair': () => (refuse ? { error: { code: -32002, message: 'no' } } : undefined) } });
  const client = new AgnetaClient({ name: 'Example', port: agneta.port });
  t.after(() => client.close());
  await client.catalog();
  assert.equal(client.state, 'connecting', 'open, not paired');
  await assert.rejects(client.pair(), NotAllowedError);
  assert.equal(client.state, 'connecting', 'still open: the app may ask again');
  refuse = false;
  await client.pair();
  assert.equal(client.state, 'connected');
});

test('waitForProvider: a timeout ends the wait', async (t) => {
  const { agneta } = await setUp(t, { handlers: { 'agneta/catalog': () => ({ result: catalogReport(false) }) } });
  const client = new AgnetaClient({ name: 'Example', port: agneta.port });
  t.after(() => client.close());
  await assert.rejects(client.waitForProvider('claude', { timeout: 30 }), (error) => error.kind === 'timeout');
});

test('close aborts an in-flight socket open and prevents a late upgrade from attaching', async () => {
  const sockets = [];
  class Socket extends EventTarget {
    readyState = 0;
    constructor() { super(); sockets.push(this); }
    close() { this.readyState = 3; }
  }
  const client = new AgnetaClient({ name: 'Example', WebSocket: Socket });
  const opening = client.open();
  client.close();
  await assert.rejects(opening, (error) => error.kind === 'aborted');
  sockets[0].readyState = 1;
  sockets[0].dispatchEvent(new Event('open'));
  assert.equal(client.connection, null);
  assert.equal(client.state, 'disconnected');
});

test('close during token loading prevents pairing or initialization', async (t) => {
  const { agneta } = await setUp(t);
  let loaded;
  const loading = new Promise((resolve) => { loaded = resolve; });
  let started;
  const entered = new Promise((resolve) => { started = resolve; });
  const client = new AgnetaClient({ name: 'Example', port: agneta.port, tokens: {
    load: () => { started(); return loading; }, save() {}, clear() {}
  } });
  const connecting = client.connect();
  await entered;
  client.close();
  loaded('kept-token');
  await assert.rejects(connecting, (error) => error.kind === 'aborted');
  assert.equal(agneta.calls('initialize').length, 0);
  assert.equal(agneta.calls('agneta/pair').length, 0);
  assert.equal(client.connection, null);
});

test('closing from a paired listener never opens another connection in direct pair()', async (t) => {
  const { agneta } = await setUp(t);
  const client = new AgnetaClient({ name: 'Example', port: agneta.port });
  client.on('paired', () => client.close());
  await assert.rejects(client.pair(), (error) => error.kind === 'connectionClosed');
  assert.equal(client.connection, null);
  assert.equal(agneta.calls('initialize').length, 0);
});

test('close from connected progress rejects rather than returning cleared access', async (t) => {
  const { agneta } = await setUp(t);
  const client = new AgnetaClient({ name: 'Example', port: agneta.port });
  await assert.rejects(client.connect({ onProgress: ({ step }) => { if (step === 'connected') client.close(); } }),
    (error) => error.kind === 'aborted' || error.kind === 'connectionClosed');
  assert.equal(client.connection, null);
});

test('close from connected state rejects direct initialize', async (t) => {
  const { agneta } = await setUp(t);
  const client = new AgnetaClient({ name: 'Example', port: agneta.port });
  client.on('state', (state) => { if (state === 'connected') client.close(); });
  await assert.rejects(client.initialize('kept-token'), (error) => error.kind === 'connectionClosed');
  assert.equal(client.connection, null);
});

test('a new connect after close does not inherit or get closed by the cancelled flow', async (t) => {
  const { agneta } = await setUp(t);
  let loadOld, entered, loads = 0;
  const loading = new Promise((resolve) => { loadOld = resolve; });
  const started = new Promise((resolve) => { entered = resolve; });
  const client = new AgnetaClient({ name: 'Example', port: agneta.port, tokens: {
    load: () => { if (++loads === 1) { entered(); return loading; } return 'kept-token'; }, save() {}, clear() {}
  } });
  t.after(() => client.close());
  const old = client.connect();
  const oldFailed = assert.rejects(old, (error) => error.kind === 'aborted');
  await started;
  client.close();
  const current = client.connect({ pair: 'never' });
  loadOld('kept-token');
  await oldFailed;
  assert.equal((await current).workspace, '/tmp/agneta-stand-in/workspace');
  assert.equal(client.state, 'connected');
  assert.equal(loads, 2);
});

test('a cancelled automatic reconnect cannot reschedule over a new explicit connection', async (t) => {
  const { agneta } = await setUp(t);
  let loadOld, entered, loads = 0;
  const loading = new Promise((resolve) => { loadOld = resolve; });
  const started = new Promise((resolve) => { entered = resolve; });
  const client = new AgnetaClient({ name: 'Example', port: agneta.port, reconnect: { delay: 1, maxDelay: 2 }, tokens: {
    load: () => { if (++loads === 2) { entered(); return loading; } return 'kept-token'; }, save() {}, clear() {}
  } });
  t.after(() => client.close());
  const attempts = [];
  client.on('reconnecting', (attempt) => attempts.push(attempt));
  await client.connect();
  agneta.drop();
  await started;
  client.close();
  await client.connect({ pair: 'never' });
  loadOld('kept-token');
  await new Promise((resolve) => setTimeout(resolve, 30));
  assert.equal(client.state, 'connected');
  assert.deepEqual(attempts, [1]);
  assert.equal(loads, 3);
});

test('the app\'s own connect while a quiet reconnect runs connects its own way: it pairs when the token is refused', async (t) => {
  const { agneta, state } = await setUp(t);
  let release, entered, loads = 0;
  const holding = new Promise((resolve) => { release = resolve; });
  const started = new Promise((resolve) => { entered = resolve; });
  const tokens = memoryTokenStore('kept-token');
  const load = tokens.load.bind(tokens);
  tokens.load = async () => { if (++loads === 2) { entered(); await holding; } return load(); };
  const client = new AgnetaClient({ name: 'Example', port: agneta.port, reconnect: { delay: 1, maxDelay: 2 }, tokens });
  t.after(() => client.close());
  await client.connect();
  agneta.drop();
  await started; // the quiet reconnect waits on the token store
  state.tokens.clear(); // meanwhile the user removed the app in Agneta
  const paired = agneta.calls('agneta/pair').length;
  const mine = client.connect();
  release();
  const access = await mine;
  assert.ok(access);
  assert.equal(agneta.calls('agneta/pair').length, paired + 1, 'the app\'s connect didn\'t pair');
  assert.equal(client.state, 'connected');
});

test('the app\'s own connect while a quiet reconnect runs still answers to its signal', { timeout: 5000 }, async (t) => {
  const { agneta } = await setUp(t);
  let entered, loads = 0;
  const started = new Promise((resolve) => { entered = resolve; });
  const tokens = memoryTokenStore('kept-token');
  const load = tokens.load.bind(tokens);
  // The quiet reconnect's token load never answers: only the signal can end the app's connect.
  tokens.load = async () => { if (++loads === 2) { entered(); await new Promise(() => {}); } return load(); };
  const client = new AgnetaClient({ name: 'Example', port: agneta.port, reconnect: { delay: 1, maxDelay: 2 }, tokens });
  t.after(() => client.close());
  await client.connect();
  agneta.drop();
  await started;
  const controller = new AbortController();
  const mine = client.connect({ signal: controller.signal });
  controller.abort();
  await assert.rejects(mine, (error) => error.name === 'AbortedError');
});

test('reconnect delays must be positive: a delay of 0 would retry in a tight loop', () => {
  for (const reconnect of [{ delay: 0 }, { delay: -1 }, { maxDelay: Number.NaN }]) {
    assert.throws(() => new AgnetaClient({ name: 'Example', reconnect }), TypeError, JSON.stringify(reconnect));
  }
  assert.ok(new AgnetaClient({ name: 'Example', reconnect: { delay: 10, maxDelay: 100 } }));
  // Left undefined, as options spread from elsewhere often are: the default.
  assert.ok(new AgnetaClient({ name: 'Example', reconnect: { delay: undefined, maxDelay: undefined } }));
});

test('close cancels a foreground connect waiting to take over from a quiet reconnect', { timeout: 5000 }, async (t) => {
  const { agneta } = await setUp(t);
  let entered, loads = 0;
  const started = new Promise((resolve) => { entered = resolve; });
  const tokens = memoryTokenStore('kept-token');
  const load = tokens.load.bind(tokens);
  tokens.load = async () => { if (++loads === 2) { entered(); await new Promise(() => {}); } return load(); };
  const client = new AgnetaClient({ name: 'Example', port: agneta.port, reconnect: { delay: 1, maxDelay: 2 }, tokens });
  t.after(() => client.close());
  await client.connect();
  agneta.drop();
  await started;
  const connecting = client.connect();
  client.close();
  await assert.rejects(connecting, (error) => error.name === 'AbortedError');
  assert.equal(client.state, 'disconnected');
  assert.equal(loads, 2);
});

test('close promptly rejects connect while a token load is still pending', async (t) => {
  const { agneta } = await setUp(t);
  let entered, release;
  const started = new Promise((resolve) => { entered = resolve; });
  const loading = new Promise((resolve) => { release = resolve; });
  const client = new AgnetaClient({ name: 'Example', port: agneta.port, tokens: {
    load: () => { entered(); return loading; }, save() {}, clear() {}
  } });
  const connecting = client.connect();
  const rejected = assert.rejects(connecting, (error) => error.kind === 'aborted');
  await started;
  client.close();
  try {
    await Promise.race([rejected, new Promise((_, reject) => setTimeout(() => reject(new Error('connect still waits on token load')), 100))]);
    assert.equal(agneta.calls('initialize').length, 0);
  } finally { release('kept-token'); }
});

test('a fresh manual connect owns the cycle after an automatic attempt fails', { timeout: 3000 }, async (t) => {
  const { agneta } = await setUp(t);
  let rejectOld, entered, loads = 0;
  const loading = new Promise((_, reject) => { rejectOld = reject; });
  const started = new Promise((resolve) => { entered = resolve; });
  const client = new AgnetaClient({ name: 'Example', port: agneta.port, reconnect: { delay: 1, maxDelay: 2 }, tokens: {
    load: () => { if (++loads === 2) { entered(); return loading; } return 'kept-token'; }, save() {}, clear() {}
  } });
  t.after(() => client.close());
  const attempts = [];
  let reconnected = 0;
  client.on('reconnecting', (attempt) => attempts.push(attempt));
  client.on('reconnected', () => reconnected++);
  await client.connect();
  agneta.drop();
  await started;
  const automatic = client.connect({ pair: 'never' }); // joins the attempt already in flight
  const manual = automatic.catch(() => client.connect({ pair: 'never' }));
  rejectOld(new Error('token read failed'));
  await manual;
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.deepEqual(attempts, [1]);
  assert.equal(reconnected, 0);
  assert.equal(client.state, 'connected');
  assert.equal(loads, 3);
});

test('leave requests idle shutdown only when explicitly requested and advertised', async (t) => {
  for (const [supported, quit] of [[true, true], [true, false], [false, true]]) {
    const { agneta } = await setUp(t, {
      extensions: supported ? ['agneta/leave'] : [],
      handlers: { 'agneta/leave': () => ({ result: {} }) }
    });
    const app = new AgnetaClient({ name: 'Example', port: agneta.port });
    await app.connect();
    await app.leave(quit ? { ifIdle: 'quit' } : {});
    assert.equal(app.state, 'disconnected');
    assert.deepEqual(agneta.calls('agneta/leave').map(call => call.params), supported && quit ? [{ ifIdle: 'quit' }] : []);
  }
});
