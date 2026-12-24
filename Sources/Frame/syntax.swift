import Foundation
import Position

public extension Frame {
    struct Reference: Hashable, Sendable, Codable {
        public let components: [String]

        public init(components: [String]) throws {
            guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty }) else {
                throw ResolutionFailure.invalid_reference
            }
            self.components = components
        }

        public var description: String { components.joined(separator: ".") }

        public init(from decoder: Decoder) throws {
            let parts = try decoder.singleValueContainer().decode([String].self)
            try self.init(components: parts)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(components)
        }
    }

    /// `.name = value` inside `.{ }`.
    struct Field: Sendable, Equatable {
        public let name: String
        public let value: Value
        public let range: PositionRange

        public init(name: String, value: Value, range: PositionRange) {
            self.name = name
            self.value = value
            self.range = range
        }
    }

    indirect enum Value: Sendable, Equatable {
        case string(String)
        /// A string with references in it, `"\(client.dog) waits"`; `Document.text(of:)` is its text.
        case interpolated([Segment])
        case integer(Int)
        case decimal(Decimal)
        case boolean(Bool)
        case null
        case object([Field])
        case array([Value])
        case reference(Reference)
        /// `.name`: a member of the expected type, e.g. an enum case.
        case member(String)

        /// As an interpolated string shows it; `nil` for what has no text of its own.
        public var text: String? {
            switch self {
            case .string(let text): text
            case .member(let name): name
            case .integer(let number): String(number)
            case .decimal(let number): number.description
            case .boolean(let flag): flag ? "true" : "false"
            case .null, .object, .array, .reference, .interpolated: nil
            }
        }
    }

    /// A part of an interpolated string.
    enum Segment: Sendable, Equatable {
        /// With escapes replaced.
        case text(String)
        /// `\(path)`
        case reference(Reference)
    }

    struct Import: Sendable, Equatable {
        public let module: String
        public let range: PositionRange
    }

    struct Binding: Sendable, Equatable {
        public enum Mutability: Sendable, Equatable { case constant, variable }

        public let name: String
        public let mutability: Mutability
        /// As written, e.g. `PathScope` or `agentic.PathScope`.
        public let type: Reference?
        /// After every reassignment of a `var`.
        public let value: Value
        public let range: PositionRange

        init(name: String, mutability: Mutability, type: Reference?, value: Value, range: PositionRange) {
            self.name = name
            self.mutability = mutability
            self.type = type
            self.value = value
            self.range = range
        }

        /// A `let` from a program instead of a source, e.g. for `Frame.evaluate`.
        public init(constant name: String, _ value: Value) {
            self.init(name: name, mutability: .constant, type: nil, value: value, range: .point(0))
        }
    }

    /// Loops and function calls are already replaced by the values they stand for.
    struct Document: Sendable, Equatable {
        public let imports: [Import]
        public let bindings: [Binding]

        public init(imports: [Import] = [], bindings: [Binding]) {
            self.imports = imports
            self.bindings = bindings
        }

        public func binding(named name: String) -> Binding? {
            bindings.first { $0.name == name }
        }

        /// This document with `context` in scope for references, as when several files form one
        /// configuration. A name this document declares itself keeps its own value.
        public func including(_ context: [Binding]) -> Document {
            let own = Set(bindings.map(\.name))
            return Document(imports: imports, bindings: bindings + context.filter { !own.contains($0.name) })
        }

        /// The value a qualified accessor names, never itself a reference or an interpolated
        /// string: those are followed.
        public func resolve(_ reference: Reference) throws -> Value {
            var visited: Set<Reference> = []
            return try resolve(reference, visited: &visited)
        }

        /// `value` itself, unless it is a reference or an interpolated string: then what it
        /// stands for. Values inside an object or array stay as written.
        public func resolve(_ value: Value) throws -> Value {
            var visited: Set<Reference> = []
            return try resolve(value, visited: &visited)
        }

        /// `value` with every reference and interpolated string in it, at any depth, replaced by
        /// what it stands for.
        public func evaluate(_ value: Value) throws -> Value {
            var visited: Set<Reference> = []
            return try evaluate(value, visited: &visited)
        }

        private func evaluate(_ value: Value, visited: inout Set<Reference>) throws -> Value {
            switch value {
            case .reference(let reference):
                // An object that holds a reference to itself has no end.
                guard visited.insert(reference).inserted else { throw ResolutionFailure.cycle(reference) }
                defer { visited.remove(reference) }
                return try evaluate(try resolve(reference), visited: &visited)
            case .interpolated:
                return try resolve(value)
            case .object(let fields):
                return .object(try fields.map {
                    Field(name: $0.name, value: try evaluate($0.value, visited: &visited), range: $0.range)
                })
            case .array(let values):
                return .array(try values.map { try evaluate($0, visited: &visited) })
            case .string, .integer, .decimal, .boolean, .null, .member:
                return value
            }
        }

        /// The text of an interpolated string. Every reference in it must name a string, member,
        /// number or boolean.
        public func text(of segments: [Segment]) throws -> String {
            var visited: Set<Reference> = []
            return try text(of: segments, visited: &visited)
        }

        private func text(of segments: [Segment], visited: inout Set<Reference>) throws -> String {
            var result = ""
            for segment in segments {
                switch segment {
                case .text(let text):
                    result += text
                case .reference(let reference):
                    guard let text = try resolve(reference, visited: &visited).text else {
                        throw ResolutionFailure.not_text(reference)
                    }
                    result += text
                }
            }
            return result
        }

        private func resolve(_ value: Value, visited: inout Set<Reference>) throws -> Value {
            switch value {
            case .reference(let reference): try resolve(reference, visited: &visited)
            case .interpolated(let segments): .string(try text(of: segments, visited: &visited))
            default: value
            }
        }

        private func resolve(_ reference: Reference, visited: inout Set<Reference>) throws -> Value {
            guard visited.insert(reference).inserted else { throw ResolutionFailure.cycle(reference) }
            defer { _ = visited.remove(reference) }
            guard let binding = binding(named: reference.components[0]) else {
                throw ResolutionFailure.missing(reference)
            }
            var resolved = binding.value
            for component in reference.components.dropFirst() {
                if case .reference(let nested) = resolved {
                    resolved = try resolve(nested, visited: &visited)
                }
                guard case .object(let fields) = resolved else {
                    throw ResolutionFailure.not_object(reference)
                }
                let matches = fields.filter { $0.name == component }
                guard let field = matches.first else { throw ResolutionFailure.missing(reference) }
                guard matches.count == 1 else { throw ResolutionFailure.ambiguous(reference) }
                resolved = field.value
            }
            return try resolve(resolved, visited: &visited)
        }
    }

    enum ResolutionFailure: Error, Sendable, Equatable {
        case invalid_reference
        case missing(Reference)
        case ambiguous(Reference)
        case not_object(Reference)
        /// Interpolated, but `null`, an object or an array.
        case not_text(Reference)
        case cycle(Reference)
    }
}

extension Frame.ResolutionFailure: CustomStringConvertible {
    public var description: String {
        func name(_ reference: Frame.Reference) -> String {
            reference.components.joined(separator: ".")
        }
        switch self {
        case .invalid_reference:
            return "invalid reference"
        case .missing(let reference):
            return "nothing named '\(name(reference))' is declared"
        case .ambiguous(let reference):
            return "'\(name(reference))' is ambiguous"
        case .not_object(let reference):
            return "'\(name(reference))' is not an object, so it has no fields"
        case .not_text(let reference):
            return "'\(name(reference))' has no text, so it cannot be interpolated"
        case .cycle(let reference):
            return "'\(name(reference))' refers to itself"
        }
    }
}
