import Foundation
import Frame
import FrameShell

@main
enum FrameCLI {
    static let usage = #"""
        usage: frame '<source>' [<set>...]                print the value as JSON
               frame run [-n] [-k] '<source>' [<set>...]  run the commands it makes
               frame lines '<source>' [<set>...]          print one element per line
               frame json [--scope <file>]... <file>      print a file's bindings as JSON

        <source> is any number of let, var and func, then one value:

            frame run 'let libs = "~/libs";
                [for name in ["Frame", "Loa"] {
                    .{ .in = "\(libs)/\(name)", .run = ["sbm", "wipe", "all", "-y"] }
                }]'

        An argument ending in .frame is a file with the source: frame run wipe.frame

        A source may end with named sets; name the ones to take:

            .{ .web = [ ... ], .books = [ ... ] }         frame run wipe.frame web books

        A command is .{ .in = "directory", .run = ["program", "argument"] }; .in may be left out.
        It is started directly, without a shell: ~ works in .in, elsewhere write \(env.HOME).
        run stops at the first command that fails, and exits with its status.

          -n, --dry-run      print the commands instead of running them
          -k, --keep-going   run the others too when a command fails
          --lines <name>     the lines of standard input, as an array with this name
                             (with run, lines and '<source>')

        env.NAME is an environment variable. What follows -- is the array args:

            frame lines '[for name in args { "t_\(name)" }]' -- frame roots
        """#

    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        do {
            switch arguments.first {
            case "-h", "--help", "help": print(usage)
            case "json": try json(Array(arguments.dropFirst()))
            case "run": try run(Script(arguments.dropFirst(), running: true))
            case "lines":
                let script = try Script(arguments.dropFirst())
                for line in try script.value().selecting(script.sets).lines() { print(line) }
            default:
                let script = try Script(arguments[...])
                let value = try script.value()
                try write(json(script.sets.isEmpty ? value : value.selecting(script.sets)))
            }
        } catch let error as Usage {
            fail("\(error.problem.map { "frame: \($0)\n\n" } ?? "")\(usage)", 64)
        } catch {
            fail("frame: \(error)", 65)
        }
    }

    static func fail(_ message: String, _ status: Int32) -> Never {
        log(message)
        exit(status)
    }

    static func log(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    struct Usage: Error {
        var problem: String?
    }

    /// Source given as an argument, or in the file it names, with its options.
    struct Script {
        var dryRun = false
        var keepGoing = false
        var lines: String?
        let source: String
        var sets: [String] = []
        var arguments: [String] = []

        init(_ arguments: ArraySlice<String>, running: Bool = false) throws {
            var rest = arguments
            var source: String?
            while let argument = rest.popFirst() {
                switch argument {
                case "--":
                    self.arguments = Array(rest)
                    rest = []
                case "-n" where running, "--dry-run" where running: dryRun = true
                case "-k" where running, "--keep-going" where running: keepGoing = true
                case "--lines":
                    guard lines == nil, let name = rest.popFirst(), Frame.isIdentifier(name) else {
                        throw Usage(problem: "--lines takes one name")
                    }
                    lines = name
                case _ where argument.hasPrefix("-"): throw Usage(problem: "unknown option \(argument)")
                default:
                    if source == nil { source = argument } else { sets.append(argument) }
                }
            }
            guard let source else { throw Usage() }
            self.source = source
        }

        func value() throws -> Frame.Value {
            let variables = ProcessInfo.processInfo.environment.filter { Frame.isMemberName($0.key) }
            var context = [Frame.Binding(constant: "env", .object(variables.map {
                Frame.Field(name: $0.key, value: .string($0.value), range: .point(0))
            }))]
            context.append(.init(constant: "args", .array(arguments.map { .string($0) })))
            if let lines {
                guard lines != "env", lines != "args" else { throw Usage(problem: "--lines cannot be named \(lines)") }
                var values: [Frame.Value] = []
                while let line = readLine() { values.append(.string(line)) }
                context.append(.init(constant: lines, .array(values)))
            }
            guard source.hasSuffix(".frame") else { return try Frame.evaluate(source, with: context) }
            do {
                let text = try FrameFiles.read(URL(fileURLWithPath: source))
                return try Frame.evaluate(text, filePath: source, with: context)
            } catch {
                throw Failure(description: "\(source): \(error)")
            }
        }
    }

    static func run(_ script: Script) throws {
        let commands = try ShellCommand.commands(in: script.value().selecting(script.sets))
        guard !commands.isEmpty else { return log("frame: nothing to run") }
        if script.dryRun { return commands.forEach { print($0.line) } }
        var failures: [(line: String, status: Int32)] = []
        for (index, command) in commands.enumerated() {
            log("[\(index + 1)/\(commands.count)] \(command.line)")
            var status: Int32 = 127
            do { status = try command.run() } catch { log("frame: \(error)") }
            guard status != 0 else { continue }
            failures.append((command.line, status))
            guard script.keepGoing else { break }
        }
        guard let first = failures.first else { return }
        for failure in failures { log("frame: exit \(failure.status): \(failure.line)") }
        exit(first.status)
    }

    /// Every binding of a file as one JSON object, references and `\(path)` resolved, `.member`
    /// values as strings. `--scope` makes another file's bindings nameable; they are not printed.
    static func json(_ arguments: [String]) throws {
        var rest = arguments[...]
        var context: [Frame.Binding] = []
        while rest.first == "--scope" {
            rest = rest.dropFirst()
            guard let scope = rest.popFirst() else { throw Usage(problem: "--scope takes a file") }
            for binding in try parse(scope).bindings { try add(binding, from: scope, to: &context) }
        }
        guard rest.count == 1, let path = rest.first else { throw Usage(problem: "json takes one file") }
        let own = try parse(path)
        for binding in own.bindings where context.contains(where: { $0.name == binding.name }) {
            throw Failure(description: "\(path): '\(binding.name)' is also declared in another file in scope")
        }
        let document = own.including(context)
        var object: [String: Any] = [:]
        for binding in own.bindings {
            do {
                object[binding.name] = try json(document.evaluate(binding.value))
            } catch {
                throw Failure(description: "\(path): \(error)")
            }
        }
        try write(object)
    }

    struct Failure: Error, CustomStringConvertible { let description: String }

    static func add(_ binding: Frame.Binding, from path: String, to context: inout [Frame.Binding]) throws {
        guard !context.contains(where: { $0.name == binding.name }) else {
            throw Failure(description: "\(path): '\(binding.name)' is also declared in another file in scope")
        }
        context.append(binding)
    }

    static func parse(_ path: String) throws -> Frame.Document {
        do {
            return try Frame.parse(try FrameFiles.read(URL(fileURLWithPath: path)), filePath: path)
        } catch {
            throw Failure(description: "\(path): \(error)")
        }
    }

    static func write(_ object: Any) throws {
        let data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
        )
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    }

    /// An evaluated value.
    static func json(_ value: Frame.Value) -> Any {
        switch value {
        case .string(let string): string
        case .integer(let integer): integer
        case .decimal(let decimal): NSDecimalNumber(decimal: decimal)
        case .boolean(let boolean): boolean
        case .member(let name): name
        case .array(let values): values.map(json)
        case .object(let fields): Dictionary(fields.map { ($0.name, json($0.value)) }, uniquingKeysWith: { first, _ in first })
        case .null, .reference, .interpolated: NSNull()
        }
    }
}
