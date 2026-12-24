import enum Grammar.Grammar
import GrammarPrimitives

public enum Frame {
    /// A single grammar drives native recognition and Tree-sitter export.
    ///
    ///     import Agentic;
    ///     let scope: PathScope = .{ .path = "~/notes", .sessions = .all, };
    ///     let limit: Size = .gigabytes(2.5);
    ///     var settings: AgenticSettings = .{ .paths = .{ .ask = [scope] } };
    ///     settings.paths.deny = [];
    ///     let title = "Notes in \(scope.path)";
    ///     func folder(name) { .{ .path = "~/\(name)", .sessions = .all } }
    ///     let folders = [for name in ["work", "home"] { folder(name) }];
    ///
    /// Bindings, imports, functions and assignments around the shared value syntax (`ValueSyntax`).
    public static func language() throws -> Grammar.Language {
        let values = ValueSyntax.self
        return try Grammar.Language(
            name: "frame",
            start: Statements.document,
            terminals: values.terminals + values.keywords
                + ["import", "let", "var", "func", "return"].map { .keyword($0) },
            extras: values.extras,
            // Keywords lex whole only: `letter` is an identifier, not `let` + `ter`.
            word: values.identifier,
            highlights: values.highlights + [
                .symbol(.terminal(values.identifier.name), within: values.type.name, role: "type")
            ] + Grammar.Highlight.delimiters(":", ";")
        )
    }

    private enum Statements {
        typealias Rule = Grammar.Rule
        static let identifier = ValueSyntax.identifier
        static let value = ValueSyntax.value.field("value")

        /// A script (`Frame.evaluate`) ends with the value it makes; `Frame.parse` refuses one.
        static let document = Rule("document") {
            declaration.many()
            tail.optional()
        }

        static let declaration = Grammar.Either { importing; function; binding }

        /// From the first assignment on. An assignment and the last value both start with a name and
        /// the native parser does not go back into a repetition, so they are alternatives here.
        static let tail: Rule = .init("tail") {
            Grammar.Either {
                Grammar.Group { assignment; declaration.many(); tail.optional() }
                value
            }
        }

        /// Makes a registered module's types nameable.
        static let importing = Rule("import") {
            Grammar.Terminal.keyword("import")
            identifier.field("module", role: "namespace")
        }.terminated(by: ";")

        /// `let` is a constant; a `var` may be reassigned later.
        static let binding = Rule("binding") {
            Grammar.Either {
                Grammar.Terminal.keyword("let")
                Grammar.Terminal.keyword("var")
            }.field("mutability")
            identifier.field("name", role: "variable")
            Grammar.Group { ":"; ValueSyntax.type.field("type") }.optional()
            "="
            value
        }.terminated(by: ";")

        /// `func name(a, b) { value }`, or `{ let c = value; return value; }`.
        static let function = Rule("function") {
            Grammar.Terminal.keyword("func")
            identifier.field("name", role: "function")
            Grammar.parentheses { parameters.optional() }
            Grammar.braces {
                Grammar.Either {
                    Grammar.Group { local.many(); returning }
                    value
                }
            }
        }

        static let parameters = Grammar.List("parameters", of: identifier.field("parameter", role: "variable"))

        static let local = Rule("local") {
            Grammar.Terminal.keyword("let")
            identifier.field("name", role: "variable")
            "="
            value
        }.terminated(by: ";")

        static let returning = Rule("return") {
            Grammar.Terminal.keyword("return")
            value
        }.terminated(by: ";")

        /// Reassigns a `var`, or one field inside it.
        static let assignment = Rule("assignment") {
            Grammar.assignment(ValueSyntax.reference.field("target"), value)
        }.terminated(by: ";")
    }
}
