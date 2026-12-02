// A task's details from its trace (Settings → Activity → Details): turns, tools,
// model calls and Agneta's decisions, and Export Diagnostics for a bug report,
// with or without prompts and tool content.
import AgnetaKit
import AppKit
import SwiftUI

struct TaskDetailsView: View {
    var model: AppModel
    var task: String
    var title: String
    @State private var summary: TraceSummary?

    /// The account by its kind, as the approval window names providers: "Claude plan", "OpenAI API key"; a label the
    /// user chose (or a second account's "Claude 2") is kept, with the kind after it.
    static func provider(_ summary: TraceSummary) -> String {
        guard let kind = summary.kind.flatMap(AccountKind.init(rawValue:)) else { return summary.account ?? "Unknown" }
        // "Claude" and "OpenAI API" are the names Agneta gives a first account of a kind.
        guard let label = summary.account, ![kind.provider, "\(kind.provider) API", kind.offerName].contains(label)
        else { return kind.offerName }
        return "\(label) (\(kind.offerName))"
    }

    /// The policy's tools (as the trace records them: a case name), as the approval window words them.
    static func tools(_ raw: String, app: String?) -> String {
        switch raw {
        case "app-only", "appOnly": "Only \(app ?? "the app")'s own tools"
        case "read": "Read files"
        case "workspace": "Read, change and run commands"
        default: raw
        }
    }

    /// What the task's commands could reach. Under developer access that's the internet whatever the app's policy
    /// asked (APP_PROTOCOL.md); contained, it's the policy's hosts (`allow(["host"])`) or nothing. Nil when the
    /// task ran no commands (the app's own tools only) or the trace predates the mode.
    static func access(_ summary: TraceSummary) -> String? {
        guard let sandbox = summary.sandbox, summary.tools != "appOnly", summary.tools != "app-only" else { return nil }
        if sandbox == "developer" { return "Developer access: the internet and your home folder" }
        let hosts = (summary.network ?? "none").replacing("allow([", with: "").replacing("])", with: "").replacing(
            "\"", with: "")
        return hosts.isEmpty || hosts == "none" ? "Contained, no internet" : "Contained, internet: \(hosts)"
    }

    var body: some View {
        Form {
            if let summary {
                Section {
                    LabeledContent("App", value: summary.app ?? "Unknown")
                    LabeledContent("Provider", value: Self.provider(summary))
                    if let tools = summary.tools { LabeledContent("Tools", value: Self.tools(tools, app: summary.app)) }
                    if let access = Self.access(summary) { LabeledContent("Access", value: access) }
                    if let cost = summary.cost {
                        LabeledContent(
                            "Cost",
                            value: CostText.describe(cost, plan: summary.billing == "subscription"))
                    }
                }
                Section("Turns") {
                    if summary.turns.isEmpty { Text("No turns yet.").foregroundStyle(.secondary) }
                    ForEach(summary.turns, id: \.n) { turn in
                        LabeledContent {
                            Text(
                                "\(Self.seconds(turn.ms)) · \(turn.modelCalls) model \(turn.modelCalls == 1 ? "call" : "calls") · \(turn.input + turn.output) tokens"
                            )
                            .monospacedDigit()
                        } label: {
                            Text("Turn \(turn.n)")
                                + Text(turn.stopReason == "end_turn" ? "" : "  \(Self.reason(turn.stopReason))")
                                .foregroundStyle(Palette.attention)
                        }
                        .help(turn.error ?? "First reply after \(Self.seconds(turn.msToFirstToken))")
                    }
                }
                Section("Tools") {
                    if summary.toolStats.isEmpty { Text("No tools used.").foregroundStyle(.secondary) }
                    ForEach(summary.toolStats, id: \.name) { tool in
                        LabeledContent(tool.name) {
                            Text(
                                "\(tool.calls)×\(tool.errors > 0 ? " · \(tool.errors) failed" : "") · \(Self.seconds(tool.totalMs))"
                            ).monospacedDigit()
                        }
                    }
                }
                Section("Model") {
                    LabeledContent(
                        "Calls",
                        value:
                            "\(summary.modelCalls)\(summary.compactions > 0 ? " · \(summary.compactions) compactions" : "")"
                    )
                    LabeledContent(
                        "Tokens", value: "\(summary.input) in · \(summary.output) out · \(summary.cacheRead) from cache"
                    )
                }
                Section("Agneta") {
                    LabeledContent(
                        "Shell commands",
                        value:
                            "\(summary.shellCommands)\(summary.shellFailures > 0 ? " · \(summary.shellFailures) failed" : "")\(summary.shellRefused > 0 ? " · \(summary.shellRefused) refused" : "")"
                    )
                    LabeledContent(
                        "Permissions",
                        value: summary.permissions.isEmpty
                            ? "None asked"
                            : summary.permissions.sorted { $0.key < $1.key }.map {
                                "\(Self.decision($0.key)) \($0.value)"
                            }.joined(separator: ", "))
                    ForEach(Array(summary.lifecycle.enumerated()), id: \.offset) { _, record in
                        if let line = Self.lifecycle(record) {
                            Text(line).font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                Text("This task has no diagnostics. Its trace was removed with its history.").foregroundStyle(
                    .secondary)
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.traceFile(task)]) }
                Spacer()
                Button("Export Diagnostics…") { model.exportDiagnostics(task, title: title) }.glassButton(
                    prominent: true)
            }
            .disabled(summary == nil)
            .padding(14)
            .background(.bar)
        }
        .frame(minWidth: 460, minHeight: 420)
        .task {
            // Traces can be large: read and add up off the main thread.
            let folder = model.store.tracesFolder, task = task
            summary = await Task.detached {
                Traces(folder: folder).records(task: task).map { TraceSummary(records: $0) }
            }.value
        }
    }

    static func seconds(_ ms: Double?) -> String {
        guard let ms else { return "–" }
        if ms < 1000 { return "\(Int(ms)) ms" }
        if ms < 60_000 { return String(format: "%.1f s", ms / 1000) }
        let seconds = Int((ms / 1000).rounded())
        return seconds % 60 == 0 ? "\(seconds / 60) min" : "\(seconds / 60) min \(seconds % 60) s"
    }

    static func reason(_ stopReason: String) -> String {
        switch stopReason {
        case "cancelled": "stopped"
        case "error": "didn't finish"
        case "max_turn_requests": "turn limit"
        default: stopReason
        }
    }

    static func decision(_ value: String) -> String {
        switch value {
        case "asked-app": "asked the app"
        case "allowed-by-policy": "allowed by its rules"
        case "refused-by-policy": "refused by its rules"
        default: value
        }
    }

    static func lifecycle(_ record: JSONValue) -> String? {
        switch record["event"]?.stringValue {
        // What's unknown is left out, never shown as "?".
        case "stop":
            (record["by"]?.stringValue.map { "Stopped by \($0)" } ?? "Stopped")
                + (record["reason"]?.stringValue.map { " (\($0))" } ?? "")
        case "limit": record["limit"]?.stringValue.map { "Stopped at its \($0) limit" } ?? "Stopped at a limit"
        case "queued": "Waited for room"
        case "resumed": "Resumed"
        case "forked": "Started as a copy of an earlier task"
        case "steer": record["delivery"]?.stringValue.map { "Steered (\($0))" } ?? "Steered"
        case "engine-exit": "The AI tool running the task stopped unexpectedly"
        case "dropped", "trace-truncated": "Some detail was left out to keep the trace small"
        default: nil
        }
    }
}

extension AppModel {
    func traceFile(_ task: String) -> URL { store.tracesFolder.appending(path: "\(task).jsonl") }

    /// Asks where to save, with a choice to leave out content, names and paths (on by default). The trace (up to
    /// 1 GB) is copied off the main thread, record by record.
    func exportDiagnostics(_ task: String, title: String) {
        let trace = traceFile(task)
        guard FileManager.default.fileExists(atPath: trace.path(percentEncoded: false)) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Agneta diagnostics – \(title).jsonl"
        let redact = NSButton(checkboxWithTitle: "Leave out content, names and paths", target: nil, action: nil)
        redact.state = .on
        panel.accessoryView = redact
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let redactContent = redact.state == .on, log = log
        _Concurrency.Task {
            let failure = await _Concurrency.Task.detached(priority: .userInitiated) { () -> String? in
                do {
                    try TraceExport.write(trace: trace, to: url, redactContent: redactContent)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            guard let failure else { return }
            log.error("export-failed", ["task": .string(task), "reason": .string(failure)])
            let alert = NSAlert()
            alert.messageText = "Agneta couldn't export the diagnostics"
            alert.informativeText = failure
            alert.runInFront()
        }
    }
}
