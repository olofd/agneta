# Architecture

How Agneta works inside, for contributors and for anyone deciding whether to trust it. What apps send and receive is in [APP_PROTOCOL.md](APP_PROTOCOL.md); the engines are in [ENGINES.md](ENGINES.md); traces and logs are in [DIAGNOSTICS.md](DIAGNOSTICS.md).

```text
App (sandboxed or not) ──ACP over a local WebSocket, paired──▶ Agneta (menu bar app)
                                                                 │ ACP over stdio
                                                                 ▼
                                  engine: Goose, OpenCode, Claude Code or Codex
                                  its own home, under macOS's sandbox
                                     │ model calls          │ the app's MCP tools
                                     ▼                      ▼
                                  the account's provider    the app's tool server (loopback)
```

- **Agneta** owns the accounts and their credentials, app pairing, the ACP router, each session's policy, the engines and their sandboxes, task history, traces, and the menu bar UI with Stop.
- **The engine** runs the agent loop: model call, tool call, repeat. Agneta pins it, isolates it and translates each session's policy into the engine's own settings.
- **The app** brings a workspace folder, instructions, its own tools as an MCP server, and a policy. It never sees the engine, its port or its credentials.
- **The provider** is reached with the account's API key or plan sign-in, from inside the engine.

## Code layout

| Path | What |
| --- | --- |
| `Sources/AgnetaKit/` | Everything testable without a window: a Swift package library |
| `  JSON/` | `JSONValue` (any JSON, lossless, 64-bit integers kept) and JSON-RPC 2.0 messages |
| `  ACP/` | `RPCPeer`: one side of a JSON-RPC connection, transport-agnostic |
| `  Transport/` | Newline-delimited stdio framing, the WebSocket server for apps, a minimal HTTP server and the MCP framing of Agneta's own MCP servers (diagnostics, structured results) |
| `  Results/` | [Structured results](APP_PROTOCOL.md#structured-results): the JSON Schema subset and its patterns (`ResultSchema`, `ResultPattern`), the validator, what a session declares and a turn asks (`ResultDeclaration`), a turn's result as a state machine (`ResultTurn`), and the result server. The router's part is `Router+Results` |
| `  Runtime/` | `AgnetaRuntime`: the router, engines and records wired together; it records grants and task history, cleans up after a crash and applies retention |
| `  Router/` | The router: its state, grants and access (`Router.swift`, `Access`, `AccessReport`), app connections, pairing and requests (`+Apps`), opening sessions (`+Sessions`), engine messages and permissions (`+Engines`), the turn queue and limits (`+Turns`), the limits the user sets for each app (`AppLimits`, `AppMeter`, `+AppLimits`), grant scopes, rate-limit detection |
| `  Engine/` | `EngineAdapter` and one adapter per engine, `BuiltinTools` (the built-in tools each policy permits, the contract every engine is tested against), the supervisor, CLI discovery, usage readers, crash recovery |
| `  Policy/` | `agneta/policy` parsing, the sandbox modes (`Sandbox`) and what developer access widens (`DeveloperAccess`), Seatbelt profiles, the tool broker |
| `  Pairing/` | Who is on the other end of a loopback connection |
| `  SignIn/` | Plan sign-ins and token refresh |
| `  Store/` | SQLite store, Keychain, Reset, Agneta's own folders made real before use (`OwnFolder`) |
| `  Diagnostics/` | Trace writer and normalizer, trace export, the diagnostics MCP server, the operational log |
| `Sources/Agneta/` | The menu bar app: a thin SwiftUI and AppKit layer that opens the runtime, tells it which accounts to serve, and observes it. `AppModel` holds what the windows show, with the engines on this Mac (`EngineLibrary`), apps asking for access (`Approvals`) and signing in (`SignInFlow`) in types of their own; `Tests/AgnetaTests` tests them without windows |
| `Sources/agneta-shell/` | The shell engines are given: forwards each command to the tool broker. Also Codex's MCP shell (`--mcp`) and the holder of a command's background jobs (`--hold`) |
| `Sources/agneta-diag/` | Command-line trace reader, shipped in the app |
| `Sources/agneta-testclient/` | A stand-in client app, built as a sandboxed app with Mac App Store entitlements; the panel's Run a Test Task uses it |
| `Sources/agnetad`, `agneta-probe`, `agneta-signin` | Development tools: a headless runtime (it approves every pairing, contained unless started with `--sandbox developer`), a direct engine probe, a sign-in driver. Not shipped |
| `Sources/AgnetaFakes`, `agneta-fakes` | Fake model and tool servers for tests: a library the test process serves, and a program for the example apps' and the TypeScript client's integration tests. Not shipped |
| `clients/swift/` | `AgnetaClient`, the official Swift app client: a standalone dependency-free package, also exported by the root package; native WebSockets, MainActor state, Keychain tokens and async turns ([README](../clients/swift/README.md)) |
| `clients/typescript/` | `@agneta-ai/client`, the official TypeScript client of the app protocol, published to npm on its own ([its design](../clients/typescript/DESIGN.md)). `clients/` holds every official client, one folder per language |
| `examples/` | Project Chat and Replica Bench: Electron apps on the TypeScript client, and the reference for how an app uses Agneta |
| `Engines/*.lock` | Pinned engine and runtime versions with SHA-256 hashes; `scripts/fetch-engines` and `scripts/fetch-codex` fetch them |

The only third-party library linked in is [GRDB.swift](https://github.com/groue/GRDB.swift). Engines are programs Agneta runs, never libraries it links. See [THIRD_PARTY.md](../THIRD_PARTY.md).

## The runtime

`AgnetaRuntime` (an actor) is what a host opens: the menu bar app, or `agnetad` without a UI. It opens the database, stops engines and marks tasks a crash left behind, starts the supervisor and router with the saved grants, and applies retention at launch and daily. Then it records what happens itself: each grant before its token goes out, each task's start, turns, usage and end in the order the router reported them (the outcome from how the task ended: closed by its app, stopped, or its engine exited), Remove Access, and what a task leaves behind (its trace and engine home) when it leaves history. A record that can't be written is logged, never dropped silently. Hosts tell it which accounts to serve and observe its events; they never write Agneta's records themselves.

## The router

`Router` is an actor. It answers `initialize` itself, checks the app's grant and the session policy, translates `session/new` for the engine, and maps session ids both ways, so apps never see engine ids and can't reach another app's sessions. Everything it doesn't need to inspect passes through unchanged as raw JSON, so new ACP or engine features don't break it.

- **Requests from the engine** (permission requests, file or terminal calls) go back to the owning app, after the policy checks in [APP_PROTOCOL.md](APP_PROTOCOL.md#permissions).
- **Notifications are delivered in order.** Each connection handles its notifications and responses one at a time, in arrival order, so streamed chunks never reorder and a turn's result never overtakes its last updates. Requests run concurrently, since a handler may wait on another connection.
- **Writes never block Agneta.** Each engine's stdin is written on a queue of its own, so an engine that stops reading can't hold up anything else.
- **Turns are queued** (8 at once, 3 per account, no more of an app's than the user's "at once" limit for it, 32 waiting). A turn waits only behind earlier turns that want the same room, so neither a busy account nor an app at its own limit holds up another.
- **Turns are limited** by the policy's time, model-call and cost limits, and by the spending limit the user set for the app (on API keys only), checked twice a second. The user's limits for an app (spending, at once, new tasks; [APP_PROTOCOL.md](APP_PROTOCOL.md#limits-the-user-sets)) are kept with its grant and counted per grant in hourly totals; every check that can refuse work is synchronous, made before the request's first wait and again after each one, and new tasks are counted before their engine starts, so a burst can't all pass.
- **Stopping** (Stop in the menu, `session/close`, an app disconnecting, Remove Access) cancels the turn and closes the session within 5 seconds, even when an engine is stuck or has stopped reading; the session ends whatever the engine answers.
- **An engine that exits on its own** is retired at once (connection closed, broker grant revoked, recorded as stopped), and its sessions end with `stoppedBy: "engine"`; the next session on that account starts a fresh engine.

### Media across the stack

The app owns file selection, local preparation and display. Both clients build ordered ACP content blocks, enforce the outgoing frame limit and expose delivery receipts and inline artwork. The [wire contract](APP_PROTOCOL.md#media-and-artwork) also works without either SDK.

`EngineCapabilities.images` supplies catalog information. `EngineSupervisor` records the actual engine handshake on each lease, including shared ones. Before admitting a turn, `PromptMedia` checks the original array, enforces one budget and translates marked blocks to labelled text and images. The router merges the resulting receipt into the reply alongside usage and typed results. The engine adapter exposes tool artwork in standard ACP updates on both live and replay paths. The trace masker omits recognized binary payloads, including on refused requests.

No media server, temporary upload folder or new sandbox right is needed. A file written by an agent remains inside the agreed workspace. An app can display a file it controls or use an app tool to return inline bytes.

## Engines and processes

The `EngineSupervisor` starts engines on demand and never replays work.

- **Dedicated engines.** A session with built-in tools, every OpenCode, Claude Code and Codex session, and a Claude plan on Goose get an engine process of their own. Its home is `Engines/<account>-<id>` in Agneta's data folder, and it lives as long as the task's history, since `session/load` needs the conversation kept there.
- **Shared engines.** App-only sessions on Goose share one engine per account and engine, in the account's home. Concurrent starts of the same engine are merged into one.
- **The environment is explicit.** Nothing is inherited from Agneta or the user's shell: a private `HOME` and `TMPDIR`, a minimal `PATH` (under developer access, the user's toolchains and the app's cache variables), the provider's settings, and nothing that would load the user's own configuration of that engine.
- **Every engine runs in its own process group** under `sandbox-exec`, and is stopped by its recorded group, never by name. Its stderr goes to `engine.log` in its home, kept under 1 MB.
- **A start has a deadline.** An engine that doesn't answer `initialize` within 60 s is stopped, and its task fails instead of waiting.
- **Crash recovery.** Every engine started is recorded with its pid and process start time. At the next launch, a recorded engine is stopped only if its pid, start time and group leadership all still match, so a reused pid is never touched. Tasks that were running become "Stopped when Agneta quit".

## Security model

Agneta's job is to let an app use the user's AI accounts without the app or the agent getting more than the user allowed. The layers:

### Pairing

An app must be paired before anything else. `agneta/pair` opens Agneta's approval window, where the user ticks the providers (accounts) the app may use. Its engines are all allowed unless the user narrows them under Engines…, so the window asks nothing technical by default. For an app with `workspace` tools, the user also chooses Developer access or Contained. An app may narrow the window to the provider kinds, engines and mode it asks for. Before pairing, an app may call `agneta/catalog` (each kind of provider, whether one is connected, the engines; never the user's accounts) and `agneta/setup` (Agneta's window for connecting a provider).

- **Who is asking.** Agneta finds the process that owns the client end of the established loopback connection to its port (both ends must match), and reads its code signature. It's **verified** only when signed with an Apple-issued certificate (Developer ID or App Store) and a team ID; ad hoc and self-signed code is valid but anyone could sign it with any identifier. It must also be the main program of an app bundle, and not a runtime that runs whatever script or page it's given (a signed `node`, python.org's Python.app, Electron.app while an Electron app is in development): those carry the same signature for every script, so they pair as apps Agneta can't verify. A verified app is shown by its signing identifier. A signature says which program runs, not what it was told to run: a released Electron app started with `ELECTRON_RUN_AS_NODE` or a debugger flag (unless its fuses turn those off) runs other code under its own signature, as any app that loads code it's given can.
- **When it can't verify,** the app is sent a six-digit code to show, and Agneta's window shows the same code. The user allows the app only if they match.
- **The scope.** The app says at pairing what it will need: the most built-in tools and the user's folders, and optionally the provider kinds, engines and sandbox mode it wants (`GrantScope`). The window shows it in plain words. The grant keeps it, plus a workspace of the app's own beside Agneta's data, and every session's policy must fit inside: no more tools, no folder outside, no more than the grant's sandbox mode. A session can't widen what the user saw.
- **The grant.** The app gets a 32-byte random token. Agneta stores only its SHA-256 hash, with the providers and engines it may use, the scope, its sandbox mode (contained for grants made before modes existed) and the signing identity, and saves it before the token goes out. Allow Once keeps nothing and ends with the connection. When a verified app reconnects, its code signature is checked again: the token alone isn't enough. Pairing again with Always Allow replaces the grant; an app Agneta can't verify gets a fresh one, with a new workspace and no earlier tasks. Remove Access revokes it and the app's Allow Once grants, stops their sessions and closes their open connections; nothing more runs on them. Narrowing an app's access in Settings narrows its Allow Once grants too, never widening them. Reset closes every app connection.
- **Browsers can't connect.** The WebSocket server refuses upgrades with an `Origin` header, and the diagnostics server refuses requests with one.

### Developer script grants (Agneta Dev)

Agneta Dev also grants a developer's own scripts access without the approval window (`agneta/scriptGrant`, `Router+ScriptGrants`); the released Agneta has no such path. The user's approval is listing a checkout in Settings → Developer, kept as a setting with its extra folders and whether its scripts get developer access.

What is checked, all from the kernel, none from what the request says about itself:
- the connection's single holder is the pid named, compared as an instance (pid and start time) before and after its facts are read and once its exit is watched;
- that process is **not sandboxed** (`sandbox_check(pid, NULL, SANDBOX_FILTER_NONE)`, looked up in libSystem). Seatbelt is inherited, so every process an Agneta task starts is refused: a task can never grant itself access, whatever folder it `cd`s into or whatever it says it runs;
- its working folder is inside the checkout, or it was started with an entry script inside it (`ProcessFacts`: `PROC_PIDVNODEPATHINFO` and `KERN_PROCARGS2`, real paths);
- it isn't a process whose grant the user revoked (kept as instances while they live), and holds fewer than 8 grants;
- every folder it asks for is inside the checkout or the folders listed with it (no toolchains: developer access reads those read-only already).

What isn't: anything about the program beyond that. Any unsandboxed process of the user's running from a listed checkout gets its access, as a terminal there has the developer's own: that's the point of listing it, and why the list is in Agneta Dev only. Two further walls keep tasks from getting there by another way: no engine or command can reach Agneta's own ports (`SandboxProfile.closedPorts`: every build's apps and diagnostics ports and this instance's, on every address, closed even under developer access's any-host TCP; another isolated instance's aren't covered), and what git would run in the repositories already in a session's folders is read-only (`GitGuard`: hooks, settings, `commondir`, worktrees' pointers, `.git` pinned), so a task can't leave git something to run as the user later. Its limits are in [APP_PROTOCOL.md](APP_PROTOCOL.md#sandbox).

Every script of a checkout shares one app grant (a stable id from its path), so its workspace, usage and tasks carry across processes; each process gets its own 32-byte token, held by hash in memory only and never saved, which ends when the process exits (a kqueue process watch), on Revoke, when the checkout is removed or changed, or after 24 hours. Its tasks are shown as the script's and its traces say which grant they ran under; the log has a line at each grant's start, refusal (at most 10 a minute) and end.

### The session policy

Each session's policy is parsed strictly: an unknown field, a malformed limit, or a folder that would reach somewhere protected is refused, never ignored ([APP_PROTOCOL.md](APP_PROTOCOL.md#agnetapolicy)). Paths are resolved through symlinks before checking. Protected places are the root and the home folder (and anything containing them), other apps' containers and group containers, Agneta's own data, `~/Library/LaunchAgents`, `~/Library/Keychains` and `~/.ssh`. A folder an app asks for at pairing (or later) may also not reach Agneta's working places: every app's workspace and build caches (the app's own workspace comes with its grant), Agneta's items in the temp folder (engines' temp folders, the tool broker's socket), or the temp folder whole.

### Sandbox profiles

macOS's Seatbelt (`sandbox-exec`) confines each engine. Profiles are generated per engine process (`Policy/SandboxProfile.swift`) and passed inline (`sandbox-exec -p`), never written to a file an engine could rewrite. Agneta's own folders (engine homes, scratch folders, build caches, app workspaces) are made real folders before each start and written into profiles literally, never resolved through a link a session planted (`OwnFolder`, `literalRoots`). Writable folders are pinned: a session may work inside them, but can't rename, remove or replace them. Why Seatbelt, how it's checked on each macOS version, and what replaces it if it goes: [CONTAINMENT.md](CONTAINMENT.md).

| | Engine profile | Tool profile (shell commands) |
| --- | --- | --- |
| Writes | Its home, plus the workspace and `writable` folders when the session has `workspace` tools | The workspace and `writable` folders with `workspace` tools; otherwise only a scratch folder |
| Reads | System locations, its home, the workspace and the policy's readable folders, its own program files (for Claude Code and Codex, the user's install); on a Claude or ChatGPT plan also `~/Library/Keychains`, where Claude Code and Codex keep their sign-ins; for an engine that runs Claude Code also `/Library/Application Support/ClaudeCode`, its managed settings on this Mac ([ENGINES.md](ENGINES.md#claude-code)) | System locations, the workspace and the policy's readable folders |
| `readOnly`, `denied` | Never written; never read or written | Same |
| Git | Never writes what the user's own git later runs outside any sandbox: in every repository the writable folders hold when the engine starts, at any depth (a bounded search, `GitGuard`), its config, hooks and `commondir`, its worktrees' and submodules' the same, and a worktree's `.git` file, and its `.git` can't be moved aside; a repository at the top of a writable folder is covered whatever the search found (`gitMetadata`); and a hook by name in any repository, a new one included. A session commits, branches, clones and makes repositories and worktrees as usual; changing an existing repository's own config (`git config`, `git remote add`), or removing or pruning one of its worktrees, is refused. Not covered yet: the config of a repository a session makes inside a writable folder, which the user's `git status` then reads, hook folders tracked in the tree, and repositories past the search's bounds ([APP_PROTOCOL.md](APP_PROTOCOL.md#sandbox)) | Same |
| Network out | TCP port 443 to any host (for the provider), the app's MCP ports on loopback, Agneta's tool broker socket, DNS. Any loopback port for a shared app-only engine and for OpenCode (its private server) | Only the policy's `toolPorts` and `toolSockets` on this Mac, and no name lookups. Each one held to the app when the session opens, before each command and while commands or background jobs run (`ToolReach`): a socket inside a granted folder or served by the app, a port served by the app |
| Listening | None (OpenCode: loopback only, for its private server) | None |
| Other processes and services | Can't signal processes outside its sandbox or read their state (though macOS lets it read their arguments and environment), send Apple Events, have LaunchServices open anything, run a program from a folder it can't read, or have WebKit or a background download connect for it | Same, and it reaches no system service but user and group lookups and logging: no Keychain, no preferences, no pasteboard, nothing that connects for it |

What each part of a task can reach, in one place:

| What runs | Confined by | Files | Network |
| --- | --- | --- | --- |
| The engine itself (talking to the model, its own bookkeeping) | Engine profile | As in the table above | HTTPS to any host; the app's MCP ports |
| Shell commands on every engine (Goose's and OpenCode's shells, Claude Code's Bash, Codex's through Agneta's MCP shell) | Tool profile, through the broker | The workspace (with `workspace` tools), or a scratch folder | None, beyond `toolPorts` and `toolSockets`: the app's own servers, and sockets in its granted folders |
| Other built-in tools of Claude Code and Codex (reading, editing, fetching), which run inside the engine | Engine profile, plus Agneta refusing their `fetch` while `network` is `none`, and edits unless tools are `workspace` | The engine's | The engine's, which is why fetches are refused |
| The app's own MCP tools | Not by Agneta: they run in the app, with the app's own permissions | The app's | The app's |

A socket or port reaches whatever serves it (Docker's socket starts containers that mount the home folder), so a contained session's `toolSockets` and `toolPorts` are held to the grant before any profile is written (`Policy/ToolReach.swift`, `GrantScope.reach`). A socket inside a folder the app was granted is allowed, as the approval window showed that folder; the profile names it as it was checked, so a link put in its place reaches nothing. Any other socket, and every port, must be served by the app, and who serves it is the kernel's answer: Agneta connects to it as a command would. A socket's listener comes with the connection's audit token (`LOCAL_PEERTOKEN`); a port's is whoever holds the far end of that connection (found by its two ports, on `127.0.0.1` and `::1`), or, when the server doesn't accept within about 170 ms or closes at once, whoever holds that family's listening socket for that address or its wildcard (the kernel's record of port and address, which within one family another user can't bind beside; across families anyone can, so an IPv6 listener never answers for `127.0.0.1`). Nothing answering, or an answer that can't be identified (root's servers can't be inspected), refuses it. A scan of the processes (`proc_listallpids`, each one's socket descriptors) only narrows: everything it finds bound there must be the app too. It never counts for the app, since the path a process bound with is its own string, which a change of folder or a link swapped in can point elsewhere (measured). For a verified grant the app is an Apple-anchored signature from its team, read through the audit token when there is one; otherwise the process holding the app's connection to Agneta, or one of its descendants (parents followed with `PROC_PIDTBSDINFO`). Processes are compared as instances (pid and start time, or the audit token). It runs only when a contained policy names such an endpoint (at most 16), with every endpoint probed at once on Agneta's own fixed pool of threads (`ToolReach.Pool`, 16), each given 3 s from when it starts, awaited off the router's actor, one check per app at a time (`beginReachCheck`): one app's silent servers or flood of sessions never hold up another app's check. What it found is kept with the session's policy, so a changed grant is checked again without connecting. The broker asks again before each command and, while a session's commands or background jobs run, about every second, trying an endpoint that found nothing or no answer once more after half a second (one another program answers fails at once). That costs about 11 ms and one connection per socket and two per port, every second, for each contained session with something running. An endpoint the app no longer serves refuses the command, stops the session's commands and jobs and stops the session (`agneta/sessionStopped`, `stoppedBy: "reach"`; [APP_PROTOCOL.md](APP_PROTOCOL.md#tool-ports-and-sockets)). The remaining gap after a server is replaced (about 1.5 s when the newcomer answers quickly, about 3.5 s when it's slow, longer under load) closes only with Agneta serving the socket itself and passing connections on: future work.

These are the contained profiles. Under developer access both are widened as a terminal is: the home folder readable apart from credentials and Agneta's data, the internet, every loopback port, the user's toolchains read-only, and the app's own build caches writable ([APP_PROTOCOL.md](APP_PROTOCOL.md#sandbox)). The tool profile still keeps the engine's sign-in out.

Two consequences to be clear about:
- **Seatbelt filters network by address and port, not by host name.** The engine needs HTTPS to reach its provider, so it can reach any HTTPS server. That's why a host allowlist for tools isn't offered: it couldn't be enforced the same way.
- **macOS won't nest a sandbox inside another.** That's why shell commands go through the tool broker rather than running inside the engine, and why Codex's own shell is off and its commands go through Agneta's MCP shell instead ([ENGINES.md](ENGINES.md#codex)).

### The tool broker

Every engine's commands reach it through `agneta-shell`: Goose's and OpenCode's shell, Claude Code's shell prefix (`CLAUDE_CODE_SHELL_PREFIX`), and for Codex an MCP server (`agneta-shell --mcp`) whose `shell` tool replaces its own. It forwards each command over a Unix socket (owner-only) to Agneta's tool broker, with a per-engine token read from a file only that engine reads (an environment can be read by other processes). The broker:
- refuses a command whose working directory is outside the session's workspace;
- runs it with `/bin/bash -c` under the session's tool profile, in its holder's process group, with `HOME` and `TMPDIR` set to the scratch folder (`HOME` and `USER` are the user's under developer access), the selected Xcode's own tools on `PATH` and `SDKROOT`, and the app's `toolEnvironment` last, so its values win;
- keeps what the command started in the background running, as in a terminal, in a process group led by a holder (`agneta-shell --hold`), and ends that group when the engine ends, its session is revoked, or Agneta quits (the holder ends it too if Agneta dies). A command that starts a session or group of its own leaves it, and can outlive its engine (a known limit);
- records the command, exit status, timing and output sizes in the task's trace.

Claude Code and Codex run their other tools themselves. For them Agneta checks every permission request against the policy before anything runs, and refuses modes that would stop the engine asking ([APP_PROTOCOL.md](APP_PROTOCOL.md#permissions)).

### Structured results

A session that declares [structured results](APP_PROTOCOL.md#structured-results) gets one more MCP server, Agneta's own, through which the model submits a value. Three layers, each with one job:

- **What a result is** (`Results/`, no I/O): the schema subset, compiled once when it's declared, refused whole when anything is outside it; the validator; and `ResultTurn`, a state machine that holds every rule about a turn's result (the first valid value wins, every call counts against the attempts, a turn that ended is final, one rule of precedence for the outcome), tested as tables.
- **The result server**: MCP over HTTP on loopback, one listener for all of Agneta, started the first time a session declares results (an Agneta whose apps never use them has nothing new listening) and stopped for good on reset. Each session has its own route and a 32-byte bearer, of which only the hash is kept; the bearer is masked in traces from before the engine starts. An unknown route and a wrong bearer answer alike. It keeps only its routes; every answer is the router's.
- **The router** (`Router+Results`): it registers the route before the engine starts (engines list a server's tools while the session is still opening), hands the engine the server beside the app's, notes on a prompt which tool to call, answers the tool's permission requests itself (it runs nothing; identified by the server the adapter vouches for, never by a title), tags its calls for the app, and puts the outcome in the reply. A session that declares nothing never reaches any of it.

What keeps it safe and bounded:

- **Checking runs off the router**, on a thread of its own with a large stack, since it recurses once per level of a value. A call counts as an attempt on the router's actor, is checked off it, and is recorded on it again against the same turn, so the first valid value still wins when calls arrive together, and a check that ends after its turn changes nothing.
- **Every bound is checked:** a value nested more than 64 levels is refused before anything walks it, checking is charged for its work (a check, a key, an item, a stretch of string, a pattern match) and stops at a budget, patterns have their own time and a runaway match is stopped, and a schema whose choices would multiply the work is refused when it's declared. Past a bound a value is reported invalid, never passed unchecked.
- **JSON is read at most 128 levels deep** anywhere in Agneta: decoding recurses per level, so a small message nested thousands deep would overflow a stack. A request that deep is answered with an error, and a reply that deep fails the request it answers, read from its top-level id without decoding the rest.
- **App server names that start like the result server's**, case, `-`, `_` and `.` aside (`agneta_result`, `agneta-result__x`, `Agneta.Result`), are refused, since some engine would take their tools for Agneta's: no app tool is allowed without asking or tagged as a result.
- **Sessions that declare results load the app's tools up front** (`appTools` `always`): Claude Code doesn't pass a tool's `anthropic/alwaysLoad` on from an HTTP server (measured on claude-agent-acp 0.107.2), so a deferred result tool would have to be searched for first.

Known limits, each bounded:

- **OpenCode's bearer is in its environment.** OpenCode takes MCP servers only from its configuration, so the route's bearer is in `OPENCODE_CONFIG_CONTENT` of that session's engine process. macOS shows a process's environment only to the same user, who can reach the engine's sign-ins anyway; the route ends with its session.
- **The result server has 64 connection slots for all sessions.** Any local process could hold them (loopback is reachable by every user of the Mac), delaying results, not forging them: each route needs its bearer: an idle connection is dropped after 2 s, an answer after 60 s.
- **A request is at most 1 MB** (`413` beyond), so a larger value can't be submitted.
- **An engine notification nested more than 128 levels is dropped** (no request to answer). The raw frame is still in the trace's `acp` records.
- **What the model reads** from the result tool is short, bounded and escaped: a value's own keys can't forge a line of Agneta's.

### Credentials

| Kind | Where it lives | Who refreshes it |
| --- | --- | --- |
| API keys | Agneta's Keychain items (service = the app's bundle identifier) | Nobody; passed to the engine in its environment, which other processes of the user's can read (a known limit) |
| ChatGPT plan on Codex | Codex's own entry in the login Keychain ("Codex Auth", keyed by the account's `CODEX_HOME`) | Codex |
| Claude plan | Claude Code's own login Keychain entry, keyed by the account's configuration folder | Claude Code, run by Agneta outside any sandbox before and while its engines run (an engine can't save a renewed login: [ENGINES.md](ENGINES.md)) |
| Diagnostics token | Agneta's Keychain items | The user, in Settings |

Each account's folder is used only by that account's engines. Claude Code's transcripts of other tasks are denied to each Claude Code engine ([ENGINES.md](ENGINES.md#claude-code)). Claude Code names a workspace's transcript folder with every non-alphanumeric character as `-`, so on a plan (one config for every task) a folder belongs to the first workspace that used it, in a record beside the config, and a workspace whose name maps to the same folder is refused. What Claude Code and Codex would act on outside any sandbox (Claude Code's settings files, hooks and skills; Codex's `.env`, `AGENTS.md`, hooks, skills, rules and prompts) is read-only to their engines. Before sign-in, status or sign-out runs either outside the sandbox, Agneta makes the account folder a real folder again and clears those files; Codex's are cleared before each start too.

## Providers, engines and access

Three things decide where a task runs, each kept in one place:

- **Which engines can serve which provider** is a fixed table, `ProviderEngines` (below, and [ENGINES.md](ENGINES.md)). A provider names no engine of its own; each kind has a default the user can change in Settings → Engines.
- **What this Mac can run** is the `EngineCatalog`: each engine's state (ready, downloading, downloadable, failed, unavailable and why) and the providers' defaults. Only the host knows where engines come from (the bundle, the user's Claude Code and Codex installs, downloads), so the menu bar app's `EngineLibrary` builds the catalog whenever any of that changes and hands the whole snapshot to the runtime; the router, the supervisor and every window read the same one. It builds it from one description per engine (`EngineSource.all`: how it gets onto this Mac, what it downloads, which of the user's programs it runs through), and also runs the downloads and checks each downloaded runtime's whole tree against its pin at launch, off the main thread.
- **What an app may use** is its grant: a list of providers and a list of engines (`all`, or some), independent of each other, and a sandbox mode.

What each engine can do (steer, fork, run its own tools) is its adapter's (`EngineCapabilities`); what an app sees of it is typed (`AccessReport`, `SessionCapabilities`). A fork is the engine's own `session/fork` where it has one (Claude Code, Codex, OpenCode: `forkSession`), in a fresh engine whose home starts, where the engine keeps conversations there, with a copy of just the conversation (`EngineSource.seed`, `forkSeed`, `HomeCopy`). The source's agent may be swapping things in its home as the copy is taken, so it's made by descriptor: each folder and file opened inside the folder already opened (`openat`, `O_NOFOLLOW`), checked with `fstat` and read from that descriptor; a database through SQLite's backup, run by `/usr/bin/sqlite3` under a profile that reads only the database's own folder, so a folder swapped for a link reaches nothing; a JSON Lines file to its last complete line, a JSON file read until it parses. The copy is removed again if the fork doesn't open. Claude Code's settings in an Anthropic key's home are cleared before every start and read-only to its engines, as on a plan. Goose exports and imports.

`Access` combines them: a task's provider must be in the grant, and its engine in the grant, supported by the provider, and in the catalog. The engine must also be able to provide the task's sandbox mode (`ProviderEngines.sandboxLevels`), decided with the grant's mode and the app's request in one place (`SandboxResolution`). The app picks both per task, from what `agneta/access` lists, and gets the provider's default engine when it names none. Every check (session/new, load, fork, initialize, the approval window, Settings) goes through it ([APP_PROTOCOL.md](APP_PROTOCOL.md#access)).

## Accounts and billing

| Account | Engines | Billing | Cost means |
| --- | --- | --- | --- |
| ChatGPT plan | Codex | `subscription` | `plan-equivalent`: what the calls would cost; the plan pays |
| Claude plan | Goose, Claude Code | `subscription` | `plan-equivalent` |
| OpenAI API key | Goose, OpenCode, Codex | `api-key` | `estimated`: the engine's price for each call |
| Anthropic API key | Goose, OpenCode, Claude Code | `api-key` | `estimated` |

A paused account starts nothing new: no session opens and no turn begins, queued ones included, while a turn already running finishes. When a provider's limit stops a turn, the menu marks the account with the reset time when the provider gave one. When an engine says the account isn't signed in, the menu asks the user to sign in again.

## Storage

Everything is in Agneta's Application Support folder, named by its bundle identifier:

| Path | What |
| --- | --- |
| `agneta.sqlite` | Accounts, grants (by token hash, with the limits the user set), each app's usage by hour, task history, turns, recorded engines, settings |
| `Accounts/<id>/` | Each account's engine home and sign-in |
| `Engines/<account>-<id>/` | Dedicated engines' homes |
| `Runtimes/` | Downloaded runtimes (OpenCode, `claude-agent-acp`, and in releases Codex's runtime), one version each: an earlier pin's goes once the new one is installed, and an install cut short at the next launch |
| `Traces/` | Task traces ([DIAGNOSTICS.md](DIAGNOSTICS.md)) |
| `Tokens/` | One owner-only file per running engine, holding its broker token |

Beside it, `… Workspaces/<grant>` holds each app's own workspace, and `… Workspaces/.build-caches/<grant>` each app's build caches under developer access. The caches go with the grant: at Remove Access, when pairing again replaces it, and when an Allow Once connection ends. The workspace stays: it may hold the app's work.

- **The database** is SQLite through GRDB. **Before 1.0 there's no compatibility promise.** The schema may change in place, and a database made with another schema is refused, untouched, so the user resets. Small forward migrations are added where they're cheap, as the sandbox modes did (grants made before them migrate as contained). Compatibility starts at 1.0.
- **Retention.** Task history, traces and engine homes are kept 30 days by default (or a week, 90 days, or none), pruned at launch and daily. Each app's usage by hour (what its tasks on API keys cost, tokens, turns and new tasks, for its limits) is kept 35 days whatever history keeps, so clearing history doesn't reset a limit; Remove Access deletes it.
- **Reset** deletes Agneta's Keychain items, data, caches and logs, the apps' workspaces and build caches, preferences and the login item. A marker file beside the data folder makes an interrupted reset resume at the next launch.
- **Isolated instances.** A build started with `AGNETA_HOME=<folder>` and `AGNETA_PORT=<port>` keeps its data, Keychain items (a service of its own, derived from the folder), logs and Reset inside that folder, so tests never touch the user's own Agneta or each other. The port is required, and it and the diagnostics port two above it must stay clear of the user's own Agneta (47321, 47323, 47331, 47333); otherwise the instance listens on nothing and says why.

## The app

A menu bar app (`LSUIElement`) with no Dock icon. AppKit runs the app and owns its windows. SwiftUI draws their content. Its own `NSStatusItem` and a borderless glass panel show the accounts, running tasks with Stop, and anything needing attention. Settings has panes for general settings, providers, engines (each kind of provider's default engine, and each engine's source, version, install and download), apps (each app's providers, its sandbox mode, its limits with its usage today, and under Advanced its engines), activity with task details, privacy and retention, advanced diagnostics, and about. Approval and sign-in open as their own windows. Reduce Motion and Reduce Transparency are respected, and every control is labelled for VoiceOver.

Release builds update themselves with Sparkle, from the latest published GitHub release; development builds never do ([RELEASING.md](RELEASING.md#3-updates-in-the-app-sparkle-2)).

Releases are built, signed with a Developer ID and notarized on GitHub ([RELEASING.md](RELEASING.md)); development builds are signed ad hoc.
