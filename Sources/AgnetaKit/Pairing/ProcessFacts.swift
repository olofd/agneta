// What the kernel says about a running process, for a developer script grant (ScriptGrants): its working folder, the
// arguments it was started with, and when it exits. Read from the kernel, never from anything the process sends.
import Darwin
import Foundation

public enum ProcessFacts {
    /// The process's current working folder, as the kernel records it; nil when it can't be read (gone, another user's).
    public static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return path.isEmpty ? nil : path
    }

    /// The arguments the process was started with (its program first), from `KERN_PROCARGS2`; nil when unreadable.
    public static func arguments(of pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let count = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        // argc, the executable's path, NUL padding, then argc NUL-terminated arguments (then the environment).
        var index = MemoryLayout<Int32>.size
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var arguments: [String] = []
        while arguments.count < count, index < size {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            arguments.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return arguments
    }

    /// Whether the process runs under a sandbox (Seatbelt), which its children inherit: every process an Agneta task
    /// starts is. nil when the kernel can't say. `sandbox_check(pid, NULL, SANDBOX_FILTER_NONE)` is non-zero for a
    /// sandboxed process; it's in libSystem, not in the SDK's headers, so it's looked up.
    public static func isSandboxed(_ pid: pid_t) -> Bool? {
        typealias Check = @convention(c) (pid_t, UnsafePointer<CChar>?, Int32) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "sandbox_check") else { return nil }
        let check = unsafeBitCast(symbol, to: Check.self)
        errno = 0
        let answer = check(pid, nil, 0)
        if answer < 0 || (answer == 0 && errno == ESRCH) { return nil }
        return answer != 0
    }

    /// The process as an instance: its pid with its start time, so a pid used again by another process is never taken
    /// for it.
    public static func instance(of pid: pid_t) -> ToolReach.Instance? { PeerIdentity.instance(of: pid) }

    /// Calls `exited` once when the process ends (at once if it already has). Returns what stops watching.
    public static func watchExit(_ pid: pid_t, _ exited: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let once = OnceFlag()
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        source.setEventHandler { if once.take() { exited() } }
        source.resume()
        // Gone before the source was made: kqueue never reports an exit it didn't see.
        if kill(pid, 0) != 0, errno == ESRCH, once.take() { exited() }
        return { source.cancel() }
    }
}
