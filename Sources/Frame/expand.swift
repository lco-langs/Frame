import GrammarParsing
import Parsing
import Position

/// A value as written: may hold loops, function calls and names that only mean something inside a
/// function or loop. `FrameExpander` turns it into a `Frame.Value`.
indirect enum FrameExpression {
    struct Field {
        let name: String
        let value: FrameExpression
        let range: PositionRange
    }

    indirect enum Element {
        case value(FrameExpression)
        case loop(Loop)
    }

    /// `for name in sequence { body }`: the body's elements, once for each value in the sequence.
    struct Loop {
        let name: String
        let sequence: FrameExpression
        let body: Element
        let node: GrammarParser.Node
    }

    /// `name(arguments)`
    struct Call {
        let function: String
        let arguments: [FrameExpression]
        let node: GrammarParser.Node
    }

    /// A value without names in it.
    case value(Frame.Value)
    case reference(Frame.Reference, GrammarParser.Node)
    case interpolated([Frame.Segment], GrammarParser.Node)
    case object([Field])
    case array([Element])
    case call(Call)
}

/// `func name(parameters) { let local = …; return result; }`
struct FrameFunction {
    struct Local {
        let name: String
        let value: FrameExpression
        let node: GrammarParser.Node
    }

    let name: String
    let parameters: [String]
    let locals: [Local]
    let result: FrameExpression
    let node: GrammarParser.Node
}

/// Replaces every loop and function call by the values it stands for, so a `Frame.Document` holds
/// plain values. References to bindings stay references; only what a loop runs over is looked up.
final class FrameExpander {
    typealias Names = [String: Frame.Value]

    /// Loop passes and calls in one document. Only a mistake gets here.
    private static let limit = 100_000

    private let bindings: [String: FrameExpression]
    private let functions: [String: FrameFunction]
    private let map: Position.TextMap
    private var steps = 0
    private var locating: Set<Frame.Reference> = []
    private var expanding: Set<Frame.Reference> = []

    /// Checks every call, name and function first, also in functions nothing calls.
    init(bindings: [String: FrameExpression], functions: [FrameFunction], map: Position.TextMap) throws {
        self.bindings = bindings
        self.functions = Dictionary(uniqueKeysWithValues: functions.map { ($0.name, $0) })
        self.map = map
        for value in bindings.values { try validate(value, names: []) }
        var calls: [String: [String]] = [:]
        for function in functions {
            var called: [String] = []
            var names = Set(function.parameters)
            for local in function.locals {
                try validate(local.value, names: names, called: &called)
                try requireNew(local.name, names: names, at: local.node)
                names.insert(local.name)
            }
            try validate(function.result, names: names, called: &called)
            calls[function.name] = called
        }
        for function in functions { try requireFinite(function, calls: calls) }
    }

    func value(of expression: FrameExpression) throws -> Frame.Value {
        try expand(expression, names: [:])
    }

    /// A value that is not one of the bindings.
    func value(ofUnchecked expression: FrameExpression) throws -> Frame.Value {
        try validate(expression, names: [])
        return try value(of: expression)
    }

    // MARK: Checks

    private func validate(_ expression: FrameExpression, names: Set<String>) throws {
        var called: [String] = []
        try validate(expression, names: names, called: &called)
    }

    private func validate(_ expression: FrameExpression, names: Set<String>, called: inout [String]) throws {
        switch expression {
        case .value, .reference, .interpolated:
            return
        case .object(let fields):
            for field in fields { try validate(field.value, names: names, called: &called) }
        case .array(let elements):
            for element in elements { try validate(element, names: names, called: &called) }
        case .call(let call):
            guard let function = functions[call.function] else {
                throw failure("No function named '\(call.function)' in this file", at: call.node)
            }
            guard function.parameters.count == call.arguments.count else {
                let signature = "\(function.name)(\(function.parameters.joined(separator: ", ")))"
                throw failure("'\(signature)' takes \(function.parameters.count) arguments, found \(call.arguments.count)",
                              at: call.node)
            }
            called.append(call.function)
            for argument in call.arguments { try validate(argument, names: names, called: &called) }
        }
    }

    private func validate(_ element: FrameExpression.Element, names: Set<String>, called: inout [String]) throws {
        switch element {
        case .value(let value):
            try validate(value, names: names, called: &called)
        case .loop(let loop):
            try validate(loop.sequence, names: names, called: &called)
            try requireNew(loop.name, names: names, at: loop.node)
            try validate(loop.body, names: names.union([loop.name]), called: &called)
        }
    }

    private func requireNew(_ name: String, names: Set<String>, at node: GrammarParser.Node) throws {
        guard !names.contains(name), bindings[name] == nil, functions[name] == nil else {
            throw failure("'\(name)' is already declared", at: node)
        }
    }

    /// Without recursion every call ends.
    private func requireFinite(_ function: FrameFunction, calls: [String: [String]]) throws {
        var reached: Set<String> = []
        var next = calls[function.name] ?? []
        while let name = next.popLast() {
            guard name != function.name else {
                throw failure("'\(name)' calls itself; functions cannot recurse", at: function.node)
            }
            if reached.insert(name).inserted { next += calls[name] ?? [] }
        }
    }

    // MARK: Expansion

    private func expand(_ expression: FrameExpression, names: Names) throws -> Frame.Value {
        switch expression {
        case .value(let value):
            return value
        case .reference(let reference, let node):
            return try substitute(reference, names: names, at: node)
        case .interpolated(let segments, let node):
            return try interpolate(segments, names: names, at: node)
        case .object(let fields):
            return .object(try fields.map {
                Frame.Field(name: $0.name, value: try expand($0.value, names: names), range: $0.range)
            })
        case .array(let elements):
            return .array(try elements.flatMap { try expand($0, names: names) })
        case .call(let call):
            guard let function = functions[call.function] else {
                throw failure("No function named '\(call.function)' in this file", at: call.node)
            }
            try step(at: call.node)
            var scope: Names = [:]
            for (parameter, argument) in zip(function.parameters, call.arguments) {
                scope[parameter] = try expand(argument, names: names)
            }
            for local in function.locals { scope[local.name] = try expand(local.value, names: scope) }
            return try expand(function.result, names: scope)
        }
    }

    private func expand(_ element: FrameExpression.Element, names: Names) throws -> [Frame.Value] {
        switch element {
        case .value(let value):
            return [try expand(value, names: names)]
        case .loop(let loop):
            var scope = names
            return try sequence(of: loop, names: names).flatMap { value in
                try step(at: loop.node)
                scope[loop.name] = value
                return try expand(loop.body, names: scope)
            }
        }
    }

    private func sequence(of loop: FrameExpression.Loop, names: Names) throws -> [Frame.Value] {
        var value = try expand(loop.sequence, names: names)
        do {
            if case .reference(let reference) = value { value = try lookup(reference) }
        } catch let error as Frame.ResolutionFailure {
            throw failure("Cannot loop: \(error)", at: loop.node)
        }
        guard case .array(let values) = value else {
            throw failure("A loop runs over an array", at: loop.node)
        }
        return values
    }

    /// `reference`, or what it names when it starts with a parameter, local or loop name.
    private func substitute(
        _ reference: Frame.Reference,
        names: Names,
        at node: GrammarParser.Node
    ) throws -> Frame.Value {
        guard var value = names[reference.components[0]] else { return .reference(reference) }
        let path = reference.components.dropFirst()
        for (index, component) in zip(path.indices, path) {
            switch value {
            case .object(let fields):
                guard let field = fields.first(where: { $0.name == component }) else {
                    throw failure("'\(reference.description)': no field '\(component)'", at: node)
                }
                value = field.value
            case .reference(let outer):
                return .reference(try Frame.Reference(components: outer.components + path[index...]))
            default:
                throw failure("\(Frame.ResolutionFailure.not_object(reference))", at: node)
            }
        }
        return value
    }

    private func interpolate(
        _ segments: [Frame.Segment],
        names: Names,
        at node: GrammarParser.Node
    ) throws -> Frame.Value {
        var result: [Frame.Segment] = []
        func append(_ segment: Frame.Segment) {
            if case .text(let text) = segment, case .text(let before)? = result.last {
                result[result.count - 1] = .text(before + text)
            } else {
                result.append(segment)
            }
        }
        for segment in segments {
            guard case .reference(let reference) = segment else {
                append(segment)
                continue
            }
            switch try substitute(reference, names: names, at: node) {
            case .reference(let outer): append(.reference(outer))
            case .interpolated(let inner): inner.forEach(append)
            case let value:
                guard let text = value.text else {
                    throw failure("\(Frame.ResolutionFailure.not_text(reference))", at: node)
                }
                append(.text(text))
            }
        }
        switch result.first {
        case nil: return .string("")
        case .text(let text) where result.count == 1: return .string(text)
        default: return .interpolated(result)
        }
    }

    // MARK: Bindings a loop runs over

    private func lookup(_ reference: Frame.Reference) throws -> Frame.Value {
        guard expanding.insert(reference).inserted else { throw Frame.ResolutionFailure.cycle(reference) }
        defer { expanding.remove(reference) }
        return try expand(try locate(reference), names: [:])
    }

    /// What `reference` names, expanding no more of its binding than the path needs: a field may loop
    /// over the field beside it.
    private func locate(_ reference: Frame.Reference) throws -> FrameExpression {
        guard locating.insert(reference).inserted else { throw Frame.ResolutionFailure.cycle(reference) }
        defer { locating.remove(reference) }
        guard let binding = bindings[reference.components[0]] else {
            throw Frame.ResolutionFailure.missing(reference)
        }
        var located = try followed(binding)
        for component in reference.components.dropFirst() {
            switch located {
            case .object(let fields):
                guard let field = fields.first(where: { $0.name == component }) else {
                    throw Frame.ResolutionFailure.missing(reference)
                }
                located = try followed(field.value)
            case .value(.object(let fields)):
                guard let field = fields.first(where: { $0.name == component }) else {
                    throw Frame.ResolutionFailure.missing(reference)
                }
                located = try followed(.value(field.value))
            default:
                throw Frame.ResolutionFailure.not_object(reference)
            }
        }
        return located
    }

    private func followed(_ expression: FrameExpression) throws -> FrameExpression {
        switch expression {
        case .reference(let reference, _), .value(.reference(let reference)):
            return try locate(reference)
        case .call:
            return try followed(.value(try expand(expression, names: [:])))
        default:
            return expression
        }
    }

    // MARK: Failures

    private func step(at node: GrammarParser.Node) throws {
        steps += 1
        guard steps <= Self.limit else {
            throw failure("More than \(Self.limit) loop passes and function calls in one file", at: node)
        }
    }

    private func failure(_ message: String, at node: GrammarParser.Node) -> Frame.SyntaxFailure {
        Frame.SyntaxFailure(Diagnostic(message, range: try? map.legacyRange(node.range), utf8Range: node.range))
    }
}
