# @agneta-ai/client

The official TypeScript client for [Agneta](https://github.com/olofd/agneta), the Mac menu bar app that lets other apps run AI work on the user's own plans and API keys (a ChatGPT or Claude plan, an OpenAI or Anthropic key) through Claude Code, Codex, Goose and OpenCode.

It speaks [Agneta's app protocol](https://github.com/olofd/agneta/blob/main/docs/APP_PROTOCOL.md) (the Agent Client Protocol over a local WebSocket, with Agneta's extensions) so your app doesn't have to: connecting, helping the user get and open Agneta, pairing, keeping the token, reconnecting, access changes, sessions, streaming, permissions, traces and every error, typed. Nothing of the protocol is hidden: a raw layer sends any request and shows every message.

- **No dependencies.** ESM, with type declarations.
- **Node 22 or later, and Electron's main process.** Agneta refuses connections from web pages and Electron renderers (anything that sends an `Origin` header), so the client says so rather than failing as "not running".
- **Its own versions.** The client is versioned apart from Agneta. Each release says which Agneta its features need: structured results (`ask`, `results`) need **Agneta 0.8.0** or later, so an app that uses them passes `minimumVersion: '0.8.0'`.
- **Before 1.0**, like Agneta's protocol: minor versions may change the API, and the [changelog](CHANGELOG.md) says how.

```sh
npm install @agneta-ai/client
```

Releases are published from GitHub Actions with [provenance](https://docs.npmjs.com/generating-provenance-statements): `npm audit signatures` checks that a download was built from this repository. To try unreleased changes, build it from here (`cd clients/typescript && npm ci && npm run build`) and depend on it by path (`"@agneta-ai/client": "file:../agneta/clients/typescript"`).

## Quick start

```js
import { AgnetaClient } from '@agneta-ai/client';
import { fileTokenStore } from '@agneta-ai/client/node';

const client = new AgnetaClient({
  name: 'Example App',                            // shown in Agneta's approval window
  tokens: fileTokenStore('/path/to/agneta-token') // keeps Always Allow's token (use the Keychain in a real app)
});
client.on('pairingCode', (code) => console.log(`Check that Agneta shows ${code}`));

await client.connect();                           // pairs the first time, then reuses the token

const session = await client.newSession({ policy: { tools: 'app-only', approval: 'never-ask' } });
const turn = session.prompt('Sort these notes by topic.');
for await (const text of turn.textStream()) process.stdout.write(text);
const { stopReason, usage } = await turn;
await session.close();
client.close();
```

That's all of it: `connect()` opens `ws://127.0.0.1:47321/acp`, pairs (Agneta's approval window), keeps the token if the user chose **Always Allow**, and initializes; `newSession()` opens a task in your app's own workspace; `prompt()` returns a turn you can both stream and await. [`examples/quickstart.mjs`](examples/quickstart.mjs) is the same as a script.

## Contents

- [Connecting](#connecting)
- [Getting Agneta](#getting-agneta)
- [Before pairing](#before-pairing)
- [Pairing and tokens](#pairing-and-tokens)
- [Access](#access)
- [Sessions](#sessions)
- [Turns](#turns)
- [Media and artwork](#media-and-artwork)
- [Structured results](#structured-results)
- [Model, effort, mode and instructions](#model-effort-mode-and-instructions)
- [Permissions](#permissions)
- [Traces](#traces)
- [Errors](#errors)
- [Events](#events)
- [The raw layer](#the-raw-layer)
- [Electron](#electron)
- [Reference](#reference)
- [Releasing](#releasing)

## Connecting

```js
const client = new AgnetaClient({
  name: 'Example App',
  build: 'release',        // or 'dev' for Agneta Dev (port 47331); or port: 47341, or url: 'ws://…'
  tokens,                  // a TokenStore (below); memory only by default
  scope: { tools: 'workspace', folders: ['/Users/me/Documents/Example Project'] },
  environment: nodeEnvironment(),   // finds and opens Agneta on this Mac (@agneta-ai/client/node); electronEnvironment in Electron
  minimumVersion: '0.5.0',          // optional: older is "outdated"
  permissions: (request) => 'allow',
  reconnect: true
});
```

`client.connect(options)` resolves with the [access report](#access). Its options:

| Option | Meaning |
| --- | --- |
| `pair` | `'if-needed'` (the default) pairs when there's no usable token. `'never'` stops with `NeedsPairingError` instead: a quiet connect at launch, which never opens the approval window. `'always'` pairs even with a usable token, to change the scope |
| `setup` | `true` or a provider kind: before pairing, when no provider (of that kind) is connected in Agneta, show Agneta's window for connecting one (`agneta/setup`) and wait until one is (event `setup`). Off by default: the approval window lets the user connect one in place too |
| `scope` | A scope for this pairing instead of the client's |
| `launch` | `'background'` opens an installed compatible host without showing the panel after the guide agrees. The default is `'foreground'`. |
| `guide` | Asks the user each question only they may answer (get Agneta, open it, update it, connect a provider): [Getting Agneta](#getting-agneta) |
| `onProgress` | Each step of the connect, in words (also the `progress` event) |
| `signal` | An `AbortSignal` |

**When Agneta isn't running**, the connection is refused. Without a `guide`, `connect()` rejects with what it found: `NotInstalledError` (`kind: 'notInstalled'`, with `installURL` and `homebrew`; `onDiskImage` when it's only on its disk image), `OutdatedError` (`kind: 'outdated'`), or `NotRunningError` (`kind: 'notRunning'`, with `openURL`). Without an `environment` it can only say `NotRunningError`. With a `guide`, it asks the user and carries on: [Getting Agneta](#getting-agneta). Only authorize opening on a user action or a saved startup preference.

A connection that something answered but refused is `ConnectionRefusedError` (`kind: 'refused'`): a web page, an Electron renderer, or a program other than Agneta on the port. One this app may not make at all is `NetworkBlockedError` (`kind: 'blocked'`): a sandboxed app without `com.apple.security.network.client`. One that was open and closed is `ConnectionClosedError` (`kind: 'connectionClosed'`).

`client.state` is `disconnected`, `connecting`, `pairing`, `connected` or `reconnecting` (event `state`). `client.close()` disconnects; open sessions end.

**Reconnecting.** With `reconnect: true` (or `{ delay, maxDelay }`, positive milliseconds), a dropped connection whose token was remembered reconnects by itself, quietly (it never pairs or asks anything), with backoff from 1 s to 30 s: events `reconnecting`, `reconnected`, or `accessRemoved` when Agneta no longer accepts the token. Agneta closes a connection's sessions with it, so sessions don't come back by themselves: load them again with `client.loadSession(id)`.

`@agneta-ai/client/node` also has `isListening(port)`, `waitForPort(port)` and `runningBuilds()` (which of the release and Agneta Dev are running), for choosing which Agneta to use.

## Getting Agneta

An app can take its user from nothing installed to a paired, working connection in one guided flow, without restarting (the recipe is [Getting Agneta](https://github.com/olofd/agneta/blob/main/docs/APP_PROTOCOL.md#getting-agneta) in the protocol). Give the client an `environment`, and `connect` a `guide` that shows each question in your own view and resolves to the user's answer:

```js
import { AgnetaClient } from '@agneta-ai/client';
import { electronEnvironment } from '@agneta-ai/client/node';

const client = new AgnetaClient({ name: 'Example App', tokens, environment: electronEnvironment({ app, shell }) });
await client.connect({
  setup: true,
  guide: (question) => panel.ask(question),         // { kind, title, detail, confirm, cancel, … } → true or false
  onProgress: (progress) => panel.show(progress),   // { step, title, detail, … }
  signal                                            // the panel's Cancel
});
```

| The user is here | Progress | The question (`guide`) | Then |
| --- | --- | --- | --- |
| Agneta answers on its port | `looking` | | Connects |
| Not installed | `notInstalled` | `install`: `installURL`, `homebrew` (show it with a Copy button) | Opens the install page with the Mac's architecture as its fragment (`https://agneta.dahlbom.io/get/#arm64`; nothing else in the URL), then `installing`: waits with no timeout, looking every second or two |
| Only on its disk image (or translocated) | `onDiskImage` | `install` with `onDiskImage: true` | Waits for the user to drag it into Applications |
| Installed (while installing) | `installed` | (the yes to `install` covers it) | Opens Agneta: `opening` |
| Installed, not running | `notRunning` | `open` | Opens Agneta: `opening` |
| Opening | `opening`, then `slow` | | At 15 s `slow` (macOS may be asking whether to open it), at 60 s `slow` with `keepWaiting: true` (offer Keep Waiting or Cancel; it waits meanwhile). Gives up after 5 minutes (`timeouts.open`) with `NotRunningError` |
| Too old for `minimumVersion` | `outdated` | `update`: `version`, `needed`, `running` | Opens Agneta if it isn't running, then waits while the user chooses Check for Updates… and Agneta relaunches |
| Running, no provider of the kind | `needsProvider` | `setup`: `kinds` (with `connect({ setup })`) | Agneta's window for connecting one: `settingUp`. An unpaired connection Agneta closes after 10 minutes is reopened quietly, and the wait goes on |
| Waiting at the approval window | `pairing` (`code` for an app Agneta can't verify) | | |
| Paired | `connected` | | |

- **One question per step**, each only the user answers. A no rejects with `DeclinedError` (`kind: 'declined'`, `question`): show the app's idle state, not an error. A yes to `install` covers opening Agneta once it's installed, in that flow.
- **Every question and step has `title` and `detail`** in plain English (and each question `confirm` and `cancel`), which an app may show as they are or replace.
- **At launch** (`pair: 'never'`), the guide is asked only to open Agneta, and only when a token is kept: someone who has used the app before. Nothing else is shown; a quiet reconnect never asks anything.
- **`minimumVersion`** (up to three numbers, `"0.5.0"`; anything else is a `TypeError`) is compared with the installed bundle's version before opening it, and with `agneta/catalog`'s `version` once connected. Versions compare by their numbers only (`0.5.0-beta` is `0.5.0`). An Agneta without `agneta/catalog` counts as 0.4.0, the last release without it. A development build of 0.10 or later says the version it's heading for (`0.10.0-dev`), compared by its numbers; an earlier one (`0.0.0`) or one without a bundle (`dev`) is never too old.
- **Timeouts:** `timeouts.open` (5 minutes; 0 for none) after opening, `timeouts.slow` (15 s) and `timeouts.keepWaiting` (60 s) for the `slow` steps. Installing has no timeout: the user cancels (`signal`). After a cancel nothing more is opened, and a question still on screen stops counting: a late yes does nothing. Should opening Agneta fail once it's installed, it's tried again at the next look.

### Background launch and departure

Give the client `nodeEnvironment()` or `electronEnvironment({ app, shell })`. When the user chose to reconnect at startup, try this once. A missing token or revoked grant should lead to a Connect action.

```ts
await client.connect({
  pair: 'never',
  launch: 'background',
  guide: question => question.kind === 'open'
})

// At application shutdown, after closing any other clients
await client.leave({ ifIdle: 'quit' })
```

Use `client.openAgneta({ launch: 'background' })` to start the host separately, or `client.openAgneta()` to show it. Custom environments implement `openInBackground` for quiet launch. A missing implementation returns false. Never auto-open on a later socket drop. Setup and approval remain visible when requested.

`leave()` defaults to staying open. A quit request is advisory and waits up to 750 ms for acknowledgement. Agneta checks for other clients, work and windows on disconnect. An independently opened host stays open. Older hosts just disconnect. See [the lifecycle contract](../../docs/APP_PROTOCOL.md#background-launch-and-departure).

**The parts, for a flow of your own.** `client.presence()` says where Agneta is, without its path: `running`, `notRunning` (with `location`, `applications` or `elsewhere`, and `version`), `onDiskImage`, `notInstalled`, `blocked` (this app may not connect at all) or `unknown` (no environment). `client.openInstallPage({ architecture })` and `client.openAgneta()` open, only after the user asked. `client.waitForAgneta({ installing, openWhenInstalled, opened, timeout, signal, onProgress })` resolves with the connection once Agneta answers. `client.installURL` and `client.homebrew` say where to get it; for Agneta Dev, `installURL` is the README's Build and run.

**Environments** (`@agneta-ai/client/node`):

| | Finds the app for `agneta://` | Opens |
| --- | --- | --- |
| `nodeEnvironment()` | LaunchServices through `osascript` (JavaScript for Automation, no Apple Events, about 0.1 s), with the bundle's identifier and version | `/usr/bin/open` |
| `electronEnvironment({ app, shell })` | `app.getApplicationInfoForProtocol` (main process; Electron is passed in, never imported) | `shell.openExternal` |

Both also look for `Agneta.app` (`Agneta Dev.app`) in `/Applications` and `~/Applications` (or the `folders` you pass) when LaunchServices has nothing (it doesn't see a copy just put in `~/Applications` until something opens it) or answers with a disk image's copy, and open such a copy by its path. A disk image is a read-only volume under `/Volumes` (`EROFS`), as Agneta itself decides; a writable external drive isn't one. Off macOS both know nothing (`presence()` says `unknown`) and open nothing. A handler whose bundle identifier isn't the build's (another app claiming `agneta://`) counts as not installed. An environment is `{ findHandler, readBundle?, openURL, architecture?, home?, lookupInterval? }`: write your own for anything else. `isAgnetaInstalled(build)` answers the question alone, `macArchitecture()` gives the Mac's architecture (`arm64` on Apple silicon even under Rosetta; null off macOS), and `findInFolders` and `isReadOnly` are the folder look and the read-only check.

**What the app learns** is whether Agneta is installed (and whether in Applications), its version, and whether it's running: what any Mac app can find out from LaunchServices. The client doesn't look for Homebrew or other apps, never returns the path, and sends nothing anywhere; the install page's URL carries only the architecture, in the fragment, which the browser keeps to itself.

## Before pairing

Two calls work on a connection that hasn't paired, so your app can tell whether there's anything to ask for:

```js
const catalog = await client.catalog();          // agneta/catalog
if (!catalog.providers.find((p) => p.kind === 'claude')?.connected) {
  await client.setup({ kind: 'claude' });        // agneta/setup: Agneta's add-provider window, naming your app
  await client.waitForProvider('claude');        // until agneta/catalogChanged says one is connected
}
await client.connect();
```

The catalog lists each provider kind (`claude`, `chatgpt`, `anthropic-key`, `openai-key`) with its name, whether one is `connected`, and its engines with the modes each can provide (`sandboxLevels`, `uncontained`); the engines on this Mac with their `state`; and `connected`. It never names the user's accounts. Event `catalogChanged` follows changes. `connect({ setup: 'claude' })` does the same in one call. Ask for setup only when the user asked to connect.

## Pairing and tokens

The scope says what your app will need; Agneta's approval window shows it to the user, who can give less:

```js
const result = await client.pair({
  tools: 'workspace',                 // app-only | read | workspace: the most built-in tools its sessions will use
  folders: ['/Users/me/Documents/Example Project'],
  providers: ['claude'],              // or 'all'; left out, the user picks
  engines: ['claude-code'],           // or 'all'; left out, every engine
  sandbox: 'contained'                // contained | developer | any
});
result.remembered;   // Always Allow (true) or Allow Once (false)
result.unmet;        // what wasn't given: [{ provider: 'chatgpt', reason: 'not connected in Agneta' }, …]
```

`connect()` calls `pair()` for you when it needs to (with the client's `scope`); `pair()` also initializes. While the window waits, an app Agneta can't verify (ad hoc or unsigned builds) gets a six-digit code: show it (`client.on('pairingCode', …)`, or `client.pairingCode`). The user allows your app only if it matches Agneta's. A scope Agneta can't accept is refused before the user is asked (`UnenforceableError`); **Don't Allow**, closing the window or leaving it for 5 minutes is `NotAllowedError`. Pairing waits up to 310 s (`timeouts.pair`); Agneta 0.9.1 and later extend that each time the window shows the request and while the user connects a provider from it, so pass a `signal` to give up sooner.

**Tokens.** A remembered token goes into the client's `TokenStore`, and `connect()` uses it next time. A token Agneta no longer accepts (the user removed your app, or it's another program) is cleared, and `accessRemoved` is emitted. An Allow Once token lives only as long as the connection.

| Store | Where |
| --- | --- |
| `memoryTokenStore()` | Memory only (the default) |
| `fileTokenStore(path)` | A file only the user can read (`@agneta-ai/client/node`) |
| `safeStorageTokenStore(safeStorage, path)` | A file encrypted with Electron's `safeStorage`, whose key is in the login Keychain (`@agneta-ai/client/node`) |
| Your own | Any `{ load, save, clear }`, sync or async: the Keychain through a native module, say |

Keep one store per Agneta build (release, Dev, an isolated instance): each has its own grants. `client.forgetToken()` clears it.

## Access

What the user allows your app: providers (accounts) and engines. Each task runs on one provider and one of its engines, which your app picks.

```js
const access = client.access;        // the same object initialize, pairing and agneta/access return
access.providers;                    // [{ id, label, kind, paused, needsSignIn, engines, defaultEngine, uncontained, sandboxLevels }]
access.engines;                      // [{ id, name, state: 'ready' | 'downloading' | 'downloadable' | 'failed' | 'unavailable', … }]
access.allowedEngines;               // 'all' or engine ids
access.scope;                        // { tools, folders, sandbox }: the grant's mode is the ceiling
access.workspace;                    // your app's own folder

client.on('accessChanged', (access) => updatePickers(access));
await client.refreshAccess();        // agneta/access

// More than the app was given: Agneta asks the user, and the grant changes in place (agneta/requestAccess).
const { changed, unmet } = await client.requestAccess({ folders: ['/Users/me/Music/Projects'], sandbox: 'developer' });

import { chooseProvider, providerEngines } from '@agneta-ai/client';
const choice = chooseProvider(access, { kind: 'claude', sandbox: 'contained' });  // { account, provider, engine } | null
const engines = providerEngines(access, access.providers[0]);  // each with name, state, sandboxLevels, uncontained, isDefault
```

An engine listed in a provider's `uncontained` provides developer access only: Agneta's policy can't confine its own tools there. Offer it as a choice, and say so where your users pick an engine.

## Sessions

```js
const session = await client.newSession({
  account: choice.account,           // default: the first provider
  engine: 'claude-code',             // default: the provider's default (one that can provide the sandbox asked for)
  cwd: client.workspace,             // the default
  mcpServers: [httpMcpServer({ name: 'app', url: `http://127.0.0.1:${port}/mcp`, token })],
  policy: {
    tools: 'workspace', sandbox: 'contained', network: 'none', approval: 'ask-app',
    readable: [], writable: [], readOnly: [], denied: [],
    toolEnvironment: { CARGO_HOME: '/…' }, toolPorts: [port], toolSockets: [],
    limits: { maxTurns: 100, maxSeconds: 900, maxCostUSD: 2 },
    builtins: ['read', 'edit', 'execute']  // only these of the engine's own tools: no web, subagents or skills
  },
  task: { title: 'Tidying the project notes', stopWarning: 'Example App keeps the work so far' },
  instructions: 'You are Example App\'s assistant.',
  appTools: 'always',                // your MCP tools in the model's context from the start, on every engine
  trace: true,                       // live trace records; or { live: true, include: ['acp'] }
  permissions: (request) => 'allow'  // this session's permission requests
});
session.id;              // Agneta's id
session.engine;          // 'claude-code'
session.sandbox;         // what the task really got
session.appTools;        // { load: 'always', upfront: true }: whether your tools are in the model's first request
session.builtins;        // ['read', 'edit', 'execute']: the groups of the engine's own tools it has
session.capabilities;    // { engine, steer, fork, instructionsBetweenTurns, reportsCost }: check before offering them
session.configOptions;   // the engine's own settings
```

- **Every option is optional.** With none, the session runs in your app's workspace with `workspace` tools (no more than granted), the grant's sandbox and `ask-app` approval. Anything Agneta can't enforce is refused with `UnenforceableError`, naming the `fields` and the `reason`.
- **Your tools** are MCP servers your app runs on loopback (Streamable HTTP), each with a fresh bearer per session. `httpMcpServer({ name, url, token })` builds the registration.
- **Your tools up front:** Claude Code and Codex defer MCP tools behind their tool search by default, so the model sees only their names until it loads them (so does Goose on a Claude plan, whose model is Claude Code). When your tools are central to the task and their descriptions are its instructions, pass `appTools: 'always'` (`_meta["agneta/appTools"]`): every engine then has them, descriptions and schemas, from the first request (OpenCode and Goose on an API key always do). `session.appTools` says what the session got; `loadSession` and `fork` keep the original's unless given ([the protocol](https://github.com/olofd/agneta/blob/main/docs/APP_PROTOCOL.md#agnetaapptools)).
- **Only some of the engine's own tools:** under developer access an engine brings its whole set (Claude Code's web fetch and search, subagents, skills, plan mode). `policy.builtins` keeps only the groups you name (`read`, `edit`, `execute`, `web`, `subagents`, `skills`, `planning`), on every engine and in both modes, never more than `tools` and `sandbox` give. An engine that can't honour it is refused with `UnenforceableError` and why (Goose always offers its skills; Codex always offers `apply_patch`; both read files only through their shell, so `read` needs `execute`); name an engine that can. `session.builtins` says what the session has; `loadSession` and `fork` keep it with the policy ([the protocol](https://github.com/olofd/agneta/blob/main/docs/APP_PROTOCOL.md#narrowing-the-built-in-tools)).
- **An engine still downloading** (`-32015`) is waited out: the client tries again every 2 s for up to 10 minutes, calling `onDownloadProgress({ engine, received, total })` and emitting `engineDownloading`. `waitForDownload: false` fails at once with `EngineDownloadingError`; a number sets the wait in ms.
- **More `_meta` or params:** `meta` merges keys into `_meta`, and `params` adds top-level params, for anything this API doesn't name; the params the client sets (`cwd`, `mcpServers`, `sessionId`, `_meta`) are its own, whatever `params` holds.
- Opening a session times out after 180 s per attempt (`timeouts.session`).

**Resuming and forking.**

```js
const again = await client.loadSession(id, { mcpServers: [server] });   // session/load: pass the servers again
again.history;      // the conversation, replayed as session/update before the result
again.resumed;      // true

const review = await session.fork({ mcpServers: [] });   // agneta/fork: a copy, read-only unless a policy says otherwise
review.forkOf;      // the source's id
```

A task resumes only on the engine that saved it: if your app may no longer use it, `EngineRefusedError` (with the current `access`); if the engine stores sessions differently now, `StateChangedError`. Instructions appended with `setInstructions` aren't restored.

**Ending.** `await session.close()` ends it (`session/close`) once Agneta confirms; a close that fails or times out leaves the session open, so it can be closed again, and a later `loadSession` of it ends the earlier handle and takes over. An ended session refuses `prompt`, `steer`, `setMode`, config and instructions (`InvalidParamsError`, "This session handle has ended"; after a disconnect, the connection's error), and a finished turn's `steer` rejects with `NoTurnRunningError`. A session also ends when the user presses Stop in Agneta, when its engine exits, when Agneta enforced a limit, when a contained session's socket or port is no longer served by your app (`reach`; all `agneta/sessionStopped`), or when the connection closes: `session.ended` and the `ended` event say which (`{ reason: 'closed' | 'stopped' | 'disconnected', stoppedBy?, detail?, limit? }`, `detail` naming the socket or port for `reach`, `limit` the user-set limit that stopped it). Show a user's Stop as stopped, not as an error; after an engine stop, load the session again.

## Turns

```js
const turn = session.prompt('Sort these notes by topic.');   // or a content block, or blocks (text, images)

for await (const event of turn) {
  switch (event.type) {
    case 'update':                      // ACP's session/update, discriminated by sessionUpdate
      if (event.update.sessionUpdate === 'agent_message_chunk') render(event.update.content);
      if (event.update.sessionUpdate === 'tool_call') showTool(event.update);
      break;
    case 'queued': showQueued(event.position); break;      // agneta/queued: waiting for room
    case 'rateLimited': showLimit(event.details); break;   // agneta/rateLimited
    case 'stopped': showStopped(event.stoppedBy); break;   // agneta/sessionStopped
  }
}
const result = await turn;
```

A turn is a promise of its result and an async iterable of its events. Events are buffered from the start, so iterating late, or twice, misses nothing; a failed turn's iterator throws its error after its events. `turn.textStream()` yields the reply's text pieces, `turn.updates()` the updates only, and `turn.text`, `turn.thought`, `turn.toolCalls` (each call with its updates merged) and `turn.events` are there at any time.

`result` is `{ stopReason, text, thought, usage, engineUsage, limit, cancelled, stoppedBy, toolCalls, resultCalls, structured, media, artwork, raw }`:

- `usage` is Agneta's `agneta/usage`, from the engine's own records: `modelCalls`, `models`, `inputTokens`, `outputTokens`, cache tokens, `cost`, `costKind` (`estimated` for keys, `plan-equivalent` for plans), `taskCost`, `billing`, `ms`, `msToFirstToken`, `basis`. Unknown values are `null`. `engineUsage` is the engine's own figure.
- `limit` is `{ limit: 'maxTurns' | 'maxSeconds' | 'maxCostUSD' | 'maxOutputTokens' | 'appSpend', value, setBy, sessionEnded? }` when a limit stopped the turn: the policy's (`setBy: 'app'`), or the spending limit the user set for the app in Agneta (`appSpend`, `setBy: 'user'`, with `period` and `resetsAt`). With `sessionEnded`, Agneta ended the session too: load it again to go on.
- `cancelled` is true after `session/cancel`, the user's Stop, or a time or cost limit.
- `toolCalls` are the model's own; `resultCalls` and `structured` are for [structured results](#structured-results).

| To | Call |
| --- | --- |
| Stop the turn | `turn.cancel()` or `session.cancel()` (`session/cancel`); or pass `signal` to `prompt` |
| Stop after the tool call in progress | `await turn.stop({ after: 'tool' })` (`agneta/stop`): `{ stopping: 'afterTool', toolCalls }` while a call runs (the turn then ends as `cancelled`), `{ stopping: 'now' }` when none did; `turn.cancel()` meanwhile stops at once |
| Add input while it runs | `await turn.steer('Also…', { messageId })` (`agneta/steer`): `{ delivery: 'accepted', runId, messageId }`; the same `messageId` again in the session is `{ delivery: 'duplicate' }`, never delivered twice; `NoTurnRunningError` when no turn took it (its data says `no-turn` or `turn-ended`): send it as the next prompt |
| Wait for room | nothing: a queued turn just returns later (`queued` events say its place) |

Updates beyond ACP v1's core come typed only to an app that says it shows them: `new AgnetaClient({ …, shows: ['compaction', 'notices'] })` gets `compaction_update` (with `compaction_summary_chunk`) when the engine condenses the conversation, and `notice` for a warning or a note. Without `shows`, a compaction is a "Compact conversation" tool call and a notice a line of the reply. `usage_update` (`used` of `size` tokens) comes to every app.

One turn at a time: `prompt()` while one runs throws `TurnBusyError`. A prompt has no timeout by default (`timeouts.prompt`); a policy's `maxSeconds` limits it. A provider's limit fails the turn with `RateLimitedError` (`resetsAt`, `account`, `providerMessage`); a paused account with `PausedError`; an account that must sign in again with `NeedsSignInError`.

## Media and artwork

Use `session.capabilities.media` and `session.supports('agneta/media')` to decide which attachments to offer. Send ordinary images with `image(bytes)` or `readImageFile(path)` from `@agneta-ai/client/node`. The latter is for an app-controlled or user-selected file, never a path from the engine. It refuses final symlinks. Both helpers detect PNG, JPEG, GIF and WebP by signature.

```ts
import { image, transcript, videoFrame } from '@agneta-ai/client';

// The app supplies Uint8Arrays and the text it wants the agent to read.
const media = session.capabilities.media;
if (!media?.image || !media.videoFrame || !media.transcript) throw new Error('Choose a session with media support.');
const turn = session.prompt([
  { type: 'text', text: 'Compare the cover with the scene and narration.' },
  image(coverBytes),
  videoFrame(jpegBytes, 1250),
  transcript(captionText, 'video')
]);
const result = await turn;
for (const art of result.artwork) {
  const img = document.createElement('img');
  img.alt = art.source === 'tool' ? 'Tool artwork' : 'Agent artwork';
  img.src = art.dataURL;
  gallery.append(img);
}
```

`transcript(text)` defaults to audio. Use a transcript approved by the user and actual sample times in milliseconds. Prepare frames with a local decoder and get speech text from captions or an app-selected transcriber. The agent sees labelled text and stills. Music, tone and events between samples are lost. Raw audio and video are refused. There is no implicit transcription or external upload by the SDK.

The budget is 8 images and 8 MiB total, counting decoded pictures and UTF-8 transcript bytes. Keep the whole JSON request within 16 MiB. Check `result.media` for the blocks forwarded and `error.media` for the rejected block's zero-based index and reason. Typed `ask` accepts the same block arrays. The [protocol](../../docs/APP_PROTOCOL.md#media-and-artwork) lists all reasons and receipt fields.

`turn.artwork` accumulates inline images. For a live or replayed update use `artworkFrom(update)`. For a picture already on disk, `imageDataURL(await readImageFile(chosenPath))` gives you the same display format. Render only as an image. The helpers ignore assistant-supplied paths, URLs, user input and thoughts when collecting artwork. [Project Chat](../../examples/project-chat/README.md) demonstrates an image picker and a local drawing tool.

## Structured results

A turn can return a value that matches a JSON Schema: an invoice from a PDF, a form filled in from a conversation, a typed answer. The model returns it by calling a tool Agneta serves; **Agneta validates every call**, tells the model what's wrong so it can correct itself within the turn, and the reply says what came of it ([the protocol](https://github.com/olofd/agneta/blob/main/docs/APP_PROTOCOL.md#structured-results)). Agneta's check is the same on every engine; OpenCode also checks calls itself first (see Engines differ, below).

**One-shot.** `client.ask` opens a session that declares the schema, asks, and closes it (also when it fails):

```js
const contactSchema = {
  type: 'object',
  properties: { name: { type: 'string' }, email: { type: ['string', 'null'] } },
  required: ['name'], additionalProperties: false
};
const contact = await client.ask(`Find the sender in this email:\n${email}`, { schema: contactSchema });
contact.name;    // string (typed from the schema)
```

It takes the session's options too (`engine`, `account`, `policy`, `instructions`, `task`, …; without a `policy`: app-only tools and `never-ask`), `attempts`, `timeout` (the prompt's), `signal`, and `onTurn(turn)` to stream or cancel the turn. `await answer.details` gives `{ value, name, mechanism, attempts, turnResult }`, `turnResult` with the usage and text. [`examples/extract.mjs`](examples/extract.mjs) is a complete one: a contact and action items from a text file.

**In a session.** Agneta takes schemas when a session opens (engines take their tools only then), so declare the ones its prompts may ask for, then ask for one per turn:

```js
const session = await client.newSession({
  results: { schemas: { invoice: invoiceSchema, contact: contactSchema }, every: 'invoice' }   // every: asked on each prompt
});
session.results;   // { declared: ['contact', 'invoice'], every: 'invoice', mechanism: 'tool', schemas: { … } }

const ask = session.ask('Now fill in the contact from what we discussed.', { schema: contactSchema });
for await (const text of ask.turn.textStream()) render(text);   // the turn, to stream or cancel
const filled = await ask;                                         // the value, typed
const { attempts, turnResult } = await ask.details;
```

- **Which schema:** the one passed is matched to a declared one (the same object, or an equal JSON Schema); or pass `name`, or nothing for the session's `every`. One the session didn't declare is a `TypeError` before anything is sent: declare it in `newSession`, `loadSession` or `fork` (`results`), or use `client.ask`. So is one the session declared under two names: say which with `name`.
- **`{ schema }`** is the shorthand for one schema named `result`, asked for on every prompt.
- **`attempts`** (1 to 10, Agneta's default 3): the calls of the result tools the model gets this turn. Every call counts.
- **`loadSession` and `fork`** keep the original's declaration unless given `results`. A handle opened without `results` (a task resumed in another process, say) gets the schemas from Agneta's reply (`session.results.schemas`, as they were sent), so asking by `name` or by schema works as in the session that declared them. An Agneta older than that says only the names: then pass `name` and `schema` (a `TypeError` says so).
- **A root that isn't an object** (`{ type: 'array', … }`, a string, a union; `"type": "object"` and `["object"]` are objects) is sent as `{ value: … }`, as Agneta needs an object, and unwrapped when read: values and issues read as if it hadn't been. The wrapper is marked `"$comment": "@agneta-ai/client: wraps a non-object root as { value }"` (`wrapperComment`), which is how a reply's recorded schema is recognized; it moves `$defs`, `definitions`, `$schema` and `$id` to its own root and points the schema's other local references (`#`, `#/items`, …) into `value`. It costs one level of nesting (a value may nest 63 levels, of Agneta's 64) and about 160 bytes of the schema's 16 KB. An issue with the wrapper itself (the model submitted something other than `{ "value": … }`) has an empty `path` and says so; the error's `submitted` is what the model sent, and `value` is undefined when there was no `value` in it.

**Three ways to give a schema**, with no dependency:

```ts
// 1. Plain JSON Schema: typed by the built-in FromSchema (objects, required, arrays, enum, const, primitives,
//    type lists with null; anything else unknown). Passed inline or `as const`.
const invoice = await session.ask(text, { schema: { type: 'object', properties: { total: { type: 'number' } }, required: ['total'] } });

// 2. A Standard Schema that can say its JSON Schema (Zod 4.2+, ArkType 2.1.28+, Valibot with toStandardJsonSchema):
//    converted for Agneta (draft 2020-12), Agneta's value checked again with it, and typed as its output (one that
//    can't validate, only say its JSON Schema, is typed as its input: the value comes back as the model gave it).
const Invoice = z.object({ number: z.string(), total: z.number() });
const typed = await session.ask(text, { schema: Invoice });
const cents = await session.ask(text, { schema: Invoice, parse: (invoice) => Math.round(invoice.total * 100) });

// 3. Plain JSON Schema with your own type, and optionally parse.
const due = await session.ask<Date>(text, { schema: { type: 'string' }, parse: (value) => new Date(String(value)) });
```

Agneta's verdict stands: your schema (or `parse`) may only reject further, never accept what Agneta refused. Agneta takes a subset of JSON Schema 2020-12 and refuses anything outside it, naming the keyword (`UnenforceableError`, `fields: ['agneta/result']`); declare the checks you need there, so the model is told while it can still correct the value.

**Errors.**

| `kind` | When | Data |
| --- | --- | --- |
| `resultMissing` | No value: `stopped` (cancelled, Stop, a limit, cancelled while queued), `refused`, `truncated` (out of output tokens), `not-submitted` | `reason`, `resultName`, the last refused `value`, `submitted` and `issues` if any, `valueOmitted`, `structured`, `turnResult` |
| `resultInvalid` | Only values that didn't match (`source: 'agneta'`), or Agneta accepted one and your schema or `parse` rejected it (`source: 'client'`) | `source`, `issues` (`{ path, keyword, message, schemaPath }`), `value`, `submitted`, `valueOmitted`, `resultName`, `structured`, `turnResult` |
| `unsupportedByAgneta` | This Agneta doesn't offer structured results (not in `initialize`'s extensions): nothing was sent, never a silent fallback | `extension` |
| `unenforceable` | A declaration or ask Agneta refuses | `fields: ['agneta/result']`, `reason` |

A missing or invalid result is a successful turn: it ran and has usage (`error.turnResult.usage`).

**A turn that fails** once it has started (the engine's own error, or `InternalError` "The engine stopped") fails `ask` with that error, not a result error. Agneta puts the turn's result in the error's `data.agneta.result`, by the reply's rules: `valid` with the value when one was accepted before the failure, `invalid` when the attempts had run out, else `missing` with `stopped`; a prompt refused before its turn starts (a paused account, a limit the user set, a full queue) has none. `error.structured` is that report as Agneta sent it: its `value` is the wire's (still `{ value: … }` for a wrapped root) and your schema never saw it. When it's `valid`, `ask` also sets `error.accepted`: `{ value, issues }`, the value as `ask` would have resolved with it (unwrapped, then through your Standard Schema and `parse`), with `issues: null`, or with what your schema or `parse` said against it (`value` then as Agneta accepted it, unwrapped). It's null otherwise, and `prompt` never sets it.

**Opening and giving up.** A `newSession`, `loadSession` or `fork` (and so `client.ask`) whose signal aborts or that times out while Agneta is still opening the session closes it when the reply comes: nothing is left running in Agneta.

**The low level.** `newSession({ results })` sends `_meta["agneta/result"]`; `session.prompt(text, { result: { name, attempts } })` asks (without `name`, the session's `every`; `result: false` opts out of it); the turn's result has `structured`, the report as Agneta sent it, discriminated by `status` (`valid` with `value`; `invalid` with `issues`; `missing` with `reason`). While the turn runs, the result tool's calls arrive as ordinary `tool_call` updates tagged `_meta.agneta.result`: `resultCallOf(update)` says which (`{ name }`, or null for the model's own calls), and `turn.toolCalls` leaves them out, `turn.resultCalls` has them.

**Engines differ.** OpenCode checks a tool's arguments against its schema itself, so a value that doesn't match may never reach Agneta: the model reads OpenCode's message, and the turn ends `missing` with `not-submitted` where Goose's would be `invalid`.

The value is model output: a document in the prompt can steer it. Check what matters before acting on it, and keep user data out of schemas (providers may cache tool definitions).

## Model, effort, mode and instructions

```js
session.model;     // { id, name, current, choices: [{ value, name, group? }] }, found by ACP category 'model'
session.effort;    // the same for 'thought_level', where the engine has one
await session.setModel('opus');                 // session/set_config_option; the reply is the options as they are now
await session.setEffort('high');
await session.setConfigOption('some-id', value);
await session.setMode('plan');                  // session/set_mode; Agneta refuses modes that would leave what it set up
await session.setInstructions('Be brief.', { mode: 'append', key: 'tone' });   // agneta/instructions/set
session.on('configOptions', (options) => …);    // after a set, or the engine's config_option_update
```

Open the session before the user types to show these: it starts the engine but calls no model. The user's own defaults in Agneta come first. `findConfigOption(options, category)` and `configSetting(option)` read `configOptions` the same way, for raw results. A call the engine can't serve fails with `UnsupportedByEngineError`: check `capabilities` first.

## Permissions

With `approval: 'ask-app'`, the engine's permission requests reach your app. Answer them per session (`session.onPermission(handler)` or the `permissions` option of `newSession`), or for all sessions (the client's `permissions`). Without a handler they're declined.

```js
const client = new AgnetaClient({
  name: 'Example App',
  permissions: async ({ session, toolCall, options }) => {
    const ok = await askUser(`${toolCall.title}?`);
    return ok ? 'allow' : 'reject';      // or 'cancel', or { optionId }, or an ACP response
  }
});
```

`'allow'` picks the allow-once option (Agneta turns "always" into "once" anyway), `'reject'` the reject one. A handler that throws declines, and the client emits `error`. Every decision is in the task's trace.

## Traces

```js
const session = await client.newSession({ trace: true });
session.on('trace', (records) => …);            // agneta/trace, batched every 100 ms
session.on('traceOverflow', (after) => …);      // you read too slowly: read on from `after`

for await (const record of session.traceRecords({ after: 0, types: ['event', 'permission'] })) …   // pages of agneta/trace/read
const page = await client.readTrace(id, { after: 120, limit: 500 });   // { records, next, complete }, any of your tasks
```

Records are typed by `type` (`meta`, `config`, `acp`, `event` with its `kind`, `engine.message`, `engine.usage`, `permission`, `shell`, `stderr`, `lifecycle`, `result`, `end`); every one has `v`, `seq`, `t`, `mono`, `task` and `turn`. See [DIAGNOSTICS.md](https://github.com/olofd/agneta/blob/main/docs/DIAGNOSTICS.md#record-types).

## Errors

Everything the client throws is an `AgnetaError`, with Agneta's own `message`, an `advice` (what to tell the user, or do) and a literal `kind`, so a `switch` narrows to the class and its typed fields. Errors Agneta sent also have `code`, `data`, `details` (`data.agneta`), `method` and `structured` (a failed turn's structured result).

```js
import { isAgnetaError } from '@agneta-ai/client';

try { await session.prompt(text); } catch (error) {
  if (!isAgnetaError(error)) throw error;
  switch (error.kind) {
    case 'needsSignIn': return show(`Sign in to your account in Agneta.`);
    case 'rateLimited': return show(`Try again after ${error.resetsAt?.toLocaleTimeString() ?? 'a while'}.`);
    case 'unenforceable': return show(`Agneta refused ${error.fields.join(', ')}: ${error.reason}`);
    default: return show(error.message);
  }
}
```

| `kind` | Class | When | Data |
| --- | --- | --- | --- |
| `notRunning` | `NotRunningError` | Nothing listens on Agneta's port | `url`, `openURL` |
| `notInstalled` | `NotInstalledError` | Not installed, or only on its disk image (with an `environment`, without a `guide`) | `installURL`, `homebrew`, `onDiskImage` |
| `outdated` | `OutdatedError` | Older than `minimumVersion` | `version`, `needed` |
| `blocked` | `NetworkBlockedError` | This app may not connect to loopback (`EPERM`): a sandbox without `network.client` | `url` |
| `declined` | `DeclinedError` | The user said no to a `guide` question | `question` |
| `refused` | `ConnectionRefusedError` | Something answered but wouldn't upgrade (a browser, a renderer, not Agneta) | `url` |
| `connectionClosed` | `ConnectionClosedError` | The connection was open and closed | `closeCode`, `closeReason` |
| `timeout` | `TimeoutError` | No answer in time; the connection stays open | `method`, `ms` |
| `aborted` | `AbortedError` | Your `AbortSignal` | `method` |
| `unsupportedEnvironment` | `UnsupportedEnvironmentError` | Running in a web page | |
| `protocol` | `ProtocolError` | Agneta's answer wasn't what this client knows (an old Agneta) | `detail` |
| `needsSignIn` | `NeedsSignInError` | Any error with `data.agneta.needsSignIn`: open Agneta to renew the plan login or replace the key | `account` |
| `rateLimited` | `RateLimitedError` | Any error with `data.agneta.rateLimited` | `account`, `providerMessage`, `resetsAt` |
| `needsPairing` | `NeedsPairingError` | `-32001`: unknown token, access removed, Allow Once ended; or `pair: 'never'` with no token | |
| `notAllowed` | `NotAllowedError` | `-32002`: the user didn't allow the app | |
| `noTurnRunning` | `NoTurnRunningError` | `-32010`: steering with no turn running | |
| `turnBusy` | `TurnBusyError` | `-32011`: a turn is already running | |
| `queueFull` | `QueueFullError` | `-32012`: too many turns waiting; try again shortly | |
| `paused` | `PausedError` | `-32013`: the account is paused in Agneta | `account` |
| `unsupportedByEngine` | `UnsupportedByEngineError` | `-32014`: this engine can't do that | `engine` |
| `engineDownloading` | `EngineDownloadingError` | `-32015`: still downloading (sessions wait it out by default) | `progress` |
| `appLimit` | `AppLimitError` | `-32016`: the limit the user set for the app in Agneta is reached; show it as their choice, with when it resets | `limit` (`limit`, `max`, `used`, `period`, `resetsAt`, `whenReached`) |
| `methodNotFound` | `MethodNotFoundError` | `-32601`: not a method Agneta offers | |
| `unenforceable` | `UnenforceableError` | `-32602` with `unenforceable`: a policy, scope, server list or mode Agneta can't enforce | `fields`, `reason` |
| `engineRefused` | `EngineRefusedError` | `-32602` with `access`: an engine the app may not use there, or not on this Mac | `access` |
| `accessChanged` | `AccessChangedError` | `-32602` with `accessChanged`: access changed while the session opened | |
| `stateChanged` | `StateChangedError` | `-32602` with `stateChanged`: the saved task's engine stores sessions differently now | `engine`, `saved`, `current` |
| `invalidParams` | `InvalidParamsError` | `-32602` otherwise, such as "Unknown session" | |
| `internal` | `InternalError` | `-32603`: the engine didn't start or stopped, or the app disconnected | |
| `rpc` | `UnknownRpcError` | Any other code, such as an engine's own (`-32000`) | |
| `unsupportedByAgneta` | `UnsupportedByAgnetaError` | This Agneta doesn't offer an extension the call needs (checked before sending) | `extension` |
| `resultMissing` | `ResultMissingError` | A turn that asked for a [structured result](#structured-results) ended without one | `reason`, `turnResult`, … |
| `resultInvalid` | `ResultInvalidError` | Its values didn't match the schema (Agneta's, or your own schema's after Agneta accepted one) | `source`, `issues`, `value`, `turnResult`, … |

`fromRpcError({ code, message, data })` makes the typed error from a raw one, and `ErrorCodes` names the codes.

## Events

`on(name, listener)` returns a function that removes the listener; `once` and `next(name, { filter, signal })` (a promise of the next one) work too.

| Client event | Arguments |
| --- | --- |
| `state` | the new `ClientState` |
| `progress` | each step of a connect: `{ step, title, detail, … }` ([Getting Agneta](#getting-agneta)) |
| `pairingCode` | `code`, `{ code, name }` |
| `setup` | the kind, while Agneta's add-provider window waits |
| `catalogChanged` | the catalog |
| `accessChanged` | the access report (`client.access` is already it) |
| `paired` | the pairing result |
| `accessRemoved` | the `NeedsPairingError`; the token has been cleared |
| `disconnected` | the `ConnectionClosedError` |
| `reconnecting`, `reconnected` | attempt and delay; the access report |
| `engineDownloading` | `{ engine, received, total }` |
| `queued`, `rateLimited`, `sessionStopped` | the notification's params, for every session |
| `notification` | `method`, `params`: every notification |
| `error` | a permission handler's error |

| Session event | Arguments |
| --- | --- |
| `update` | every `session/update`, in a turn or not |
| `queued`, `rateLimited` | position; `{ account, message, resetsAt }` |
| `trace`, `traceOverflow` | records; `after` |
| `configOptions`, `mode` | the options; the mode id |
| `ended` | `{ reason, stoppedBy?, detail?, limit?, error? }` |

## The raw layer

`client.connection` is the connection itself: JSON-RPC 2.0 over the WebSocket, typed for every Agneta method and open to any other.

```js
const access = await client.request('agneta/access', {});                 // typed params and result
const other = await client.request('agneta/somethingNew', { … });         // any method
client.notify('session/cancel', { sessionId });                           // any notification
client.onNotification('agneta/queued', ({ sessionId, position }) => …);   // one method, typed
client.connection.on('message', (message, direction) => log(direction, message));   // every frame, both ways
client.connection.handle('session/request_permission', (params) => …);    // answer Agneta's requests yourself
```

`Connection.open({ url })` gives a connection without the client, for a client of your own. Requests take `{ timeout, signal }`; a timeout rejects that call only.

## Electron

Run the client in the main process (the renderer sends an `Origin` header, which Agneta refuses), and keep the token in the Keychain with `safeStorage`:

```js
import { app, dialog, safeStorage, shell } from 'electron';
import { join } from 'node:path';
import { AgnetaClient } from '@agneta-ai/client';
import { electronEnvironment, safeStorageTokenStore } from '@agneta-ai/client/node';

const client = new AgnetaClient({
  name: 'Example App',
  tokens: safeStorageTokenStore(safeStorage, join(app.getPath('userData'), 'agneta-token-47321')),
  environment: electronEnvironment({ app, shell })
});
// Each question as a dialog here; a real app shows them in its own window (Project Chat does), with the progress.
const guide = async (question) => (await dialog.showMessageBox({
  message: question.title, detail: question.detail, buttons: [question.confirm, question.cancel], cancelId: 1
})).response === 0;
await client.connect({ pair: 'never', guide }).catch(() => {});   // at launch: quietly, offering only to open Agneta to someone with a kept token
// … and when the user chooses Connect:
await client.connect({ setup: true, guide, onProgress: (progress) => showStatus(progress.title) });
```

Give the renderer fixed actions through a preload bridge, never the token. [Project Chat](https://github.com/olofd/agneta/tree/main/examples/project-chat) and [Replica Bench](https://github.com/olofd/agneta/tree/main/examples/replica-bench) are complete Electron apps on this library.

## Reference

The package exports:

- **Client:** `AgnetaClient`, `connect(options)` (a client, connected), with `AgnetaClientOptions`, `ConnectOptions`, `ClientEvents`, `ClientState`, `Timeouts`, `ReconnectOptions`.
- **Sessions and turns:** `Session`, `Turn`, `TurnEvent`, `TurnResult`, `SessionEnd`, `NewSessionOptions`, `LoadSessionOptions`, `ForkOptions`, `ToolCallState`, `PromptInput`, `promptBlocks`, `httpMcpServer`.
- **Structured results:** `Ask`, `Answer`, `AskOptions`, `AskDetails`, `OneShotOptions`, `PromptOptions`, `ResultSchemas`, `SchemaInput`, `FromSchema`, `FromStandardSchema`, `resultCallOf`, `resultExtension`; the Standard Schema interfaces (`StandardSchemaV1`, `StandardJSONSchemaV1`, `StandardTypedV1`, types only); the wire's `ResultDeclaration`, `ResultAsk`, `SessionResults`, `StructuredResult`, `ResultIssue`, `ResultMissingReason`, `JsonSchema`, `structuredResult`.
- **Permissions:** `PermissionHandler`, `PermissionRequest`, `PermissionAnswer`, `permissionResponse`.
- **Access and settings:** `chooseProvider`, `providerEngines`, `engineInfo`, `findConfigOption`, `configSetting`.
- **Getting Agneta:** `AgnetaEnvironment`, `AgnetaHandler`, `AgnetaPresence`, `Guide`, `GuideQuestion`, `ConnectProgress`, `ConnectStep`, `WaitForAgnetaOptions`, `installPage`, `installPageURL`, `lookUpAgneta`, `placement`, `compareVersions`; from `@agneta-ai/client/node`: `nodeEnvironment`, `electronEnvironment`, `isAgnetaInstalled`, `readBundle`, `macArchitecture`, `findInFolders`, `isReadOnly`, `openAgneta`.
- **Tokens:** `TokenStore`, `memoryTokenStore`; from `@agneta-ai/client/node`: `fileTokenStore`, `safeStorageTokenStore`, `isListening`, `waitForPort`, `runningBuilds`.
- **The raw layer:** `Connection`, `probeAgneta`, `PortProbe`, `JsonRpcMessage` and its parts, `RequestOptions`, `WebSocketLike`.
- **The protocol's types:** every method's params and result (`AgnetaRequests`, `AgnetaNotifications`, `AgnetaClientRequests`), `Access`, `Catalog`, `PairingScope`, `PairResult`, `Policy`, `SessionResult`, `PromptResult`, `AgnetaUsage`, `TraceRecord` and the rest; ACP's (`SessionUpdate`, `ContentBlock`, `ToolCall`, `SessionConfigOption`, …); `builds` (ports, open URLs, bundle identifiers, install pages) and `protocolVersion`.
- **Errors:** every class above, `AnyAgnetaError`, `isAgnetaError`, `fromRpcError`, `ErrorCodes`.

Every declaration has its documentation in the types, so an editor shows it.

## Development

```sh
npm ci
npm run build          # dist/
npm run typecheck      # the sources and test/types.test.ts
npm test               # unit tests against a stand-in Agneta
npm run test:integration   # against the real headless host (below)
```

The integration test needs, from the repository root, `scripts/fetch-engines` and `swift build --product agnetad` and `swift build --product agneta-fakes`. It runs its own `agnetad` with Goose and a fake model in a temporary folder, on ports 47800–47899, and leaves your Agneta alone. How it's built is in [DESIGN.md](DESIGN.md).

The TypeScript and Swift suites share the structured-result conformance cases in
[`clients/swift/Tests/AgnetaClientTests/Fixtures/structured-results.json`](../swift/Tests/AgnetaClientTests/Fixtures/structured-results.json).
They check matching wire schemas, wrapped values and issue paths, malformed reports, and accepted values retained on engine failures.
A one-shot `client.ask` disconnects if its session's close cannot be acknowledged, ending that connection's sessions while preserving the answer or original error.

## Releasing

Maintainers publish from GitHub Actions only (`.github/workflows/client-typescript-release.yml`), with npm's trusted publishing and provenance:

1. Bump `version` in `package.json` and add its notes to [CHANGELOG.md](CHANGELOG.md), on `main`.
2. Push a tag `client-typescript-v<version>` (for example `client-typescript-v0.1.0`).
3. The workflow checks that the tag matches `package.json`, builds, type-checks and tests, then publishes from the `npm` environment, which only `client-typescript-v*` tags (the maintainer's alone) can use, with `npm publish --provenance`.
