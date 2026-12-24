import Foundation
import Frame

/// A command to start as it is written: `.{ .in = "~/notes", .run = ["git", "status"] }`. The
/// arguments go to the program directly, never through a shell, so nothing in them needs quoting.
public struct ShellCommand: Sendable, Equatable {
    /// `nil` for the current directory. A leading `~` is the home directory.
    public let directory: String?
    /// The program, looked up in `PATH`, and its arguments. Never empty.
    public let arguments: [String]

    /// One command, or an array of them.
    public static func commands(in value: Frame.Value) throws -> [ShellCommand] {
        guard case .array(let values) = value else { return [try ShellCommand(value, at: "the command")] }
        return try values.enumerated().map { try ShellCommand($1, at: "command \($0 + 1)") }
    }

    init(_ value: Frame.Value, at place: String) throws {
        guard case .object(let fields) = value else {
            throw ShellFailure(#"\#(place) must be .{ .in = "directory", .run = ["program", "argument"] }"#)
        }
        if let unknown = fields.first(where: { !["in", "run"].contains($0.name) }) {
            throw ShellFailure("\(place): unknown field '\(unknown.name)'; expected .in and .run")
        }
        guard case .array(let words)? = fields.first(where: { $0.name == "run" })?.value, !words.isEmpty else {
            throw ShellFailure("\(place): .run must be an array, the program first")
        }
        arguments = try words.enumerated().map { index, word in
            guard let text = word.text else {
                throw ShellFailure("\(place): .run[\(index)] must be a string, member, number or boolean")
            }
            guard !text.contains("\0") else { throw ShellFailure("\(place): .run[\(index)] holds a null character") }
            return text
        }
        guard !arguments[0].isEmpty else { throw ShellFailure("\(place): the program has no name") }
        switch fields.first(where: { $0.name == "in" })?.value {
        case nil, .null?:
            directory = nil
        case .string(let path)? where !path.isEmpty && !path.contains("\0"):
            directory = path == "~" || path.hasPrefix("~/") ? NSHomeDirectory() + path.dropFirst() : path
        default:
            throw ShellFailure("\(place): .in must be a directory")
        }
    }

    /// As a line for a POSIX shell, quoted where needed.
    public var line: String {
        let command = arguments.map(Self.quoted).joined(separator: " ")
        return directory.map { "(cd \(Self.quoted($0)) && \(command))" } ?? command
    }

    private static func quoted(_ word: String) -> String {
        let plain = !word.isEmpty && word.utf8.allSatisfy {
            switch $0 {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"): true
            default: "_-./:,+@%".utf8.contains($0)
            }
        }
        return plain ? word : "'" + word.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }
}

public struct ShellFailure: Error, Sendable, Equatable, CustomStringConvertible {
    public let description: String
    init(_ description: String) { self.description = description }
}

public extension Frame.Value {
    /// The value as lines: the elements of an array, or one line for a single value.
    func lines() throws -> [String] {
        let values = if case .array(let values) = self { values } else { [self] }
        return try values.enumerated().map { index, value in
            guard let text = value.text else {
                throw ShellFailure("element \(index + 1) has no text; lines are strings, members, numbers or booleans")
            }
            guard !text.contains(where: \.isNewline) else {
                throw ShellFailure("element \(index + 1) spans several lines")
            }
            return text
        }
    }
}
