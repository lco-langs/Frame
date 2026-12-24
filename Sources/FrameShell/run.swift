import Foundation

public extension ShellCommand {
    /// Runs the command with this process's input, output, environment and process group (so Ctrl-C
    /// reaches it) and waits for it. The exit status, or 128 and the signal that ended it.
    func run() throws -> Int32 {
        if let directory {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw ShellFailure("\(directory) is not a directory")
            }
        }
        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        #else
        var actions = posix_spawn_file_actions_t()
        #endif
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        if let directory {
            let status = posix_spawn_file_actions_addchdir_np(&actions, directory)
            guard status == 0 else { throw ShellFailure("\(directory): \(String(cString: strerror(status)))") }
        }

        var words: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        words.append(nil)
        defer { words.forEach { free($0) } }
        var process = pid_t()
        let status = posix_spawnp(&process, arguments[0], &actions, nil, words, environ)
        guard status == 0 else { throw ShellFailure("\(arguments[0]): \(String(cString: strerror(status)))") }

        var result: Int32 = 0
        while waitpid(process, &result, 0) == -1 {
            guard errno == EINTR else { throw ShellFailure("\(arguments[0]): \(String(cString: strerror(errno)))") }
        }
        let signal = result & 0x7f
        return signal == 0 ? (result >> 8) & 0xff : 128 + signal
    }
}
