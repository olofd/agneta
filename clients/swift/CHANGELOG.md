# Changelog

## 0.1.0 (unreleased)

- Added ordered media blocks, local speech and movie preparation, session capabilities, indexed delivery and error details, and artwork thumbnails for messages, tool results and chosen files.
- `pair` and `requestAccess(scope:)` wait as long as Agneta says the user is still busy with them (`agneta/pairingWait`, sent while the user connects a provider from the approval window), plus ten seconds, instead of giving up at `timeouts.pair`.
- `SessionEnd.stopped` and the turn's `.stopped` event carry `limit` (`agneta/sessionStopped`'s: which limit, its value, who set it) when a limit stopped the session.
- `cancel()` on a session that has ended does nothing, as in the TypeScript client, instead of throwing: a Stop button may race the session's end.
- `traceRecords(_:)` on a task still running ends at its newest record (read again from its last `seq` for more); it threw "Trace pagination did not advance" there.
- `waitForAgneta(timeout:)` stays `.connecting` while it tries again, once a second after the first 5 s, instead of flipping between `.connecting` and `.disconnected` with every attempt.
- `PolicyLimits.maxOutputTokens`: the model's output within one prompt, over all its calls; past it the turn stops as `max_tokens`. Needs Agneta 0.10.0.
- `requestAccess(scope:)` (`agneta/requestAccess`): a paired app asks for more (a provider, an engine, workspace tools, folders, developer access); the user approves in Agneta, and the grant changes in place, with the same token. Returns `RequestAccessResult` (`changed`, `access`, `unmet`); a no throws `.notAllowed`.

The first Swift client: native Foundation WebSockets, pairing and Keychain token storage, access/catalog discovery, guided installation/opening, optional quiet reconnection, sessions and replay, turns with independent replayable streams, policies and MCP registrations, permissions, settings, traces and typed structured results. Raw JSON-RPC remains available, including unknown ACP updates.

Swift 6 and macOS 14 or later, no third-party library dependencies. Both the repository's root package product and a standalone local package are provided. Unit tests, native WebSocket interoperability and real-host integration cover lifecycle, cancellation, streaming and failure paths.

Hardening from a second audit:

- Outbound frames share an ordered writer, and immediate cancel, steer and close wait until their prompt is queued. Expired queued calls are never transmitted later; a stuck writer ends the connection.
- Closing from connected callbacks fails the operation. Late updates outside session opening cannot fill replay buffers. Reconnect and download/open progress stay consistent with the client lifecycle.
- Both clients execute shared structured-result conformance cases. Swift failure values and issue paths are unwrapped, accepted values survive engine errors with decoding diagnostics, and malformed reports fail explicitly.
- One-shot cleanup preserves the answer or original error and disconnects if closing the temporary session fails.
