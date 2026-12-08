// What a sandbox refused, from the kernel's own reports in macOS's unified log (subsystem
// com.apple.sandbox.reporting): the one place a refused file or connection shows up when an engine reports only its
// consequence. Measured: Codex, its own folder hidden by a session's denial, said only that it "can't reach
// chatgpt.com"; the reports named the folder. Read on demand (`agneta-diag denials`), never per turn: reading a few
// minutes of reports takes seconds, since the log holds every app's.
import Foundation

public enum SandboxDenials {
    public struct Denial: Equatable, Sendable {
        public var process: String
        public var pid: Int32
        public var operation: String
        /// The path or address refused, when the report names one.
        public var target: String?
        /// Reports of it, the kernel's duplicates included.
        public var count: Int
    }

    /// One report: "Sandbox: codex(53034) deny(1) network-outbound /private/var/run/syslog", or the kernel's
    /// "11 duplicate reports for Sandbox: …".
    public static func parse(_ message: String) -> Denial? {
        guard let start = message.range(of: "Sandbox: ") else { return nil }
        var count = 1
        let lead = message[..<start.lowerBound]
        if let range = lead.range(of: " duplicate report") {
            count = Int(lead[..<range.lowerBound].split(separator: " ").last ?? "") ?? 1
        }
        let rest = message[start.upperBound...]
        guard let open = rest.range(of: "("), let close = rest[open.upperBound...].range(of: ")"),
            let pid = Int32(rest[open.upperBound..<close.lowerBound])
        else { return nil }
        let words = rest[close.upperBound...].split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard words.count >= 2, words[0].hasPrefix("deny") else { return nil }
        return Denial(
            process: String(rest[..<open.lowerBound]), pid: pid, operation: String(words[1]),
            target: words.count > 2 ? String(words[2]) : nil, count: count)
    }

    /// The same denial reported many times counts once, with its reports added up; most reported first.
    public static func group(_ denials: [Denial]) -> [Denial] {
        var grouped: [Denial] = []
        for denial in denials {
            if let index = grouped.firstIndex(where: {
                $0.pid == denial.pid && $0.operation == denial.operation && $0.target == denial.target
            }) {
                grouped[index].count += denial.count
            } else {
                grouped.append(denial)
            }
        }
        return grouped.sorted { $0.count > $1.count }
    }

    /// The reports between two times, grouped. Runs `/usr/bin/log show`; nil when it can't.
    public static func read(from start: Date, to end: Date) -> [Denial]? {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/log")
        process.arguments = [
            "show", "--style", "ndjson", "--start", format.string(from: start), "--end", format.string(from: end),
            "--predicate", #"subsystem == "com.apple.sandbox.reporting" AND category == "violation""#
        ]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let messages = data.split(separator: UInt8(ascii: "\n")).compactMap { line in
            (try? JSONCoding.decode(Data(line)))?["eventMessage"]?.stringValue
        }
        return group(messages.compactMap(parse))
    }
}
