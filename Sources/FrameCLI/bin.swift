import Foundation
import Frame

/// `frame json [--scope <file>]… <file>`: every binding of a Frame file as one
/// JSON object, references and `\(path)` resolved, `.member` values as strings.
/// For scripts that read Frame configuration without a Swift type for it.
/// `--scope` makes another file's bindings nameable; they are not printed.
@main
enum FrameCLI {
    static func main() {
        guard let invocation = Invocation(CommandLine.arguments.dropFirst()) else {
            FileHandle.standardError.write(Data("usage: frame json [--scope <file.frame>]... <file.frame>\n".utf8))
            exit(64)
        }
        // The file being read, for the error message.
        var path = invocation.file
        do {
            var context: [Frame.Binding] = []
            for scope in invocation.scopes {
                path = scope
                for binding in try parse(scope).bindings {
                    guard !context.contains(where: { $0.name == binding.name }) else {
                        throw Failure.declared_twice(binding.name)
                    }
                    context.append(binding)
                }
            }
            path = invocation.file
            let own = try parse(path)
            if let shared = own.bindings.first(where: { binding in context.contains { $0.name == binding.name } }) {
                throw Failure.declared_twice(shared.name)
            }
            let document = own.including(context)
            var object: [String: Any] = [:]
            for binding in own.bindings {
                object[binding.name] = try json(binding.value, in: document)
            }
            let data = try JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("\(path): \(error)\n".utf8))
            exit(65)
        }
    }

    struct Invocation {
        var scopes: [String] = []
        let file: String

        init?(_ arguments: ArraySlice<String>) {
            guard arguments.first == "json" else { return nil }
            var rest = arguments.dropFirst()
            while rest.first == "--scope" {
                guard let scope = rest.dropFirst().first else { return nil }
                scopes.append(scope)
                rest = rest.dropFirst(2)
            }
            guard rest.count == 1, let file = rest.first else { return nil }
            self.file = file
        }
    }

    enum Failure: Error, CustomStringConvertible {
        case declared_twice(String)

        var description: String {
            switch self {
            case .declared_twice(let name): "'\(name)' is also declared in another file in scope"
            }
        }
    }

    static func parse(_ path: String) throws -> Frame.Document {
        try Frame.parse(try FrameFiles.read(URL(fileURLWithPath: path)), filePath: path)
    }

    static func json(_ value: Frame.Value, in document: Frame.Document) throws -> Any {
        switch value {
        case .string(let string): return string
        case .interpolated(let segments): return try document.text(of: segments)
        case .integer(let integer): return integer
        case .decimal(let decimal): return NSDecimalNumber(decimal: decimal)
        case .boolean(let boolean): return boolean
        case .null: return NSNull()
        case .member(let name): return name
        case .reference(let reference): return try json(document.resolve(reference), in: document)
        case .array(let values): return try values.map { try json($0, in: document) }
        case .object(let fields):
            var object: [String: Any] = [:]
            for field in fields { object[field.name] = try json(field.value, in: document) }
            return object
        }
    }
}
