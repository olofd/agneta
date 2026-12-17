# Changelog

Notable changes to `@agneta-ai/client`, newest first. Versions follow [semantic versioning](https://semver.org); until 1.0, a minor version may change the API, and each change says how. Agneta's own changes are in [its changelog](https://github.com/olofd/agneta/blob/main/CHANGELOG.md).

## 0.7.0 (2026-12-17)

- `shows: ['compaction', 'notices']` in the client's options declares the updates beyond ACP v1's core the app shows; it then gets `compaction_update`, `compaction_summary_chunk` and `notice`, typed. Without it, the engine's fallback: a compaction as a tool call, a notice as a line of the reply.
- `MediaCapabilities.steering`: whether `agneta/steer` takes the same media as a prompt on this session.
- `client.onNotification('agneta/steerRead', …)`: a named steering message the engine took in (`steer.read`).
- `MediaDelivery` includes a file link (`{ source: 'file', representation: 'link' }`).
- `turn.stop({ after: 'tool', withinMs? })` and `session.stop()` (`agneta/stop`): end a turn once the tool calls in progress have ended (at most `withinMs`); the answer says whether it waits (`stopping: 'afterTool'`) or stopped now.
- `SteerResult.receipt`: `true` when `agneta/steerRead` will come for this named message.

## 0.6.0 (2026-12-14)

- Choose `launch: 'background'` in `connect` or `client.openAgneta` to start Agneta without showing its panel. A guided connection still needs permission to open Agneta. The Node and Electron environments verify the release signature before background launch.
- Call `await client.leave({ ifIdle: 'quit' })` on shutdown to let Agneta 0.13.0 or later quit if idle. Older versions disconnect normally. See [background launch and departure](https://github.com/olofd/agneta/blob/v0.13.0/docs/APP_PROTOCOL.md#background-launch-and-departure).

## 0.5.0 (2026-12-14)

- Added `image`, `transcript`, `videoFrame`, `artworkFrom`, `imageDataURL` and the Node helper `readImageFile`. Sessions expose media capabilities, turns collect artwork, and prompt replies report media delivery. Oversized requests fail locally.

- `Policy.deniedPatterns` passes path patterns to the macOS sandbox. Requires Agneta 0.11.0 or a build that advertises `policy.deniedPatterns` in `initialize`.

## 0.3.0 (2026-12-08)

The steering id and the output cap need Agneta 0.10.0.

- `steer(input, { messageId })`: the app's id for a steering message; the same id again in the session answers `{ delivery: 'duplicate' }` and isn't delivered twice. `SteerResult` gains `messageId` and the `duplicate` delivery. Needs Agneta 0.10.0 (an older one ignores the id, so a retry is delivered twice).
- `PolicyLimits.maxOutputTokens`: the model's output within one prompt, over all its calls; past it the turn stops as `max_tokens` with `limit: 'maxOutputTokens'`. Needs Agneta 0.10.0 (an older one refuses it as an unknown field).

## 0.2.0 (2026-12-08)

Waiting through a sign-in from the approval window (`agneta/pairingWait`) needs Agneta 0.9.1 or later; with an older Agneta, `pair` and `requestAccess` give up at `timeouts.pair` as before.

- Fixed: a `requestAccess` that Agneta refused at once (another request waits on the connection) cleared the waiting request's `pairingCode`; and `requestAccess(scope, { timeout: undefined })` lost the pair timeout.
- Changed: `pair` and `requestAccess` wait as long as Agneta says the user is still busy with them (`agneta/pairingWait`, sent when the approval window shows the request, while the user connects a provider from it, and after one is added), plus ten seconds, instead of giving up at `timeouts.pair`. A shorter `timeouts.pair` no longer bounds the wait with such an Agneta: pass a `signal` for that.
- Added: a session stopped by a limit the user set says which: `ended`'s `{ reason: 'stopped', stoppedBy: 'limit' }` and the turn's `stopped` event carry `limit` (`agneta/sessionStopped`'s: which limit, its value, who set it). A stop forced by a policy limit carries none; the prompt's `result.limit` says it.
- Changed: a permission handler's `{ optionId }` that the request didn't offer is answered `cancelled`, as in the Swift client, instead of being passed on to the engine.
- Changed: `reconnect.delay` and `reconnect.maxDelay` must be positive numbers; `delay: 0` retried in a tight loop. A bad value throws `TypeError` when the client is made, as in the Swift client; left `undefined`, they take their defaults.
- Fixed: after `requestAccess` was refused or timed out, `pairingCode` still held the code it had shown.
- Changed: `waitForProvider(kind, { timeout })` rejects with `TimeoutError` (`kind: 'timeout'`) when its own timeout runs out, as the Swift client throws `.timeout`, so an app can tell it from its own abort (`AbortedError`).
- Fixed: `params` passed to `newSession`, `loadSession` or `fork` replaced the client's own `cwd`, `sessionId`, `mcpServers` and `_meta`: a `_meta` there silently dropped the policy, task and results declaration (while the client still treated the results as declared). `params` now only adds, as in the Swift client: give MCP servers with the method's own option.
- Fixed: `connect()` while a reconnect was retrying in the background got that reconnect's outcome: a removed access failed with `NeedsPairingError` instead of opening Agneta's approval window, a stopped Agneta failed without asking `guide`, and the retries went on. The app's own connect now takes over: the reconnect stops, and it connects its own way (its `signal` ends the wait for the reconnect's last attempt too).
- Added: `requestAccess(scope)` (`agneta/requestAccess`): a paired app asks for more (a provider, an engine, workspace tools, folders, developer access); the user approves in Agneta, and the grant changes in place, with the same token. Resolves with `{ changed, access, unmet }`; a no rejects with `NotAllowedError`. Needs Agneta 0.9.0 or later (one that lists `agneta/requestAccess` in its extensions).

## 0.1.0 (2026-11-22)

The first release on npm. Structured results need Agneta 0.8.0 or later (pass `minimumVersion: '0.8.0'`); the rest works with the Agneta versions each feature names in the README.

Hardening:

- Closing from a pairing callback cannot reopen the client. Closing cancels connection and guided-connect work, including a socket upgrade still in flight. An already aborted open creates no socket.
- Both disk token stores write through unique, exclusively created, owner-only temporary files and atomically replace the destination. Concurrent saves cannot share a temporary file; destination symlinks are replaced.
- Malformed JSON-RPC replies fail their call with `ProtocolError`. Message observers receive detached, credential-redacted copies so they cannot change the reply delivered to the app.

The first version: Agneta's whole app protocol ([docs/APP_PROTOCOL.md](https://github.com/olofd/agneta/blob/main/docs/APP_PROTOCOL.md)), typed.

- **Connecting:** the release and Agneta Dev ports or any address; `ConnectionRefusedError` for a refused upgrade, `NetworkBlockedError` for an app that may not connect at all (a sandbox without `network.client`), `ConnectionClosedError` for a connection that went; quiet reconnecting with backoff.
- **Getting Agneta:** an environment (`nodeEnvironment()`, `electronEnvironment({ app, shell })`, or your own) to find Agneta through LaunchServices; `presence()` (running, installed and where, on its disk image, not installed); `connect({ guide, onProgress })`, which asks the user each question (get Agneta, open it, update it, connect a provider), opens the install page `https://agneta.dahlbom.io/get/` and Agneta itself only on a yes, waits while the user installs, and reports every step in words; `NotInstalledError`, `NotRunningError`, `OutdatedError` and `DeclinedError` without one; `minimumVersion`; and the parts (`openInstallPage`, `openAgneta`, `waitForAgneta`, `isAgnetaInstalled`).
- **Before pairing:** `catalog()`, `setup()`, `waitForProvider()`, and `connect({ setup })`.
- **Pairing:** the scope's `tools`, `folders`, `providers`, `engines` and `sandbox`, the pairing code, Allow Once and Always Allow, `unmet`; token stores in memory, in a file, and encrypted with Electron's `safeStorage`; a token Agneta no longer accepts is forgotten.
- **Access:** the access report kept current by `agneta/accessChanged`, with `chooseProvider` and `providerEngines`.
- **Sessions:** new, load (with the replayed history), fork and close, with the account, engine, every policy field, task, instructions, live trace and MCP servers; engine downloads waited out with progress. `appTools: 'always'` puts the app's MCP tools in the model's context from the first request (`agneta/appTools`), and `session.appTools` says what the session got. `policy.builtins` keeps only the named groups of the engine's own tools, and `session.builtins` says which the session has.
- **Turns:** a turn is a promise and an async iterable of its events (updates, queued, rate limited, stopped), with its text, thought, merged tool calls, usage and limit; cancel, steer, and a signal to cancel.
- **Settings:** model, effort and mode by ACP category; instructions between turns.
- **Permissions:** answered per session or per client, declined without a handler.
- **Traces:** live records, overflow, and reading page by page.
- **Errors:** a class and `kind` for every code and data Agneta sends, with `advice`; `AppLimitError` for `-32016`, a limit the user set for the app.
- **Limits the user sets:** `access.limits`, each provider's `uncounted`, `agneta/limit`'s `appSpend` and `setBy`, `agneta/usage`'s `app`, and the `queued` event's `waitingFor`.
- **The raw layer:** any request or notification, typed for Agneta's methods, and every frame both ways.
- **Structured results** (`agneta/result`): `results` on `newSession`, `loadSession` and `fork` (named schemas with `every`, or `{ schema }`), `session.results`, `prompt`'s `result`, the turn's `structured` report, and the result tool's calls kept apart (`resultCalls`, `resultCallOf`); `session.ask` (an `Ask`: the value, its `turn` and `details`) and the one-shot `client.ask`; schemas as plain JSON Schema typed by `FromSchema`, as a Standard Schema with Standard JSON Schema (checked again, typed as its output), or with the app's own type and `parse`; roots that aren't objects wrapped and unwrapped. New error kinds in `AnyAgnetaError`: `resultMissing`, `resultInvalid` (with `submitted`) and `unsupportedByAgneta`; every Agneta error's `structured`, and `accepted` when `ask`'s turn failed after a value was accepted. A handle opened without `results` reads the declared schemas from the reply (`session.results.schemas`). An open whose caller gave up (signal, timeout) closes the session when Agneta's answer comes. `initialize`'s `_meta.agneta.results` is typed (`ResultCapabilities`), and traces' `result` records and the `allowed-by-agneta` permission decision.
