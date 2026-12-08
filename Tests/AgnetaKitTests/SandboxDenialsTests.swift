import Testing

@testable import AgnetaKit

/// The kernel's reports, as macOS 26 writes them: a denial with and without a target, and its duplicate count.
@Test func sandboxReportsAreReadAndGrouped() {
    let reports = [
        "Sandbox: codex(53034) deny(1) file-read-metadata /Users/someone/.codex/packages/standalone/releases/1.0.0/bin",
        "11 duplicate reports for Sandbox: codex(53034) deny(1) network-outbound",
        "Sandbox: codex(53034) deny(1) network-outbound",
        "Sandbox: codex(53034) deny(1) network-outbound /private/var/run/syslog",
        "Sandbox: my tool(7) deny(1) file-read-data /tmp/a b",
        "something else entirely"
    ]
    let parsed = reports.compactMap(SandboxDenials.parse)
    #expect(parsed.count == 5)
    #expect(
        parsed[0]
            == .init(
                process: "codex", pid: 53034, operation: "file-read-metadata",
                target: "/Users/someone/.codex/packages/standalone/releases/1.0.0/bin", count: 1))
    #expect(parsed[1] == .init(process: "codex", pid: 53034, operation: "network-outbound", target: nil, count: 11))
    #expect(parsed[4] == .init(process: "my tool", pid: 7, operation: "file-read-data", target: "/tmp/a b", count: 1))
    let grouped = SandboxDenials.group(parsed)
    #expect(grouped.first == .init(process: "codex", pid: 53034, operation: "network-outbound", target: nil, count: 12))
    #expect(grouped.count == 4)
}
