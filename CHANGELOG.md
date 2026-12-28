# Changelog

Notable changes to Agneta, newest first. Versions follow [semantic versioning](https://semver.org); until 1.0, the app protocol may change between minor versions, and each change says how.

## 0.14.2 (2026-12-28)

**For you**

- Tasks on a Claude account run again on a Mac with managed settings for Claude Code in `/Library/Application Support/ClaudeCode` (put there by an organization, or by an app's installer). Agneta's sandbox hid them, and a session doesn't start when they can't be read. The engines that run Claude Code may now read that folder, never write it, and the settings apply to Agneta's sessions too: a tool call they allow may go ahead without being put to Agneta or the app ([Managed settings](https://github.com/olofd/agneta/blob/v0.14.2/docs/ENGINES.md#claude-code)).

**For apps**

- A Codex file change that carries its diffs is recorded under its tool's own name (`tool: "apply_patch"`, before its display title, "Editing files"), and a `tool-call` or `tool-input` record whose call carries diffs names the files they change (`files`).

## 0.14.1 (2026-12-18)

**For apps**

- A steer's reply promises a read receipt (`receipt: true`) only once Agneta has found the engine's records, not by the engine's kind: where Claude Code's transcript was never found (another config folder), an app was told a receipt would come and none did.
- The same `agneta/stop {after: "tool"}` asked again while one waits joins it and keeps its deadline; before, each request moved it on. A stop whose cancel already went out is spent: one asked again acts anew, and a stop's deadline sends no second cancel once its tool calls have ended.
- `agneta/steer` answers at once: asking whether the engine's records hold the person's words no longer waits behind a read of those records in progress (on Claude Code, up to 32 MB of transcript).

## 0.14.0 (2026-12-17)

**For apps**

- [TypeScript client 0.7.0](https://www.npmjs.com/package/@agneta-ai/client/v/0.7.0) supports everything below. The Swift client gains `shows` and `MediaCapabilities.steering`; it sends `agneta/stop` and reads `agneta/steerRead` as any other request and notification.
- An app can declare at `initialize` that it shows compactions and notices (`clientCapabilities.session.compaction`, `.notices`; the clients' `shows`). Agneta now declares both to the engines, so they arrive typed; an app that didn't declare them gets the engines' own fallback, as before.
- Claude Code shares its thinking summaries; with `planning` kept, both engines send their plans.
- A steering message on Claude Code or Codex may carry the same pictures as a prompt, within the same limits (`capabilities.media.steering`); elsewhere it is still refused as `steering`.
- A prompt or a steer may name a file by a `resource_link` with a `file:` URI (a picture, a recording, anything large or many): the engine opens it with its own tools, and its bytes never travel in the prompt. Agneta sends it only when the file is there inside the session's folders, and reports it as a `link`. A file link elsewhere, which went to the engine unchecked before, is now refused (`outsideFolders`).
- A named steering message is known as read: once the engine's own records show its words taken in (Claude Code's transcript, a message that arrived during a tool call included; Codex's rollout), Agneta sends `agneta/steerRead` with its `messageId` (feature `steer.read`). The steer's reply says `receipt: true` when one will come; elsewhere (another engine) none does, and the message stays only delivered. Words are matched whole, so a short message isn't read in longer words that hold it.
- [`agneta/stop`](https://github.com/olofd/agneta/blob/v0.14.0/docs/APP_PROTOCOL.md) ends a running turn now, or with `after: "tool"` once the tool calls in progress have ended, so a build or a write is never cut in half; its answer says whether it waits. It waits at most `withinMs` (default ten minutes). Listed as the `stop.afterTool` feature. A stop of a turn still waiting in the queue takes it out of the queue, as `session/cancel` does.

## 0.13.1 (2026-12-14)

- Fixed an issue where Agneta’s menu bar panel could show only the Providers card. The status, menu, Settings, and Activity are visible again, including when the panel needs to scroll.

## 0.13.0 (2026-12-14)

**For you**

- Apps you’ve set up can start Agneta in the background without showing its menu or taking focus. You’ll still see requests that need your attention, such as sign-in and approval.
- When the last connected app quits, it can ask Agneta to quit too. Agneta stays open if you started it yourself, if you’re using a window or if work is still in progress.
- Opening the menu now shows the cards at the right size from the first frame.

**For apps**

- The Swift client and [TypeScript client 0.6.0](https://www.npmjs.com/package/@agneta-ai/client/v/0.6.0) support background launch through `connect` and `openAgneta`. The built-in macOS environments check the release signature before starting Agneta in the background.
- Use [`agneta/leave`](https://github.com/olofd/agneta/blob/v0.13.0/docs/APP_PROTOCOL.md#background-launch-and-departure) to request an idle quit when your app exits. Both clients disconnect normally from older hosts.

## 0.12.0 (2026-12-14)

**For you**

- Agneta reuses a verified Codex runtime when a release only repackages the same components. Downloads now follow the missing component, respect your choice of an external Codex install and wait for you to retry after a failure.
- Replace an API key in Settings → Providers without removing the account or its app access. Close the provider’s sessions before replacing the key. A plan sign-in now reports success only after Agneta saves the account.
- On a verified app’s first pairing, Return chooses **Always Allow**. Choose **Allow Once** for a single connection. Unverified apps and requests to replace saved access require an explicit choice.
- Long menu bar panels scroll while Settings and Activity remain accessible.

**For apps**

- Send pictures, transcripts and sampled video frames with [`agneta/media`](https://github.com/olofd/agneta/blob/v0.12.0/docs/APP_PROTOCOL.md#media-and-artwork). Check the session’s capabilities, handle validation errors by attachment index and read delivery receipts. Agneta rejects original recordings before the turn starts. New diagnostic traces omit recognized media payloads.
- Display inline images from assistant messages and tools with the Swift and TypeScript clients. Try the drawing tool in Project Chat and the residual plot in Replica Bench. The Swift client can extract movie frames and transcribe speech with an installed language model on macOS 26.
- Apps can use `deniedPatterns` to exclude matching paths from the session’s filesystem access. This version includes the changes from the unpublished 0.11.0 build.
- Fixed a Codex adapter issue that could reject structured responses and app tools when an approval request identified the tool call only by ID.

## 0.11.0 (2026-12-10, unpublished)

**For you**

- **Developer tools can see grants and answer approval requests in Agneta Dev.** Agneta Dev's diagnostics server lists every grant (`list_grants`) and the approval requests waiting (`list_requests`), and, once you turn on **Let developer tools answer approval requests** in Settings → Developer, answers one as its window would (`answer_request`): the window closes and the next request shows, and Settings records the decision. `agneta-diag grants`, `requests` and `answer` do the same from a shell. Agneta Dev serves developer tools on this Mac with a token of its own, written to its data folder for your account only, so no token is copied by hand. The CLI verifies Agneta Dev's listener without sending the token. Each answer is logged and the last ten are listed under the setting. The released Agneta has none of this.

**For apps**

- `agneta/policy` accepts `deniedPatterns` for filesystem access. Apps can keep matching paths, such as other project packages, out of a session even when they are created later. Check `policy.deniedPatterns` in `initialize` before sending the field. The Swift client and TypeScript client 0.5.0 expose the field. [App protocol](https://github.com/olofd/agneta/blob/v0.11.0/docs/APP_PROTOCOL.md#agnetapolicy)

## 0.10.1 (2026-12-08)

**For you**

- **Another copy of Agneta on the port is named, and Quit It quits it.** When an older copy (one a login item started, or a build left running) holds the port apps connect to, Agneta says which copy, with its version and folder, instead of "Agneta is using port 47321", and Quit It asks it to quit and takes the port. Agneta and Agneta Dev, on ports of their own, run side by side as before.

**Fixes**

- **An output cap stops a single long reply.** An engine records a model call's output only when the call ends, so a turn of one long reply ran past `limits.maxOutputTokens` to its end. The cap now also counts the reply and thinking text as it streams, at four bytes a token (an undercount for code and non-Latin text, so it never stops a turn early), and the turn stops as `max_tokens`.

## 0.10.0 (2026-12-08)

**For you**

- **Codex tasks run Agneta's own Codex.** Agneta downloads the Codex it's pinned to and checked against (0.174.0) when a ChatGPT plan is in use or a task first needs Codex, even if you have Codex installed yourself, so every task runs the same, tested version; Settings → Engines shows the download. To use your own instead, choose it there. Until Agneta's has arrived, a Codex of your own runs, if you have one; 0.172 or later is needed.
- **Codex installed in `~/.codex` works in every task.** An app that kept `~/.codex` out of its tasks also hid the Codex installed there from the engine, and every task failed with "Codex can't reach chatgpt.com". An engine's own program (its release folder, never `~/.codex` itself) now stays readable whatever a task's access denies; the rest of that folder stays denied, and no program's folder may hold the home folder, its Library, a secret or Agneta's data.
- **Up-to-date engines:** Goose 1.62.0, OpenCode 2.4.6, Claude Code's adapter 0.115.1, Codex's adapter 2.13.0 on Node.js 24.23.0.
- `agneta-diag denials <task>` lists what a sandbox refused while a task ran, from macOS's own reports: an engine often reports only the consequence. [Diagnostics](https://github.com/olofd/agneta/blob/v0.10.0/docs/DIAGNOSTICS.md#agneta-diag)
- **Developer scripts in Agneta Dev.** List a checkout once in Agneta Dev's new **Settings → Developer**, and scripts you run from it get access without the approval window: no wider than the checkout and the folders you list with it, with developer access unless you turn it off, and only while the script runs (a day at most). Never a process inside a sandbox, so no task can grant itself access. Their tasks show in the menu as the script's, Settings lists each live grant with **Revoke** (a revoked script stays refused until it's started again), and the log notes every grant.
- **Tasks can't reach Agneta itself or plant git hooks.** Agneta's own ports are closed to every engine and command on every address, developer access included, and what git would run in the repositories already in a task's folders (hooks, settings, the files that point git elsewhere) is read-only, so a task can't leave git something to run as you later. Commits, clones, `git init` and new worktrees work as before; changing an existing repository's settings (`git config`, `git remote add`) from a task doesn't.
- Installing with Homebrew (`brew install olofd/tap/agneta`) no longer prints a deprecation warning on Homebrew 7: the cask states its macOS requirement in the form Homebrew now expects.

**For apps**

- **Fork on every engine.** `agneta/fork` now works on Claude Code, Codex and OpenCode too, with each engine's own `session/fork` in a fresh engine under the fork's policy (`capabilities.fork` is true everywhere). A Claude Code task forks in the folder it worked in; another `cwd` is refused, saying why. Additive.
- **`initialize` lists `features`** (`steer.messageId`, `limits.maxOutputTokens`, `fork.everyEngine`), and a development build reports the version it's heading for (`0.10.0-dev`, not `0.0.0`), so an app needn't guess what a build offers.
- **`stoppedBy: "grant"`** (with a `reason`) when a developer script grant's end stops its tasks.
- **Steering a gateway can retry** (`agneta/steer` `messageId`). An app names each steering message; the reply and the trace carry the id, and the same id again in the session answers `delivery: "duplicate"` without delivering it twice (a retry while the first is in flight waits for its outcome; one that wasn't delivered may go again). `-32010` now says why no turn took it (`data.agneta.steer.reason`: `no-turn` or `turn-ended`). Additive.
- **A per-turn output cap** (`agneta/policy` `limits.maxOutputTokens`): the model's output within one prompt, summed over its calls; past it the turn stops as ACP's `max_tokens`, with `agneta/limit` naming it. An older Agneta refuses the field as unknown.
- **Developer script grants** (`agneta/scriptGrant`, Agneta Dev only, before `initialize`): accepted only for a listed checkout, from the process that holds the connection and runs from it, within the checkout's bounds; its token connects only from that process or one it started, outside any sandbox; refused with `-32002` and one sentence otherwise ([APP_PROTOCOL.md](https://github.com/olofd/agneta/blob/v0.10.0/docs/APP_PROTOCOL.md#developer-script-grants-agneta-dev)). The released Agneta answers it as unknown (`-32601`).
- Clients: the TypeScript client 0.3.0 (`npm install @agneta-ai/client`) has `steer(input, { messageId })` and `PolicyLimits.maxOutputTokens`, the Swift client `PolicyLimits.maxOutputTokens`. Its 0.2.0, published after 0.9.1, waits in pairing and More access while the user connects a provider from the approval window, lets a connect take over from a reconnect still retrying, and has `params` only add to a session's request. [Its changelog](https://github.com/olofd/agneta/blob/v0.10.0/clients/typescript/CHANGELOG.md)

## 0.9.1 (2026-12-06)

**For you**

- **Stronger containment for commands.** Contained commands have tighter access to system services, preferences, and the clipboard. They can't change the settings or hooks of the repository at the workspace root, or see metadata from denied folders. Repositories created inside the workspace have different protections. Commands find Xcode's tools on a Mac that never ran `xcode-select`. [Sandbox profiles](https://github.com/olofd/agneta/blob/v0.9.1/docs/ARCHITECTURE.md#sandbox-profiles)
- **Remove Access reaches an app's Allow Once connections and earlier tasks.** It asks before stopping tasks and cuts off access while engines shut down. Narrowing access also stops affected sessions from starting new turns. More access asked for while Settings changes stays as you set it, and a limit you set while more access is being saved is kept.
- **Clearer words.** Settings' footers read from the left; the Engines pane says what Goose means for a Claude plan where you choose it; the approval window says what developer access lets tasks do without "Like Terminal"; costs on a plan say they're at API prices and covered by it; a failed download or sign-in says why, and a failed sign-in can be tried again from its window.
- **Fewer stalls.** An update waits for running tasks only, not open idle ones. Stopping many stuck tasks takes as long as one. A failed resume no longer keeps a provider's turn slot until Agneta restarts. Reading the signature of an app that pairs or connects no longer holds up every other app.
- An app's request in the approval window no longer runs out while you connect a provider from it: it waits for the sign-in, and gives you five minutes from then to answer.
- **Less left behind.** An engine's earlier versions are deleted once an update has installed the new one, and so is a download Agneta quit in the middle of (each version of Codex's runtime is hundreds of MB). An app's build caches are deleted with its access.
- **When another program takes Agneta's port,** the panel names it and offers Try Again once you've quit it, instead of "may be in use" and a button to Settings. Agneta's alerts come in front of other apps' windows, not behind them.
- Opening Settings while it's open goes to the pane asked for in the same window, keeping what you'd typed (an API key half entered) and where you'd put it.
- ⌘Q asks about running tasks, and ⌘, opens Agneta's Settings. Clicking a running task in the panel opens it. VoiceOver hears a provider's badges and the menu bar item's.

**For apps**

- `agneta/pairingWait {"seconds"}` tells a waiting `agneta/pair` or `agneta/requestAccess` client how much longer to wait while the user connects a provider from the approval window, or when a queued request is shown. An unpaired connection stays open while its request is in the window. Both clients extend their timeout to match. [App protocol](https://github.com/olofd/agneta/blob/v0.9.1/docs/APP_PROTOCOL.md#pairing-once-per-app)
- Pairing and More access take one request at a time per connection: a second while one waits is refused with `-32600` (More access did this already). A connection that pairs again, or initializes with another token, has the tasks of its earlier grant stopped (`agneta/sessionStopped`).
- An app running on a signed runtime (`node`, Python, Electron in development) pairs as an app Agneta can't verify. The runtime's signature identifies the runtime itself. [App protocol](https://github.com/olofd/agneta/blob/v0.9.1/docs/APP_PROTOCOL.md)
- A folder an app asks for may not reach Agneta's own working places (app workspaces, build caches, its items in the temp folder).
- Typed results refuse patterns with back references and read `[:…:]` inside a class as ECMA-262 does.
- A Claude plan's transcript folder belongs to the workspace that first used it: another workspace whose name Claude Code maps to the same folder is refused.

**Fixes**

- A resumed task (`session/load`) no longer repeats its earlier turns in its trace: the engine's replay of the conversation was recorded, and delivered live, as new `tool-call`, `tool-result` and text events under the resumed turn, so an app showing the trace showed every earlier tool call again with each turn sent after a load. The replay still reaches the app as `session/update`s before the load's result (a client's `session.history`).
- Development builds ("Agneta Dev.app") lost Codex and ChatGPT sign-in since 0.9.0's Codex install (a space in the path). Codex Agneta installed follows its pin when a release changes it.
- An engine still starting no longer outlives its account, Reset or Quit; a shared engine whose connection closed is replaced; one being replaced is gone before the next starts.
- Trace records stay readable however deeply a value nests, a broken last line no longer hides a whole trace, and live readers get what's written.
- Invalid Codex usage counters are skipped. The TypeScript client stays disconnected when it is closed while a foreground connection is waiting on a quiet reconnect.

## 0.9.0 (2026-11-29)

**For you**

- **A Claude plan stays signed in.** Claude Code renews a plan's login in its last 5 minutes and saves it in your keychain, which it can't do inside a task's sandbox: once the login ran out, every task failed ("Failed to refresh OAuth token") while Agneta still showed the account as ready. Agneta now lets Claude Code renew it outside the sandbox, as signing in does, before an engine starts and every 4 minutes while engines run, with no model call and no cost; Agneta never handles the token. A login that can't be renewed shows the account as **Sign in again**.
- **Opening Agneta from a link shows it.** `agneta://open` brings up Agneta's panel, and `agneta://open?view=apps` Settings → Apps. Such a window comes in front without taking focus and ignores clicks for a moment, so a page can't open it just as you click; a link can't change anything. Someone who hasn't connected a provider yet gets the Welcome window, as before.

**For apps**

- **More access without pairing again** (`agneta/requestAccess`, in `initialize`'s extensions). An app that has access asks for more in pairing's terms: another provider or engine, workspace tools, folders, developer access. Agneta asks the user in the approval window, starting from what the app has and naming what it adds (an app Agneta can't verify shows a code again). A yes changes the grant in place: the same token, workspace, tasks and limits, and every connection holding it is told (`accessChanged`). A no is `-32002` and changes nothing; nothing new is answered at once with `changed: false` ([APP_PROTOCOL.md](https://github.com/olofd/agneta/blob/v0.9.0/docs/APP_PROTOCOL.md#more-access)). Additive. The TypeScript client has `requestAccess(scope)` and the Swift client `requestAccess(scope:)`.

**Fixes**

- **A prompt after a stopped round no longer comes back cancelled.** When a session ended while Agneta was still recording an already answered turn, that turn was marked cut off, and the mark stayed for the session's next prompt after `session/load`, which then came back `cancelled` although its engine ended the turn.
- **Shell commands no longer hang when Agneta is busy.** The tool broker waited for each command's end through Swift's shared threads; with all of them taken (a 3-core Mac running several tasks), every command could hang. It now waits on its own thread. Engines' usage records are read off those threads too, so a slow read can't hold up the rest of Agneta.
- **A session's last cost is counted when it ends during a usage read:** the read in flight is waited for before the final one, so its rows count toward the app's spending.

## 0.8.0 (2026-11-22)

0.7.0 was not published as a release of its own: updating from 0.6.0 brings its changes too, listed under [0.7.0](https://github.com/olofd/agneta/blob/v0.8.0/CHANGELOG.md#070-2026-11-21) below (no engine output in another app's task, crash cleanup of engine homes, a paused account checked again while a session opens, traces read without holding up other apps, and client fixes).

**For apps**

- **Swift client:** the `AgnetaClient` Swift package provides native WebSockets, Keychain pairing, async sessions and streaming turns, policies, MCP registrations, permissions, traces and typed structured results. It is also a standalone package in `clients/swift` ([README](https://github.com/olofd/agneta/blob/v0.8.0/clients/swift/README.md)).
- **The TypeScript client is on npm** as [`@agneta-ai/client`](https://www.npmjs.com/package/@agneta-ai/client) (`npm install @agneta-ai/client`), published from GitHub Actions with provenance; its own versions and notes are in [its changelog](https://github.com/olofd/agneta/blob/v0.8.0/clients/typescript/CHANGELOG.md).
- **TypeScript client hardening:** closing cancels an in-flight connection or guided flow, and closing from a pairing callback cannot reopen it. Token files are replaced atomically through unique owner-only temporary files. Malformed replies fail explicitly, and message observers cannot mutate delivered replies.
- **Structured results** (`agneta/result`, in `initialize`'s extensions). A session declares JSON Schemas when it opens; a prompt asks for one by name, or every prompt does; the model submits the value through a tool Agneta serves, Agneta checks it against the schema the same way on every engine and answers the model with what's wrong, and the prompt's reply carries `_meta["agneta/result"]`: `valid` with the value, or `invalid` or `missing` with why ([APP_PROTOCOL.md](https://github.com/olofd/agneta/blob/v0.8.0/docs/APP_PROTOCOL.md#structured-results)). Schemas are a documented subset of JSON Schema 2020-12; anything outside it is refused, never ignored. Additive: an app that doesn't use it sees nothing new, and Agneta listens on nothing new until a session declares results.
- **App server names starting like Agneta's result server's** (`agneta-result`, `agneta_result`, `agneta.result`, `agneta-result__…`, any case) are refused with `-32602`, as engines' own server names already are.
- Sessions that declare results load the app's tools up front (`agneta/appTools` `always`) on every engine. `initialize` says what structured results can do in `_meta.agneta.results`. A request over the result server's 1 MB cap is answered `413`.
- Structured results measured on real models ([ENGINES.md](https://github.com/olofd/agneta/blob/v0.8.0/docs/ENGINES.md)): Claude Code with Sonnet, and Codex with Luna and Terra, each pass every call on to Agneta; all 36 runs of the probe's cases ended valid and correct. Before the change below, Codex's needed one correction on the constrained case.
- The result tool's description lists the schema's limits in words (counts, lengths, numeric bounds, patterns). Luna and Terra then met `maxItems` on the first call in 12 of 12 runs, against 0 of 6 before, halving that case's model calls and time. The words are read from the compiled schema, once, within a budget, and are said only for the kinds of value they apply to.

**Fixes**

- **Result validation edge cases:** regex grammar is checked as JavaScript Unicode syntax before bounded ICU matching (stricter than before: `\-` outside a class, `\p{Latin}` without `Script=` and other syntax JavaScript's `u` mode refuses are refused), and combining marks cannot hide regex delimiters. Everywhere Agneta reads JSON (apps' and engines' messages, its own records), duplicate and canonically equivalent object keys, and keys with more than 30 combining marks in a row, are refused before decoding, preserving every schema constraint; malformed RPC frames with a usable id are answered rather than left waiting.
- **A message nested more than 128 levels deep no longer stops Agneta.** Decoding it recursed past the stack: an app, an engine or a model's tool call could crash Agneta with under 1 KB. It's refused before decoding; a request that deep is answered with `-32600`, and a reply that deep fails the request it answers instead of leaving it waiting.
- **Agneta's local HTTP servers** give a request 2 s to arrive and then hold its connection until it's answered, so idle connections can't block real requests, and refuse malformed header names. The diagnostics server answers MCP's version negotiation and malformed requests as the spec says.

## 0.7.0 (2026-11-21)

**For you**

- **One app's task no longer shows another's engine output.** A shared engine's error output went into every task's trace on that engine, whichever app ran it; it now stays in Agneta's log.
- **Engine homes left by a crash are cleaned up again.** A crash or a full disk before a task's trace was complete stopped the cleanup of unused engine homes for good; now a trace whose owner can't be read only defers it while it may still be written.
- **A task whose trace can't be made says so** to whatever watches the task, as a trace that fails later does.
- **`agneta-diag tasks` reads the task database without changing it,** and waits out a moment the host holds it; `agneta-diag tail -f` follows a resumed task to its current end.

**For apps**

- **A paused account starts nothing new, even mid-open.** An account paused while a session was opening or loading could still get that session; Agneta now checks again before replying and refuses with `-32013`, as a prompt is.
- **Reading a trace never holds up other apps.** A large trace's page was read on the router; it now reads in bounded steps beside it, and the owner check still runs.
- **Trace exports keep a call's token counts** (`input` in a model call and in a turn's ledger) when content is redacted; tool inputs are still removed.
- **`@agneta-ai/client`:** a `close()` that fails or times out leaves the session open, so it can be closed again; a later `loadSession` ends the earlier handle and takes over, its replay going to the new one. An ended handle refuses `prompt`, `steer`, `setMode`, config and instructions, and a finished turn's `steer` rejects with `NoTurnRunningError`.
- **The examples:** Project Chat streams a reply as it's written and says why Agneta stopped a session; Replica Bench keeps a stopped session's reason on screen.

## 0.6.0 (2026-11-21)

0.5.0 was not published as a release of its own: updating from 0.4.0 brings its changes too, listed under [0.5.0](https://github.com/olofd/agneta/blob/main/CHANGELOG.md#050-2026-11-20) in the changelog (per-app limits, sandbox modes for each app, moving to Applications, and more).

**For you**

- **Clearing history gets through when Goose answers late.** A shared Goose that deleted a conversation only after Agneta had stopped waiting kept it on the list for good: asked again, Goose said the session wasn't there, and Try Again couldn't clear it. Agneta now reads Goose's database first and only clears what's left of one it no longer has.
- **A Goose that stops answering costs one wait per clear,** not 10 s for every conversation on the list: the rest wait for the next try.
- **Claude Code's usage is complete call by call.** Each model call's output was the count at the start of its stream (a few tokens), so a task's live usage on Claude Code showed far too little until its turn ended. Agneta now reads each call's final usage from Claude Code's own session transcript, its subagents' calls too, as each call ends.

**For apps**

- **A fork or load right after a task starts finds it.** The task's record reached the disk a moment after `session/new` replied, so on a busy Mac an `agneta/fork` or `session/load` sent at once could be refused with "Unknown session". The record is now written before the reply.

- **Your MCP tools up front, on every engine** ([`agneta/appTools`](https://github.com/olofd/agneta/blob/main/docs/APP_PROTOCOL.md#agnetaapptools)), additive. Claude Code defers MCP tools behind its tool search: the model sees only their names, and loads each with `ToolSearch` before its first call, so an app whose tool descriptions are the instructions for its job saw them used less than when Claude Code ran with tool search off. `_meta["agneta/appTools"]: {"load": "always"}` on `session/new`, `session/load` or `agneta/fork` turns tool search off for that Claude Code session and leaves `ToolSearch` out, so every tool's description and schema is in the first request; so does Goose on a Claude plan, whose model is Claude Code. Codex defers them too, on every model it lists (its default `gpt-6.1-sol` included): there `always` names your servers in Codex's `direct_only_tool_namespaces`, which bypasses deferral. OpenCode and Goose on an API key already send them all. Without it nothing changes. A load or fork keeps the original's unless its `_meta` sets another; a malformed value is refused with `-32602`. The reply's `_meta.agneta.appTools` says what the session got (`load`, and `upfront`: whether the tools are in the model's first request). `@agneta-ai/client` takes it as `appTools: 'always'` and reads `session.appTools`.
- **A model call's usage on Claude Code is final when it arrives** (`model-call` in the trace, live delivery included): `outputPartial` is `false` and `basis` is `engine-transcript`. It arrives when the call ends rather than at its first content block, and a turn's result waits for its last call's, about 25–50 ms. When the transcript doesn't give a call's final usage in time (5 s after its next call began, or within 1 s of the turn's end), the stream's count is recorded as before, `outputPartial: true`, `basis: engine-stream`; when it gives none at all, calls are recorded from the stream at once. A turn stopped by a limit or cancelled isn't waited for. The turn's ledger is still Claude Code's own totals (`engine-turn-totals`), which include side calls; `callLedger` now adds up the final counts ([ENGINES.md](https://github.com/olofd/agneta/blob/main/docs/ENGINES.md#claude-code)).
- **Only some of the engine's own tools** ([`builtins`](https://github.com/olofd/agneta/blob/main/docs/APP_PROTOCOL.md#narrowing-the-built-in-tools) in `agneta/policy`), additive. Under developer access an engine brings its whole set (Claude Code's web fetch and search, subagents, skills, plan mode, schedules), and an app had no way to say "developer access, but without these". `"builtins": ["read", "edit", "execute"]` keeps only those groups of the engine's own tools, named the same on every engine (`read`, `edit`, `execute`, `web`, `subagents`, `skills`, `planning`), contained or not; it never gives more than `tools` and `sandbox` do. Claude Code gets the exact tool list, still without what reaches the claude.ai account, Monitor and PowerShell; Codex turns off each group left out; Goose and OpenCode enable only the kept tools. An engine that can't honour a narrowing is refused with `-32602` and why: Goose always offers its skills, and on a Claude plan runs Claude Code; Codex always offers `apply_patch`; both read files only through their shell, so `read` needs `execute` there. Permission requests outside the kept groups are refused, under developer access too. A load or fork keeps it with the policy; the reply's `_meta.agneta.builtins` and the trace's `meta` say what the session has. Without it nothing changes. `@agneta-ai/client` takes it as `policy.builtins` and reads `session.builtins`.
- **Codex's own shell is off in app-only sessions too.** They got no Codex settings of their own, so Codex offered the model its own command tools (`exec_command`, `write_stdin`), which bypass Agneta's broker (inside Agneta's sandbox their commands fail, since Codex's own sandbox can't nest there). Measured on Codex 0.167.0, they're now gone, as in every other session.

## 0.5.0 (2026-11-20)

**For you**

- **Set limits for each app,** in Settings → Apps: what it may spend on your API keys a day, a week or a month (at API prices), how many of its tasks run at once, and how many new tasks it starts an hour or a day. Its usage today is shown first, so you see what a limit would mean. At a limit its tasks stop and the app is told why; extra tasks at once wait their turn. Plans aren't charged per call, so their tasks aren't counted, and Codex, which reports no cost, doesn't run on an OpenAI key while spending is limited. The panel says when an app reaches its limit. Your limits stay with the app when it pairs again.
- **OpenCode's usage is complete.** A turn with several steps recorded only its last, so cost on OpenCode, and a `maxCostUSD` limit, counted too little. Each step's usage is now read once OpenCode has finished writing it.
- **Agneta moves itself to Applications.** Started from its disk image (or from a download macOS runs from a temporary place), Agneta offers to move to Applications and open again from there (a download it was started from goes to the Trash). When the same or a newer Agneta is already there, it offers to open that one instead, and never replaces it. A copy run from the disk image ended when the image was ejected, and apps that open Agneta found it gone.
- **One window on first run.** When an app asks you to connect your AI, or asks for access, while Agneta's welcome window is up, the welcome window closes: the app's window does the same job and says who asked.
- **Homebrew points to the website,** and after installing says to open Agneta from Applications and find it in the menu bar.
- **Clearing history removes a Codex task completely:** Codex deletes its own session, including its copies in Codex's databases, not only its session file.
- **Deleting a task deletes all of its conversation:** a task that ran on an API key without built-in tools shares its account's Goose, which kept the conversation until you signed out. Now Agneta asks Goose to delete it, then rewrites Goose's database so no file still holds the words.
- **Model and Effort… names the engine's own choice:** "Codex's default (its model)" rather than just "Codex's default", so leaving it to the engine says what that means.
- **Choose how far each app reaches:** **Developer access** (as in a terminal: the internet, your home folder and your toolchains, with credentials and Agneta's data kept out) or **Contained** (the task's folders, no internet for commands), when you allow an app and later in Settings → Apps. Apps you allowed before stay contained.
- **Reset tells you when a sign-in may remain.** A plan's sign-in is in the login Keychain, and only Claude Code's or Codex's own logout removes it. When one isn't installed or its logout fails, Reset (and Sign Out) now says which sign-ins may still be there and how to delete them in Keychain Access, instead of reporting a full reset. A reset interrupted and finished at the next launch now finds your Claude Code and Codex first.
- **Reset stops downloads.** An engine download under way when you reset could finish afterwards and put its files back; it's now stopped before anything is deleted.
- **Clearing history keeps trying.** A conversation in an account's shared Goose that couldn't be deleted at once (Goose not there, failing or not answering, its database in use, or Agneta quitting) was lost track of. Agneta now keeps a list of them until Goose has deleted each and no file of its database holds the words, asks again at launch and after each clear, and says when it couldn't, with **Try Again**.
- **A changed model takes effect on the next task.** An account's shared Goose kept the model it started with, so clearing a custom model (or changing the model, key or defaults) didn't apply until Agneta restarted. Now its shared engines restart for the next task; one busy with a task finishes it first.
- **The approval window highlights what Return does:** Allow Once for a verified app, and nothing for an app Agneta can't verify, so nothing draws the eye to letting it in. Always Allow is one click, as before.
- **Clearer details and panel:** a task's details say which account it ran on ("Claude plan", "OpenAI API key") and what its commands could reach, by the mode it ran in; Activity names only an unusual ending (Stopped, Didn't finish); a failed download's Try Again sits under its message.
- **A tidier approval window:** one Access card with the app's tools, folders and mode, **Engines…** in its header, and an unverified app's code on one row. It shows only what the app asked for, with a **Connect** row for a provider you haven't connected yet.

**Security**

- **A contained task can no longer be given a socket or port beyond the app's own and its granted folders.** A policy's `toolSockets` and `toolPorts` weren't held to the grant, nor shown when you allowed the app, so an app could hand a contained task Docker's socket (which starts containers that mount your home) or any local service's port. Under Contained a socket must now be inside a folder you granted the app or served by the app itself, and a port served by the app itself: Agneta connects to it and the kernel says who answered, which must be a process signed by the app's developer (any of its programs), or, for an app Agneta can't verify, the app or a process it started. Otherwise the session is refused when it opens, naming the socket or port and why. It's checked again before each command and about every second while commands or background jobs run, and a session whose app no longer serves one stops (`stoppedBy: "reach"`, with why); in between, a running command can still reach a program that took the app's place, for about 1.5 s (3.5 s if that program is slow to answer, longer under load). At most 16 such sockets and ports per session. Developer access is unchanged. **For apps:** start the server your commands reach before opening the session, and keep it running ([APP_PROTOCOL.md](https://github.com/olofd/agneta/blob/v0.5.0/docs/APP_PROTOCOL.md#tool-ports-and-sockets)).
- **A token is never issued if the random generator fails.** Apps' tokens, the diagnostics token, the tool broker's token and the trace redactor's salt ignored the system generator's status, so a failure would have left a guessable all-zero value; Agneta now stops instead. The tool broker's token, two UUIDs before, is now 32 random bytes like the rest, and an unverified app's pairing code is drawn uniformly from all six-digit codes.
- **An app that passes its connection on can't borrow another app's identity.** Agneta verifies a connecting app by its code signature; a connection held by more than one process (passed to a signed app the program launched) now counts as unverified, with a code to compare.
- **Claude Code asked about nothing.** The adapter starts every session in `auto`, where Claude Code decides its own permissions: measured, Bash and Monitor ran without a single permission request, so Agneta couldn't refuse commands while a task had no network. Every Claude Code session is now set to the mode that asks, on new and on resume.
- **Resumed Claude Code tasks lost their settings.** A resumed or forked task was opened without Agneta's options, so the adapter fell back to its defaults and loaded the workspace's own `.claude/settings.json`, which the agent can write (hooks, environment, permissions). Measured: a planted hook ran and its environment reached commands. Resume and fork now send the same options as a new session, and Claude Code reads no MCP configuration of its own.
- **Claude Code offers only the tools a policy names.** Agneta passes the exact built-in set, so a tool a new Claude Code adds (Monitor, which runs commands, was one) stays off until Agneta allows it. Read-only commands, which Claude Code ran without asking inside the engine's own sandbox, now go through Agneta's broker like every other.
- **Permission requests are judged by tool name, not only kind.** A request of kind `other` passes only for a tool known to run nothing.
- **A task's sockets follow the folder rules.** A policy's `toolSockets` weren't checked like its folders, so a session could be handed a socket in another app's private storage, Agneta's data or `~/.ssh`. They are now; and a folder not made yet under `/tmp` is checked against its denied parent like any other.
- **Contained commands can't look names up.** A lookup of a made-up host name could carry data out; a contained command now reaches no resolver, only its loopback ports.
- **No command outlives Agneta.** Commands still running, background jobs included, end when their engine ends, when Agneta quits, and when Agneta itself dies. One that starts a session or process group of its own can still outlive them (see the protocol's known limits).
- **Folders swapped for links grant nothing.** A session can replace a folder it may write (its engine's home, its scratch folder, its app's workspace or caches) with a link elsewhere. Agneta now puts its own folders back before each start, never follows such a link, and checks granted folders without following their last link.
- **Writable folders are pinned:** a session can work inside them, but can't rename, remove or replace them.
- **Profiles pass inline** (`sandbox-exec -p`), never as a file an engine could rewrite.
- **Sign-in and sign-out act only on Agneta's own folders.** Before Claude Code or Codex runs on an account folder outside the sandbox, Agneta makes it a real folder again and clears anything an engine planted there.
- **Codex's trusted files** (`.env`, `AGENTS.md`, hooks, skills, rules, prompts) are cleared before each start and read-only to its engines, and so are **Claude Code's account settings files** (`settings.json`, hooks, skills, agents, commands, `CLAUDE.md`).
- **Broker tokens aren't in environments.** Any process of yours can read another's environment, so each engine reads its token from a file of its own. An API-key account's key is still in its engine's environment (a known limit).

**For apps**

- **Quitting Agneta disconnects apps first.** An app with a task open could hear `agneta/sessionStopped` with `stoppedBy: "engine"`, as if its engine had crashed, because Agneta stopped the engines before closing the apps' connections. Apps now see the connection close (the client library's `disconnected`), and their sessions end with it.
- **Limits the user sets** ([the protocol](https://github.com/olofd/agneta/blob/v0.5.0/docs/APP_PROTOCOL.md#limits-the-user-sets)), additive: the extension `agneta/appLimits`; `limits` in the access report and each provider's `uncounted` engines; the error `-32016` when a limit is reached, with `data.agneta.appLimit`; `agneta/limit`'s `"limit": "appSpend"` and `setBy` (`app` for the policy's limits, `user` for the user's); `agneta/queued`'s `waitingFor`; `agneta/usage`'s `app`. `@agneta-ai/client` types them all (`AppLimitError`).
- **Getting Agneta** ([APP_PROTOCOL.md](https://github.com/olofd/agneta/blob/v0.5.0/docs/APP_PROTOCOL.md#getting-agneta)): how an app tells whether Agneta is installed, running or neither, and takes its user from nothing installed to a working connection, through a stable install page, [agneta.dahlbom.io/get](https://agneta.dahlbom.io/get/).
- **`@agneta-ai/client`, the official TypeScript client** ([clients/typescript](https://github.com/olofd/agneta/blob/v0.5.0/clients/typescript/README.md)): the whole app protocol, typed, in Node 22+ and Electron's main process, with no dependencies. It connects, helps the user get and open Agneta, pairs and keeps the token, follows access changes, opens, loads and forks sessions, streams turns, answers permission requests, reads traces, and maps every error code to a typed error; a raw layer sends anything else. Project Chat and Replica Bench now run on it. Published to npm separately, from `client-typescript-v*` tags.
- **A task stopped mid-turn answers its prompt as cancelled,** as the protocol says, even when the engine never answers it (Stop, a removed provider, narrowed access). Before, the prompt could wait on a shared engine indefinitely, or fail as "The engine stopped".
- **`maxCostUSD` is checked before a prompt is sent:** a task already over its limit spends nothing more.
- **Fewer false rate limits:** an error that merely says "429" or "limit reached" (a token count, a context window, a tool's output) is no longer reported as `agneta/rateLimited`.
- **`agneta/trace/read` no longer reports `complete` before a task's last records are written.**
- **A request answered with a malformed error ends.** An error without a message, or with a string code, was dropped as unreadable, so the request it answered (a turn, a permission request) waited until the connection closed. It now ends as an error, keeping a usable code.
- **A new pairing with `workspace` tools now defaults to developer access.** A session that doesn't send `"sandbox"` runs with the grant's mode, and under developer access `network: "none"` doesn't apply: commands reach the internet and read the home folder. Send `"sandbox": "contained"` to keep the old behaviour. Grants made before this stay contained.
- **Codex reserves the tool server name `agneta`** (its shell): a server of yours with that name is refused on Codex.
- **New fields:** the pairing reply's `unmet`, each provider's `sandboxLevels` and `scope.sandbox` in the access report, and `_meta.agneta.sandbox` in each session's reply.
- **Ask for exactly what you need.** A pairing scope can name the `providers` (kinds, or `"all"`), the `engines` and the `sandbox` (`contained`, `developer` or `any`), and the approval window is narrowed to them. The reply's `unmet` says what wasn't given, and why.
- **Before pairing:** `agneta/catalog` says what Agneta offers (each provider kind, whether one is connected, its engines and their modes) and its `version`, and `agneta/setup` asks Agneta to help the user connect a provider. With nothing connected, the approval window lets the user connect one in place.
- **Claude Code and Codex run commands on the contained path.** Claude Code's Bash goes through Agneta's broker, as Goose's does, and so do Codex's commands, through Agneta's own `shell` tool in place of Codex's: under the session's command sandbox, with no network, every command in the trace. Monitor stays off.
- **Background jobs live on, as in a terminal.** A command's background job keeps running after the command returns, and ends with its engine.
- **`toolEnvironment`** sets variables for commands: your toolchain's `PATH` (inside the session's folders, ahead of everything else), `CARGO_HOME`, `PYTHONPATH`, winning over developer access's own. Empty `PATH` entries are refused. Commands also find the selected Xcode's own `cc`, `git` and `python3`, wherever Xcode is installed.
- **Sandbox per app.** Each app's grant has a mode the user picks at pairing and in Settings → Apps: **Developer access** (the default: full power, as in a terminal, with known credential stores, sandboxed apps' data and Agneta's own kept out) or **Contained** (the session's folders, no internet for commands). A session may ask for less (`"sandbox": "contained"`), never more. Each engine says what it can provide (`sandboxLevels` in the access report): Goose on a Claude plan provides developer access only, and is refused, with why, for a contained task. The reply says what each task got (`_meta.agneta.sandbox`). Apps paired before this, and apps granted fewer than workspace tools (which the approval window offers no choice), stay contained. Under developer access each app builds with caches of its own, never yours; Claude Code keeps its own tools (web fetch and search, subagents, skills) apart from those that reach your claude.ai account or devices, and Monitor and PowerShell; Codex gets web search and still asks before edits (`workspace-write`). See [the protocol](https://github.com/olofd/agneta/blob/v0.5.0/docs/APP_PROTOCOL.md#sandbox).

## 0.4.0 (2026-11-18)

A new look, a website, and a default model and effort for each provider.

**Updating from 0.3** keeps your providers, apps and history. As a new minor version, the update is shown with these notes rather than installed silently.

**For you**

- **A new icon:** Agneta's linked rings in white, on a Swedish summer evening going coral to rose to violet. Agneta's windows take the same colours, quietly: a deep rose for links, checkboxes and toggles, the rings in the evening's gradient, a faint glow along the top of the panel and dialogs, and the one main button in each window as a subtle coral-to-violet gradient.
- **A proper installer:** the DMG opens on a dusk background with an arrow from Agneta to Applications and what to do next, and the disk carries Agneta's icon.
- **Downloads show their progress:** signing in to a Claude plan shows how much of Claude Code's adapter has arrived, and so do the panel and Settings for every engine download. Before, they showed nothing until the download was done.
- **Nothing left of an unfinished sign-in:** one cancelled, failed or cut short by quitting no longer leaves its folder behind; Agneta removes any at launch.
- **Agneta and Agneta Dev side by side:** a development build keeps its own port, data, Keychain items and logs, and now shows a small hammer on its icon and menu bar mark, so the two tell apart.
- **[agneta.dahlbom.io](https://agneta.dahlbom.io):** Agneta's website, with the documentation, built from this repository's own documents.
- **Default model and effort, chosen from a list:** each provider's menu in Settings → Providers has **Model and Effort…**, with the models and effort levels its engine actually offers. With none seen yet, Agneta asks the engine once, without sending a prompt. New tasks start with them unless the app picks its own. They replace the old free-text default model, which only Goose and OpenCode on an API key ever used.
- **Smaller fixes:** a finished task's line in Activity wraps instead of being cut short.

**For apps**

- A new session arrives with the provider's default model and effort already set, where the user chose them; the app can still change both ([APP_PROTOCOL.md](https://github.com/olofd/agneta/blob/main/docs/APP_PROTOCOL.md)).
- **Project Chat**, the example app, picks the Agneta it uses (**Use**: Agneta or Agneta Dev), remembers the choice, and names it in what it shows ([examples/project-chat](https://github.com/olofd/agneta/tree/v0.4.0/examples/project-chat)).

## 0.3.1 (2026-11-18)

Fixes from an outside review of 0.3.0's access rules: what an app may do now follows your choices at every moment, and less is left behind on disk.

**Updating from 0.3.0** keeps your providers, apps and history. From 0.2.0, Agneta asks you to reset, as 0.3.0 does; from this version on, an update across a minor version is always shown with its notes, never installed silently, even when Agneta downloads updates automatically.

**For you**

- **Pairing again is stricter.** An app Agneta can't verify gets new access when it pairs again with Always Allow, with a new workspace and none of its earlier tasks: it's known only by its name, which another program could give. A verified app keeps its access, and its other open connections get what you just allowed at once.
- **Remove Access cuts the app off first.** If Agneta then can't delete the saved access, the app stays listed and Agneta says so.
- **Clear History deletes Claude Code's transcripts and Codex's session files** of the tasks it removes, which were kept in the provider's folder until sign-out ([PRIVACY.md](https://github.com/olofd/agneta/blob/v0.3.1/docs/PRIVACY.md)).
- **Stuck engines stop.** A limit's 10 s grace starts even when the engine isn't reading, and an engine that doesn't answer within 60 s of starting is stopped instead of keeping its task waiting.

**For apps** ([APP_PROTOCOL.md](https://github.com/olofd/agneta/blob/v0.3.1/docs/APP_PROTOCOL.md))

- A session that opens while the app's access changes is checked against the access as it is then; one that no longer fits is refused with `-32602` and `data.agneta.accessChanged`.
- On Claude Code and Codex, a permission request with no tool kind, or one ACP doesn't define, is refused. An app's "always" answer is declined where the engine offers no "once" option, instead of being kept.
- A policy field of the wrong type (`"tools": 5`) is refused instead of read as left out.
- Until a connection has a grant, it gets small limits: 16 such connections at once, messages up to 256 KB, and 10 minutes to pair.

## 0.3.0 (2026-11-18)

You choose which of your plans and API keys an app may use; the app picks the engine. A 19 MB download, downloads you can follow, and calmer windows.

**Updating from 0.2.0:** this version reads none of 0.2.0's data. After the update Agneta asks you to reset; then connect your plans and keys again, and apps ask for access again. Until 1.0, versions don't carry data or protocol details over.

**For you**

- **Apps choose the engine; you choose what they may use.** The approval window asks only which providers (your plans and API keys) an app may use. Every engine is allowed unless you narrow them under Advanced, and Settings → Apps changes both later. Settings → Engines sets each provider's default engine, used when an app doesn't pick, and shows each engine's source, version, install and download. Settings → Accounts is now Providers.
- **No provider yet?** An app that asks before any is connected gets a window to connect one there, and it's ticked. A provider whose engine isn't installed yet can still be allowed; its row says what it needs.
- **One grant per app.** Always Allow for an app that has access already renews it, keeping its workspace and tasks, instead of listing it twice; the window says so.
- **Downloads you can follow.** OpenCode, Claude Code's adapter and Codex's runtime show their progress in the panel and in Settings; a failed download says why, with Try Again, and can be put away. Downloads are checked against their pins at every launch, whole, off the main thread.
- **A 19 MB download** (59 MB in 0.2.0). Codex's runtime (Node and codex-acp) is a download of its own, fetched the first time a ChatGPT plan or an app needs Codex.
- **Steadier engines.** A default engine whose download failed no longer keeps tasks waiting while another engine can run.
- **ChatGPT sign-ins stay in the Keychain,** not in a file Codex's own tools could read during a task. Sign Out and Reset remove them.
- **Calmer windows.** Dialogs keep their close button and buttons clear of their rounded corners, and filled buttons are easier to read in dark mode; the menu bar panel no longer shows a square outline; Agneta says provider, not account, for what it connects.

**For apps** ([APP_PROTOCOL.md](https://github.com/olofd/agneta/blob/v0.3.0/docs/APP_PROTOCOL.md))

- `agneta/access` returns the providers and engines an app may use, each engine's state on this Mac (ready, downloading, downloadable, failed or unavailable, and why); `initialize` (`_meta.agneta.access`) and pairing return the same, and `agneta/accessChanged` says when it changes. `session/new` takes `_meta.agneta.engine`; a refusal carries the current access. An engine that isn't here starts downloading when asked for (`-32015`, with the progress).
- Pairing's result says whether access is `remembered`: keep that token and reconnect with it; `-32001` means the user removed access.
- Model and reasoning effort: each engine's own settings, found by their ACP categories (`model`, `thought_level`), set with `session/set_config_option`. Tried on Codex, Claude Code, Goose and OpenCode.
- When Agneta isn't running, ask the user and open `agneta://open` (`agneta-dev://open` for a development build).
- Breaking: extension names lose their `@1` (`agneta/policy`, `agneta/task`, `agneta/usage`, …); `_meta.agneta.accounts`, `scope` and `workspace` in `initialize` moved into `access`; `engineUnavailable` and `engineChanged` are gone (a saved task whose engine stores sessions differently reports `stateChanged`).
- The Project Chat example shows all of it: it keeps its access, offers to open Agneta, and has provider, engine, model and effort pickers.

## 0.2.0 (2026-11-18)

A smaller download, a choice of engine per app, an app icon, and fixes. Agneta is now about 60 MB to download instead of about 175.

**Updating from 0.1.0:** 0.1.0 can hang when it quits, and installing an update quits it. If the update seems stuck, quit Agneta from Activity Monitor (Force Quit): the update then installs, and 0.2.0 quits normally from then on.

- **Choose the engine per app.** When an app asks for access, each account you allow can run that app's tasks on another engine than the account's default, and Settings → Apps changes it later. Every account shows the engine it runs on, in the panel, the approval window and Settings. New accounts start on a sensible default (Codex for a ChatGPT plan, Claude Code for a Claude plan when it's installed, Goose for an API key), and adding one asks nothing about engines. Apps see the abilities of the engine they actually run on in `initialize`; if that engine can't run, `session/new` says so (`engineUnavailable`) ([APP_PROTOCOL.md](https://github.com/olofd/agneta/blob/v0.2.0/docs/APP_PROTOCOL.md)).
- **OpenCode downloads when you choose it** (pinned and checked), instead of being bundled. If an account used OpenCode in 0.1.0, it downloads in the background after the update, and Settings shows the progress.
- **An app icon:** the two linked rings in ice white on winter-sea blue, a Liquid Glass icon on macOS 26.
- **Quit Agneta quits.** In 0.1.0 it could hang and leave the app unresponsive until force-quit.
- **Check for Updates** is always in the panel's ⋯ menu; a build that doesn't update itself says why.
- The menu bar panel is frosted glass, so what's behind it no longer reads through its text; Settings and task details keep their title bar, so scrolled content no longer runs into the title.
- Run a Test Task's pairing code opens as a normal, centred dialog that closes itself once you answer in Agneta.
- **Security and robustness:**
  - A session's folders go into its sandbox exactly as they were checked, so a folder an app swaps for a symlink afterwards can't widen it.
  - Policy limits are hard limits: an engine that ignores the cancel has its session ended after 10 s ([APP_PROTOCOL.md](https://github.com/olofd/agneta/blob/v0.2.0/docs/APP_PROTOCOL.md)).
  - A limit outside the range of whole numbers is refused instead of crashing Agneta.
  - Agneta never signals a process group once its engine's process number could belong to another program.

## 0.1.0 (2026-11-18)

The first public release, for macOS 14 or later on Apple silicon and Intel (tested on macOS 15 and 26). Download the DMG for your Mac below, or `brew install olofd/tap/agneta`. It is signed with a Developer ID and notarized by Apple.

- **For people:** connect ChatGPT or Claude plans (through your own Codex and Claude Code) and OpenAI or Anthropic API keys; approve which apps may use them, with the tools and folders each asks for, once or always; see and stop every task; Pause an account; remove an app's access; Reset everything.
- **For apps:** the Agent Client Protocol over a loopback WebSocket, with pairing, per-session policies (tools, folders, network, approval, limits) enforced or refused, steering, forking, resuming, usage in every result, and the task's trace, live or later ([APP_PROTOCOL.md](https://github.com/olofd/agneta/blob/v0.1.0/docs/APP_PROTOCOL.md)).
- **Engines:** Goose and OpenCode bundled, Claude Code and Codex from your own installs, each confined by a macOS sandbox profile, under one contract for the built-in tools each policy permits.
- **Diagnostics:** a structured trace per task, `agneta-diag`, and an optional local MCP server for tools.
- **Updates:** once you allow it, Agneta checks GitHub for new releases about once a day and installs one only when no task is running. Settings → General turns checks or automatic installs off.
