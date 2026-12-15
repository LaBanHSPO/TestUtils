import Darwin
import Foundation

/// Runs `/bin/sh -n <script>` (parse only, nothing executes) and returns the
/// exit status, or nil when processes cannot be spawned here. `Process` is not
/// in the iOS SDK, so this uses `posix_spawn`, which works on the Simulator
/// (it runs on the Mac host) and fails cleanly on a device.
enum ShellSyntaxChecker {
    static func check(_ script: String) -> Int32? {
        let shell = "/bin/sh"
        guard FileManager.default.isExecutableFile(atPath: shell) else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sh-check-\(UUID().uuidString).sh")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try Data(script.utf8).write(to: url)
        } catch {
            return nil
        }

        let arguments = [shell, "-n", url.path]
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        argv.append(nil)
        defer { argv.forEach { free($0) } }

        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, shell, nil, nil, argv, nil)
        guard spawned == 0 else { return nil }
        var status: Int32 = 0
        guard waitpid(pid, &status, 0) == pid else { return nil }
        // WIFEXITED / WEXITSTATUS are macros not imported into Swift.
        guard status & 0x7F == 0 else { return nil }
        return (status >> 8) & 0xFF
    }
}
