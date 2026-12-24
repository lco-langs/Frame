import Foundation
import enum Grammar.Grammar
import GrammarParsing
import Parsing
import Position

public extension Frame {
    struct SyntaxFailure: Error, Sendable, CustomStringConvertible {
        public let diagnostic: Diagnostic
        /// 1-based, when the source is known.
        public var line: Int?
        public var column: Int?

        public init(_ diagnostic: Diagnostic) { self.diagnostic = diagnostic }

        public var description: String {
            guard let line, let column else { return diagnostic.description }
            return "\(line):\(column): \(diagnostic.message)"
        }

        /// With the 1-based line and column of its start in `source`.
        public func located(in source: String) -> Self {
            guard let offset = diagnostic.utf8Range?.lowerBound.offset else { return self }
            var failure = self
            let before = source.utf8.prefix(offset)
            let lineStart = before.lastIndex(of: UInt8(ascii: "\n")).map { before.index(after: $0) } ?? before.startIndex
            failure.line = before.filter { $0 == UInt8(ascii: "\n") }.count + 1
            failure.column = String(decoding: before[lineStart...], as: UTF8.self).count + 1
            return failure
        }
    }

    static func tree(_ source: String, filePath: String? = nil) throws -> GrammarParser.Node {
        try native.get().parse(source, filePath: filePath)
    }

    static func parse(_ source: String, filePath: String? = nil) throws -> Document {
        try read(source) {
            let root = try tree(source, filePath: filePath)
            if let value = Adapter.statements(root).first(where: { $0.name == "value" }) {
                throw Adapter(source: source).failure("A value of its own; declare it with let", at: value)
            }
            return try Adapter(source: source).document(root).document
        }
    }

    /// The value at the end of `source`, after any `let`, `var` and `func`: plain data, with no
    /// references left. `context` holds names the program declares; loops may run over them.
    ///
    ///     try Frame.evaluate(#"let base = "~/libs"; [for name in names { "\(base)/\(name)" }]"#,
    ///                        with: [.init(constant: "names", .array([.string("Frame")]))])
    static func evaluate(
        _ source: String,
        filePath: String? = nil,
        with context: [Binding] = []
    ) throws -> Value {
        try read(source) {
            let root = try tree(source, filePath: filePath)
            if let imported = Adapter.statements(root).first(where: { $0.name == "import" }) {
                throw Adapter(source: source).failure("A script has no modules to import", at: imported)
            }
            let (document, value) = try Adapter(source: source).document(root, context: context)
            guard let value else { throw SyntaxFailure(Diagnostic("Missing a value at the end")) }
            return try document.including(context).evaluate(value)
        }
    }

    /// Failures of the grammar parser and the adapter, with their place in `source`.
    private static func read<Result>(_ source: String, _ body: () throws -> Result) throws -> Result {
        do {
            return try body()
        } catch GrammarParser.Failure.syntax(let diagnostic) {
            throw SyntaxFailure(diagnostic).located(in: source)
        } catch GrammarParser.Failure.lexical(let error) {
            let range = try? Position.TextMap(source: source).legacyRange(error.range)
            throw SyntaxFailure(Diagnostic(error.message, range: range, utf8Range: error.range)).located(in: source)
        } catch let failure as SyntaxFailure {
            throw failure.located(in: source)
        }
    }

    private static let native: Result<GrammarParser, any Error> = Result {
        try GrammarParser(language: language())
    }
}

private struct Adapter {
    let map: Position.TextMap
    init(source: String) { map = Position.TextMap(source: source) }

    /// The document, and the value after its declarations when `node` is a script.
    func document(
        _ node: GrammarParser.Node,
        context: [Frame.Binding] = []
    ) throws -> (document: Frame.Document, value: Frame.Value?) {
        var last: GrammarParser.Node?
        var imports: [Frame.Import] = []
        var bindings: [Draft] = []
        var functions: [FrameFunction] = []
        for child in Self.statements(node) {
            switch child.name {
            case "import":
                guard let module = child.children.first(where: { $0.field == "module" })?.text else {
                    throw failure("Missing module name", at: child)
                }
                guard !imports.contains(where: { $0.module == module }) else {
                    throw failure("'\(module)' is already imported", at: child)
                }
                imports.append(.init(module: module, range: try map.legacyRange(child.range)))
            case "binding":
                let binding = try self.binding(child)
                guard !bindings.contains(where: { $0.name == binding.name }),
                      !context.contains(where: { $0.name == binding.name }) else {
                    throw failure("'\(binding.name)' is already declared", at: child)
                }
                bindings.append(binding)
            case "function":
                let function = try self.function(child)
                guard !functions.contains(where: { $0.name == function.name }) else {
                    throw failure("'\(function.name)' is already declared", at: child)
                }
                functions.append(function)
            case "assignment":
                try assign(child, in: &bindings)
            case "value":
                last = child
            default:
                continue
            }
        }
        if let function = functions.first(where: { function in bindings.contains { $0.name == function.name } }) {
            throw failure("'\(function.name)' is already declared", at: function.node)
        }
        let expander = try FrameExpander(
            bindings: Dictionary(
                bindings.map { ($0.name, $0.value) } + context.map { ($0.name, .value($0.value)) },
                uniquingKeysWith: { own, _ in own }
            ),
            functions: functions,
            map: map
        )
        let document = Frame.Document(imports: imports, bindings: try bindings.map { draft in
            Frame.Binding(
                name: draft.name,
                mutability: draft.mutability,
                type: draft.type,
                value: try expander.value(of: draft.value),
                range: draft.range
            )
        })
        return (document, try last.map { try expander.value(ofUnchecked: self.value($0)) })
    }

    /// The document's parts in order; everything from the first assignment on is nested in `tail`.
    static func statements(_ node: GrammarParser.Node) -> [GrammarParser.Node] {
        node.children.flatMap { $0.name == "tail" ? statements($0) : [$0] }
    }

    /// The names of a `reference`.
    func path(_ node: GrammarParser.Node) -> [String] {
        node.children.compactMap(\.text).filter { $0 != "." }
    }

    /// A binding before its loops and function calls are expanded.
    struct Draft {
        let name: String
        let mutability: Frame.Binding.Mutability
        let type: Frame.Reference?
        var value: FrameExpression
        let range: PositionRange
    }

    func function(_ node: GrammarParser.Node) throws -> FrameFunction {
        guard let name = node.children.first(where: { $0.field == "name" })?.text else {
            throw failure("Missing function name", at: node)
        }
        let parameters = node.children.first { $0.name == "parameters" }.map(self.parameters) ?? []
        guard Set(parameters).count == parameters.count else {
            throw failure("Two parameters of '\(name)' have the same name", at: node)
        }
        let locals = try node.children.filter { $0.name == "local" }.map { local in
            guard let name = local.children.first(where: { $0.field == "name" })?.text,
                  let value = local.children.first(where: { $0.field == "value" }) else {
                throw failure("Incomplete declaration", at: local)
            }
            return FrameFunction.Local(name: name, value: try self.value(value), node: local)
        }
        let body = node.children.first { $0.name == "return" } ?? node
        guard let result = body.children.first(where: { $0.field == "value" }) else {
            throw failure("'\(name)' returns nothing", at: node)
        }
        return FrameFunction(name: name, parameters: parameters, locals: locals,
                             result: try self.value(result), node: node)
    }

    func parameters(_ node: GrammarParser.Node) -> [String] {
        node.children.flatMap { child in
            child.name == "parameters" ? parameters(child) : child.field == "parameter" ? [child.text ?? ""] : []
        }
    }

    func binding(_ node: GrammarParser.Node) throws -> Draft {
        guard let mutability = node.children.first(where: { $0.field == "mutability" }).flatMap(text),
              let name = node.children.first(where: { $0.field == "name" })?.text,
              let value = node.children.first(where: { $0.field == "value" }) else {
            throw failure("Incomplete declaration", at: node)
        }
        let type = try node.children.first(where: { $0.field == "type" }).map { type in
            try Frame.Reference(components: type.children.compactMap { $0.name == "identifier" ? $0.text : nil })
        }
        return Draft(
            name: name,
            mutability: mutability == "let" ? .constant : .variable,
            type: type,
            value: try self.value(value),
            range: try map.legacyRange(node.range)
        )
    }

    /// `name = value;` replaces a `var`; `name.a.b = value;` one field in it.
    func assign(_ node: GrammarParser.Node, in bindings: inout [Draft]) throws {
        guard let target = node.children.first(where: { $0.field == "target" }),
              let value = node.children.first(where: { $0.field == "value" }) else {
            throw failure("Incomplete assignment", at: node)
        }
        let path = self.path(target)
        guard let index = bindings.firstIndex(where: { $0.name == path.first }) else {
            throw failure("'\(path.first ?? "")' is not declared; declare it with var", at: node)
        }
        let binding = bindings[index]
        guard binding.mutability == .variable else {
            throw failure("'\(binding.name)' is a let constant", at: node)
        }
        bindings[index].value = try setting(
            binding.value,
            at: Array(path.dropFirst()),
            to: try self.value(value),
            range: try map.legacyRange(node.range),
            node: node
        )
    }

    func setting(
        _ value: FrameExpression,
        at path: [String],
        to new: FrameExpression,
        range: PositionRange,
        node: GrammarParser.Node
    ) throws -> FrameExpression {
        guard let name = path.first else { return new }
        guard case .object(var fields) = value else {
            throw failure("'\(name)' is not inside an object literal", at: node)
        }
        if let index = fields.firstIndex(where: { $0.name == name }) {
            fields[index] = FrameExpression.Field(
                name: name,
                value: try setting(fields[index].value, at: Array(path.dropFirst()), to: new, range: range, node: node),
                range: range
            )
        } else {
            fields.append(FrameExpression.Field(
                name: name,
                value: try setting(.object([]), at: Array(path.dropFirst()), to: new, range: range, node: node),
                range: range
            ))
        }
        return .object(fields)
    }

    func text(_ node: GrammarParser.Node) -> String? {
        node.text ?? node.children.first.flatMap(text)
    }

    func fields(in node: GrammarParser.Node) throws -> [FrameExpression.Field] {
        var fields: [FrameExpression.Field] = []
        for child in node.children {
            if child.name == "field" {
                guard let name = child.children.first(where: { $0.field == "name" })?.text,
                      let value = child.children.first(where: { $0.field == "value" }) else {
                    throw failure("Incomplete field", at: child)
                }
                guard !fields.contains(where: { $0.name == name }) else {
                    throw failure("Duplicate field '\(name)'", at: child)
                }
                fields.append(.init(name: name, value: try self.value(value), range: try map.legacyRange(child.range)))
            }
            if child.name == "fields" { fields.append(contentsOf: try self.fields(in: child)) }
        }
        return fields
    }

    func value(_ node: GrammarParser.Node) throws -> FrameExpression {
        switch node.name {
        case "value":
            guard let child = node.children.first else { throw failure("Missing Frame value", at: node) }
            return try value(child)
        case "quoted":
            guard let raw = node.text, raw.count >= 2 else { throw failure("Missing string literal", at: node) }
            return try string(String(raw.dropFirst().dropLast()), at: node)
        case "block_quoted":
            guard let raw = node.text, raw.count >= 6 else { throw failure("Missing block string", at: node) }
            return try string(try dedent(String(raw.dropFirst(3).dropLast(3)), at: node), at: node)
        case "number":
            guard let raw = node.text else { throw failure("Missing numeric literal", at: node) }
            if raw.contains(".") {
                guard let decimal = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")) else {
                    throw failure("Invalid decimal literal", at: node)
                }
                return .value(.decimal(decimal))
            }
            guard let integer = Int(raw) else { throw failure("Integer out of range", at: node) }
            return .value(.integer(integer))
        case "boolean":
            guard let raw = node.text else { throw failure("Missing boolean literal", at: node) }
            return .value(.boolean(raw == "true"))
        case "null":
            return .value(.null)
        case "reference":
            return .reference(try Frame.Reference(components: path(node)), node)
        case "member":
            guard let name = node.children.first(where: { $0.field == "name" })?.text else {
                throw failure("Missing member name", at: node)
            }
            return .value(.member(name))
        case "call":
            // `.name(value)` is the one-field object `.{ .name = value }`; `.name(a, b)` makes the
            // field an array, and `.name()` is the plain member `.name`.
            guard let name = node.children.first(where: { $0.field == "name" })?.text else {
                throw failure("Missing call name", at: node)
            }
            let arguments = try self.arguments(in: node)
            switch arguments.count {
            case 0: return .value(.member(name))
            case 1: return .object([.init(name: name, value: arguments[0], range: try map.legacyRange(node.range))])
            default: return .object([.init(name: name, value: .array(arguments.map { .value($0) }), range: try map.legacyRange(node.range))])
            }
        case "invocation":
            guard let name = node.children.first(where: { $0.field == "name" })?.text else {
                throw failure("Missing function name", at: node)
            }
            return .call(.init(function: name, arguments: try arguments(in: node), node: node))
        case "literal":
            return .object(try fields(in: node))
        case "array":
            guard let items = node.children.first(where: { $0.name == "array_items" }) else {
                return .array([])
            }
            return .array(try arrayItems(items))
        default:
            throw failure("Unexpected Frame node '\(node.name)'", at: node)
        }
    }

    func arrayItems(_ node: GrammarParser.Node) throws -> [FrameExpression.Element] {
        try node.children.flatMap { child -> [FrameExpression.Element] in
            switch child.name {
            case "value", "loop": [try element(child)]
            case "array_items": try arrayItems(child)
            default: []
            }
        }
    }

    func element(_ node: GrammarParser.Node) throws -> FrameExpression.Element {
        guard node.name == "loop" else { return .value(try value(node)) }
        guard let name = node.children.first(where: { $0.field == "name" })?.text,
              let sequence = node.children.first(where: { $0.field == "sequence" }),
              let body = node.children.first(where: { $0.field == "body" }) else {
            throw failure("Incomplete loop", at: node)
        }
        return .loop(.init(name: name, sequence: try value(sequence), body: try element(body), node: node))
    }

    /// The values between the parentheses of a call; `arguments` nests like every list.
    func arguments(in node: GrammarParser.Node) throws -> [FrameExpression] {
        try node.children.flatMap { child -> [FrameExpression] in
            switch child.name {
            case "value": [try value(child)]
            case "arguments": try arguments(in: child)
            default: []
            }
        }
    }

    /// The line after the opening `"""` starts the text; the closing `"""`
    /// on a line of its own sets the indentation every line drops.
    func dedent(_ body: String, at node: GrammarParser.Node) throws -> String {
        var lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count > 1 else { return body }
        if lines[0].allSatisfy(\.isWhitespace) { lines.removeFirst() }
        guard let indent = lines.last, indent.allSatisfy({ $0 == " " || $0 == "\t" }) else {
            return lines.joined(separator: "\n")
        }
        lines.removeLast()
        return try lines.map { line in
            if line.hasPrefix(indent) { return String(line.dropFirst(indent.count)) }
            guard line.allSatisfy(\.isWhitespace) else {
                throw failure("A block string line is indented less than its closing \"\"\"", at: node)
            }
            return ""
        }.joined(separator: "\n")
    }

    /// The text between the quotes, with escapes replaced; interpolated when it has a `\(path)`.
    func string(_ content: String, at node: GrammarParser.Node) throws -> FrameExpression {
        let scalars = Array(content.unicodeScalars)
        var segments: [Frame.Segment] = []
        var result = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            if scalars[index] != "\\" {
                result.append(scalars[index])
                index += 1
                continue
            }
            index += 1
            guard index < scalars.count else { throw failure("Incomplete string escape", at: node) }
            switch scalars[index] {
            case "n": result.append("\n")
            case "r": result.append("\r")
            case "t": result.append("\t")
            case "\"": result.append("\"")
            case "\\": result.append("\\")
            case "(":
                guard let end = scalars[index...].firstIndex(of: ")") else {
                    throw failure("Missing ')' after \\( in a string", at: node)
                }
                var path = String.UnicodeScalarView()
                path.append(contentsOf: scalars[(index + 1)..<end])
                let components = String(path).split(separator: ".", omittingEmptySubsequences: false).map(String.init)
                guard Frame.isIdentifier(components[0]), components.allSatisfy(Frame.isMemberName) else {
                    throw failure("'\(String(path))' cannot be interpolated; expected a name or a path such as client.dog", at: node)
                }
                if !result.isEmpty { segments.append(.text(String(result))) }
                segments.append(.reference(try Frame.Reference(components: components)))
                result = String.UnicodeScalarView()
                index = end
            case "u":
                guard index + 1 < scalars.count, scalars[index + 1] == "{" else {
                    throw failure("Expected '{' after unicode escape", at: node)
                }
                index += 2
                var digits = ""
                while index < scalars.count && scalars[index] != "}" {
                    digits.unicodeScalars.append(scalars[index])
                    index += 1
                }
                guard index < scalars.count, digits.count <= 8,
                      let number = UInt32(digits, radix: 16),
                      let unicode = Unicode.Scalar(number) else {
                    throw failure("Invalid unicode escape", at: node)
                }
                result.append(unicode)
            default: throw failure("Unsupported string escape", at: node)
            }
            index += 1
        }
        guard !segments.isEmpty else { return .value(.string(String(result))) }
        if !result.isEmpty { segments.append(.text(String(result))) }
        return .interpolated(segments, node)
    }

    func failure(_ message: String, at node: GrammarParser.Node) -> Frame.SyntaxFailure {
        Frame.SyntaxFailure(Diagnostic(message, range: try? map.legacyRange(node.range), utf8Range: node.range))
    }
}
