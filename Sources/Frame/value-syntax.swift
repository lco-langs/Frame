import enum Grammar.Grammar
import GrammarPrimitives

public extension Frame {
    /// Frame's value syntax, for another `Grammar.Language` to embed: strings, block strings,
    /// numbers, booleans, `null`, object literals `.{ .name = value }`, members `.name`,
    /// calls `.name(value)`, arrays with loops, function calls `name(value)`, references and type
    /// paths, with Frame's identifiers, comments and whitespace.
    ///
    /// A host language refers to `value` (any value) and `type` (a type path) in its own rules, and
    /// starts its terminals (`terminals` and `keywords`) and extras with these. Its keywords win over `identifier`, as
    /// `Grammar.Terminal.keyword` does. `highlights` cover what `value` uses; the host highlights its
    /// own (Frame: `type`, `:` and `;`).
    enum ValueSyntax {
        typealias Rule = Grammar.Rule
        typealias List = Grammar.List
        typealias Either = Grammar.Either

        public static let identifier = Grammar.Terminal.identifier(allowing: "-")
        /// The sign is part of the number: Frame has no arithmetic.
        public static let number = Grammar.Terminal.number(signed: true)

        public static let terminals: [Grammar.Terminal] = [
            .quoted, .blockQuoted, number, identifier, .boolean, .null, .lineComment(), .blockComment
        ]

        /// The reserved words `value` uses. Apart from `terminals`, for a host that takes only those
        /// and has loops of its own.
        public static let keywords: [Grammar.Terminal] = [.keyword("for"), .keyword("in")]

        public static let extras: [any Grammar.Composable] = [
            Grammar.whitespace, Grammar.Terminal.lineComment(), Grammar.Terminal.blockComment
        ]

        // The types are written out because the rules refer to each other.

        public static let value: Grammar.Rule = .init("value") {
            Either {
                Grammar.Terminal.quoted
                Grammar.Terminal.blockQuoted
                number
                Grammar.Terminal.boolean
                Grammar.Terminal.null
                object
                array
                invocation
                reference
                call
                member
            }
        }

        public static let type = Grammar.Rule("type") { identifier.separated(by: ".") }

        public static let reference = Grammar.Rule("reference") {
            identifier
            Grammar.Group { "."; name }.many()
        }

        /// A name after a dot, where `for` and `in` mean nothing else.
        static let name = Either {
            identifier
            for keyword in keywords { keyword }
        }

        /// An object of the expected type: `.{ .name = value, }`.
        static let object: Rule = .init("literal") {
            "."
            Grammar.braces { fields.optional() }
        }

        static let fields: List = .init("fields", of: field)

        static let field: Rule = .init("field") {
            "."
            name.field("name", role: "property")
            "="
            value.field("value")
        }

        /// A member with arguments, e.g. `.gigabytes(2.5)`: shorthand for the one-field object
        /// `.{ .gigabytes = 2.5 }` (several arguments make the field an array).
        static let call: Rule = .init("call") {
            "."
            name.field("name", role: "function")
            Grammar.parentheses { arguments.optional() }
        }

        /// A function's value: `name(value, value)`.
        static let invocation: Rule = .init("invocation") {
            identifier.field("name", role: "function")
            Grammar.parentheses { arguments.optional() }
        }

        static let arguments: List = .init("arguments", of: value.field("argument"))

        /// A member of the expected type, e.g. `.review` or `.all`.
        static let member = Rule("member") {
            "."
            name.field("name", role: "constant")
        }

        static let array: Rule = .init("array") {
            Grammar.brackets { items.optional() }
        }

        static let items: List = .init("array_items", of: Either { loop; value }.field("element"))

        /// Its body's elements in the array, once for each element of `sequence`.
        static let loop: Rule = .init("loop") {
            Grammar.Terminal.keyword("for")
            identifier.field("name", role: "variable")
            Grammar.Terminal.keyword("in")
            value.field("sequence")
            Grammar.braces { Either { loop; value }.field("body") }
        }

        public static let highlights: [Grammar.Highlight] = [
            .symbol(.terminal(identifier.name), within: reference.name, role: "variable")
        ] + Grammar.Highlight.operators("=", ".")
            + Grammar.Highlight.enclosures(.braces, .brackets, .parentheses)
            + Grammar.Highlight.delimiters(",")
    }
}
