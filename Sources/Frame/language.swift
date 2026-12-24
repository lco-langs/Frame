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
    ///
    /// Bindings, imports and assignments around the shared value syntax (`ValueSyntax`).
    public static func language() throws -> Grammar.Language {
        let values = ValueSyntax.self
        return try Grammar.Language(
            name: "frame",
            start: Statements.document,
            terminals: values.terminals + [.keyword("import"), .keyword("let"), .keyword("var")],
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

        static let document = Rule("document") {
            Grammar.Either { importing; binding; assignment }.many()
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

        /// Reassigns a `var`, or one field inside it.
        static let assignment = Rule("assignment") {
            Grammar.assignment(ValueSyntax.reference.field("target"), value)
        }.terminated(by: ";")
    }
}
