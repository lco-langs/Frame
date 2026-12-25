import Errors
import Foundation
import Frame
import FrameShell
import enum Grammar.Grammar
import GrammarParsing
import GrammarTreeSitter
import Position
import Primitives
import TestFlows

enum FrameTestSuite {
    static let suite = TestSuite("frame", title: "Frame language integration") {
        Test("bindings, object literals, members, arrays and references keep types and ranges") {
            let source = """
                // let is constant; var may be reassigned.
                let runtime = "AgenticRuntime";
                var workflow = .{
                    .package = runtime,
                    .enabled = true,
                    .skipped = null,
                    .retry = -2,
                    .timeout = 1.25,
                    .mode = .review,
                    .stages = [.{ .id = "runtime" }, .{ .id = "host", },],
                    .label = "é\\nnext",
                };
                """
            let document = try Frame.parse(source, filePath: "/repo/workflows.frame")
            try Expect.equal(document.bindings.map(\.name), ["runtime", "workflow"], "binding order")
            try Expect.equal(document.bindings[0].mutability, .constant, "let is constant")
            try Expect.equal(document.bindings[1].mutability, .variable, "var is variable")
            guard case .object(let fields) = document.bindings[1].value else {
                throw Frame.SyntaxFailure(.init("Expected an object literal"))
            }
            let ref = try Frame.Reference(components: ["runtime"])
            try Expect.equal(fields.map(\.name), ["package", "enabled", "skipped", "retry", "timeout", "mode", "stages", "label"], "field order")
            try Expect.equal(fields[0].value, .reference(ref), "reference stays typed")
            try Expect.equal(fields[1].value, .boolean(true), "boolean literal")
            try Expect.equal(fields[2].value, .null, "null literal")
            try Expect.equal(fields[3].value, .integer(-2), "negative integer")
            try Expect.equal(fields[4].value, .decimal(Decimal(125) / Decimal(100)), "decimal literal")
            try Expect.equal(fields[5].value, .member("review"), "implicit member")
            guard case .array(let stages) = fields[6].value else {
                throw Frame.SyntaxFailure(.init("Expected array"))
            }
            try Expect.equal(stages.count, 2, "object literals in arrays, trailing commas")
            try Expect.equal(fields[7].value, .string("é\nnext"), "string decoding")
            let workflowPackage = try Frame.Reference(components: ["workflow", "package"])
            try Expect.equal(try document.resolve(workflowPackage), .string("AgenticRuntime"), "accessor resolution")
            let map = Position.TextMap(source: source)
            let bytes = try map.range(document.bindings[1].range, as: Position.Unit.UTF8.self)
            try Expect.equal(bytes.upperBound.offset, source.utf8.count, "byte alignment")
        }

        Test("a call is a one-field object: .name(value), several arguments as an array, none as a member") {
            let document = try Frame.parse("""
                let limits = .{
                    .size = .gigabytes(2.5),
                    .range = .between(1, 2,),
                    .plain = .none(),
                    .nested = .wrap(.{ .a = 1 }),
                    .spelled = .{ .gigabytes = 2.5 },
                };
                """)
            guard case .object(let fields) = document.bindings[0].value else {
                throw Frame.SyntaxFailure(.init("Expected an object literal"))
            }
            func field(_ value: Frame.Value) -> [String] {
                guard case .object(let inner) = value else { return [] }
                return inner.map(\.name)
            }
            try Expect.equal(field(fields[0].value), ["gigabytes"], "one argument")
            guard case .object(let size) = fields[0].value, case .object(let spelled) = fields[4].value else {
                throw Frame.SyntaxFailure(.init("Expected objects"))
            }
            try Expect.equal(size[0].value, spelled[0].value, "the call means the same as the spelled-out object")
            guard case .object(let range) = fields[1].value else { throw Frame.SyntaxFailure(.init("Expected object")) }
            try Expect.equal(range[0].value, .array([.integer(1), .integer(2)]), "several arguments, trailing comma")
            try Expect.equal(fields[2].value, .member("none"), "no arguments is the member")
            try Expect.equal(field(fields[3].value), ["wrap"], "an object argument")

            struct Size: Decodable, Equatable { let gigabytes: Double }
            struct Limits: Decodable { let size: Size; let spelled: Size }
            let sizes = try Frame.parse("let limits = .{ .size = .gigabytes(2.5), .spelled = .{ .gigabytes = 2.5 } };")
            let limits = try sizes.decode(Limits.self, binding: "limits")
            try Expect.equal(limits.size, limits.spelled, "decodes like the object")

            let grammar = try GrammarTreeSitter.emit(Frame.language()).grammarJSON
            try Expect.true(grammar.contains("\"call\""), "the call production reaches the tree-sitter grammar")
        }

        Test("var reassignment replaces a value or one field; let refuses it") {
            let document = try Frame.parse("""
                var settings = .{ .paths = .{ .allow = ["a"] }, .log = .entry };
                settings.paths.deny = ["b"];
                settings.log = .batch;
                """)
            struct Paths: Decodable, Equatable { let allow: [String]; let deny: [String] }
            struct Settings: Decodable, Equatable { let paths: Paths; let log: String }
            let settings = try document.decode(Settings.self, binding: "settings")
            try Expect.equal(settings, .init(paths: .init(allow: ["a"], deny: ["b"]), log: "batch"), "reassigned fields")
            try Expect.throwsError("assigning a let") {
                _ = try Frame.parse("let a = 1; a = 2;")
            }
            try Expect.throwsError("assigning an undeclared name") {
                _ = try Frame.parse("a = 2;")
            }
            try Expect.throwsError("declaring twice") {
                _ = try Frame.parse("let a = 1; var a = 2;")
            }
        }

        Test("FrameCoding resolves references, reads members as strings and rejects unknown fields") {
            enum Mode: String, Decodable { case approval, review }
            struct Stage: Decodable, Equatable { let package: String; let test: String }
            struct Workflow: Decodable { let mode: Mode; let stages: [Stage] }
            let document = try Frame.parse("""
                let runtime = "AgenticRuntime";
                let workflow = .{ .mode = .review, .stages = [.{ .package = runtime, .test = "t_runtime" }] };
                """)
            let workflow = try document.decode(Workflow.self, binding: "workflow")
            try Expect.equal(workflow.mode, .review, "member decodes as a String-backed enum")
            try Expect.equal(workflow.stages, [.init(package: "AgenticRuntime", test: "t_runtime")], "resolved reference")
            try Expect.throwsError("references stay references when preserved") {
                _ = try document.decode(Workflow.self, binding: "workflow", using: .init(references: .preserve))
            }
            let typo = try Frame.parse("let workflow = .{ .mode = .review, .stages = [], .stagse = [] };")
            try Expect.throwsError("unknown field") {
                _ = try typo.decode(Workflow.self, binding: "workflow")
            }
            _ = try typo.decode(Workflow.self, binding: "workflow", using: .init(unknownFields: .ignore))
        }

        Test("imports name registered modules; annotated bindings are checked against their type") {
            struct PathScope: Decodable { let path: String; let sessions: String }
            let module = Frame.Module("agentic", types: [.decodable(PathScope.self, named: "PathScope")])
            let environment = Frame.Environment([module])
            let valid = try Frame.parse("""
                import agentic;
                let notes: PathScope = .{ .path = "~/notes", .sessions = .all };
                let qualified: agentic.PathScope = .{ .path = "~/x", .sessions = .all };
                """, environment: environment)
            try Expect.equal(valid.bindings(ofType: "PathScope").map(\.name), ["notes", "qualified"], "typed bindings")
            for (label, source) in [
                ("unknown module", "import nothing;"),
                ("type without import", "let a: PathScope = .{ .path = \"x\", .sessions = .all };"),
                ("unknown type", "import agentic; let a: Nope = 1;"),
                ("missing field", "import agentic; let a: PathScope = .{ .path = \"x\" };"),
                ("unknown field", "import agentic; let a: PathScope = .{ .path = \"x\", .sessions = .all, .extra = 1 };"),
                ("wrong kind", "import agentic; let a: PathScope = .{ .path = 1, .sessions = .all };"),
            ] {
                try Expect.throwsError(label) { _ = try Frame.parse(source, environment: environment) }
            }
            do {
                _ = try Frame.parse("import agentic;\nlet a: PathScope = .{ .path = 1, .sessions = .all };", environment: environment)
            } catch let failure as Frame.TypeFailure {
                try Expect.true(failure.description.hasPrefix("2:") && failure.message.contains("a.path"),
                                "the failure names the line and the field: \(failure)")
                try Expect.equal(failure.report.diagnostic.identity?.raw, "frame.type_check", "type code")
                try Expect.true(failure.explanation.hasPrefix("Frame type error at 2:"),
                                "the explanation leads with the location: \(failure.explanation)")
                try Expect.equal(failure.report.effectiveDisposition, .invalid_input, "the source must change")
            }
            do {
                _ = try Frame.parse("let a = 1;\nlet a = 2;")
                try Expect.true(false, "a duplicate binding must fail")
            } catch let failure as Frame.SyntaxFailure {
                try Expect.equal(failure.description, "2:1: 'a' is already declared", "syntax failures are located")
                try Expect.equal(failure.report.diagnostic.identity?.raw, "frame.syntax", "syntax code")
                try Expect.equal(failure.report.diagnostic[field: "source.line"]?.value, .integer(2), "line field")
                try Expect.equal(
                    failure.explanation,
                    "Frame syntax error at 2:1. 'a' is already declared.",
                    "the parser's text is the reason"
                )
            }
            try Expect.equal(
                Frame.ResolutionFailure.missing(try .init(components: ["a", "b"])).report.diagnostic.identity?.raw,
                "frame.reference.missing",
                "reference code"
            )
        }

        Test("block strings span lines and drop the closing indentation") {
            let document = try Frame.parse("""
                let details = \"\"\"
                    First line, "quoted" and ""twice"".

                      indented \\u{e9}
                    \"\"\";
                let empty = \"\"\"
                    \"\"\";
                let inline = \"\"\"one line\"\"\";
                let tail = "x\\u{e9}";
                """)
            try Expect.equal(document.binding(named: "tail")?.value, .string("xé"), "escape at the end of a string")
            try Expect.equal(document.binding(named: "details")?.value,
                             .string("First line, \"quoted\" and \"\"twice\"\".\n\n  indented é"), "dedented block")
            try Expect.equal(document.binding(named: "empty")?.value, .string(""), "empty block")
            try Expect.equal(document.binding(named: "inline")?.value, .string("one line"), "single-line block")
            try Expect.throwsError("a line indented less than the closing quotes") {
                _ = try Frame.parse("let a = \"\"\"\n  text\n    \"\"\";")
            }
            try Expect.throwsError("an unterminated block") {
                _ = try Frame.parse("let a = \"\"\"\n  text\n;")
            }
        }

        Test("described types carry a schema that editors can walk") {
            enum Show: String, Decodable, CaseIterable, Sendable { case full, relativeToBase }
            struct Include: Decodable, Sendable, FrameDescribable {
                let from: String
                let show: Show
                static let frameSchema = Frame.Schema.object([
                    .init("from", .string, required: true, summary: "Base directory."),
                    .init("show", .members(of: Show.self)),
                ])
            }
            struct Output: Decodable, Sendable, FrameDescribable {
                let include: [Include]
                static let frameSchema = Frame.Schema.object([.init("include", .array(.of(Include.self)))],
                                                             summary: "One concatenated file.")
            }
            let module = Frame.Module("Concatenation", types: [
                .decodable(Output.self, named: "Output"),
                .decodable(Show.self, named: "Show"),
            ])
            let schema = try Expect.notNil(module.types[0].schema, "a FrameDescribable type has a schema")
            try Expect.equal(schema.summary, "One concatenated file.", "summary")
            try Expect.equal(schema.schema(at: ["include", "from"])?.properties.count, 0, "array elements are transparent")
            try Expect.equal(schema.schema(at: ["include"])?.schema(at: ["show"])?.members.map(\.name),
                             ["full", "relativeToBase"], "enum members")
            try Expect.equal(schema.schema(at: ["include", "nope"]) == nil, true, "unknown field")
            try Expect.equal(module.types[1].schema == nil, true, "a plain Decodable has none")
        }

        Test("encoded values render as Frame source that decodes back to the same values") {
            enum Mode: String, Codable, Equatable { case review, approval }
            struct Stage: Codable, Equatable { let id: String; let retries: Int }
            struct Workflow: Codable, Equatable {
                let mode: Mode
                let stages: [Stage]
                let ratio: Double
                let budget: Decimal
                let note: String?
                let details: String
                let labels: [String: String]
                let flags: [Bool]
            }
            let workflow = Workflow(
                mode: .review,
                stages: [.init(id: "runtime", retries: 2), .init(id: "host \"main\"\t", retries: -1)],
                ratio: 0.1, budget: Decimal(string: "12.50")!, note: nil,
                details: "First \"line\".\n\n  indented\\path\nhas \"\"\" inside\n",
                labels: ["zeta": "z", "alpha": "a"], flags: []
            )
            let document = try Frame.document(bindings: [(name: "workflow", type: nil, value: workflow)])
            let source = document.source
            try Expect.true(source.contains(".mode = .review,"), "an enum renders as a member:\n\(source)")
            try Expect.true(source.contains(".labels = .{ .alpha = \"a\", .zeta = \"z\" },"), "sorted dictionary keys:\n\(source)")
            try Expect.true(source.contains(".details = \"\"\"\n"), "multi-line text renders as a block:\n\(source)")
            try Expect.true(!source.contains(".note"), "nil is left out")
            let decoded = try Frame.parse(source).decode(Workflow.self, binding: "workflow")
            try Expect.equal(decoded, workflow, "round trip:\n\(source)")
            try Expect.equal(try Frame.parse(source).source, source, "rendering is stable")
            try Expect.throwsError("a field name that is not an identifier") {
                _ = try FrameEncoder().encode(["not a name": 1])
            }
            try Expect.throwsError("a number Frame cannot write") { _ = try FrameEncoder().encode(Double.nan) }
        }

        Test("a module's schema is written as a module file and read back") {
            enum Show: String, Decodable, CaseIterable, Sendable, FrameDescribable { case full, relativeToBase }
            struct Include: Decodable, Sendable, FrameDescribable {
                static let frameSchema = Frame.Schema.object([
                    .init("from", .string, required: true, summary: "Base directory."),
                    .init("show", .of(Show.self)),
                    .init("paths", .array(.string)),
                ])
            }
            struct Output: Decodable, Sendable, FrameDescribable {
                static let frameSchema = Frame.Schema.object([
                    .init("path", .string, required: true),
                    .init("include", .array(.of(Include.self))),
                    .init("depth", .integer),
                ], summary: "One concatenated file.")
            }
            let module = Frame.Module("Concatenation", types: [
                .decodable(Show.self, named: "Show"),
                .decodable(Include.self, named: "Include"),
                .decodable(Output.self, named: "Output"),
            ])
            let source = try module.document().source
            try Expect.true(source.hasPrefix("import Frame;\n\nlet Show: Type = .{ .members = [.full, .relativeToBase] };"),
                            "header and members:\n\(source)")
            try Expect.true(source.contains(".type = Show") && source.contains(".array = Include"),
                            "nested types are written by name:\n\(source)")
            let parsed = try Frame.parse(source, environment: .init([.frame]))
            let types = try Frame.Schema.types(in: parsed)
            try Expect.equal(types.map(\.name), ["Show", "Include", "Output"], "type names")
            try Expect.equal(types.map(\.schema), module.types.compactMap(\.schema), "schemas survive the round trip")
            for (label, fixture) in [
                ("unknown scalar", "import Frame; let A: Type = .{ .properties = [.{ .name = \"a\", .type = .strng }] };"),
                ("two shapes", "import Frame; let A: Type = .{ .members = [], .properties = [] };"),
                ("unknown field", "import Frame; let A: Type = .{ .propertes = [] };"),
            ] {
                try Expect.throwsError(label) { _ = try Frame.parse(fixture, environment: .init([.frame])) }
            }
        }

        Test("the schema of module files is itself a module file") {
            let source = try Frame.Module.frame.document().source
            let parsed = try Frame.parse(source, environment: .init([.frame]))
            try Expect.equal(try Frame.Schema.types(in: parsed).map(\.schema), [Frame.Schema.frameSchema],
                             "self-description round trip:\n\(source)")
        }

        Test("a schema reports every problem at its field") {
            let module = try Frame.Module("Concatenation", loading: Frame.parse("""
                import Frame;
                let Show: Type = .{ .members = [.full, .relativeToBase] };
                let Include: Type = .{ .properties = [
                    .{ .name = "from", .type = .string, .required = true },
                    .{ .name = "show", .type = Show },
                    .{ .name = "depth", .type = .integer },
                    .{ .name = "paths", .type = .{ .array = .string } },
                ] };
                """, environment: .init([.frame])))
            let environment = Frame.Environment([module])
            let source = """
                import Concatenation;
                let names = ["a", 2];
                let include: Include = .{
                    .show = .basename,
                    .depth = "deep",
                    .paths = names,
                    .exclude = [],
                };
                let fine: Include = .{ .from = "$CWD", .show = .full };
                """
            let document = try Frame.parse(source)
            let problems = Frame.problems(in: document, environment: environment).map { $0.located(in: source) }
            try Expect.equal(problems.map(\.message), [
                "'include.show': unknown member '.basename'; expected .full, .relativeToBase",
                "'include.depth' expects an integer, found a string",
                "'include.paths[1]' expects a string, found an integer",
                "'include': unknown field 'exclude'",
                "'include': missing field 'from'",
            ], "every problem, in source order")
            try Expect.equal(problems.compactMap(\.line), [4, 5, 6, 7, 3], "each at its field, a missing one at its binding")
            try Expect.throwsError("parsing with the environment still fails") {
                _ = try Frame.parse(source, environment: environment)
            }
        }

        Test("an outdated schema misleads only the editor, never the program") {
            struct Paths: Codable, Sendable, FrameDescribable {
                var allow: [String] = []
                var deny: [String] = []
                static let frameSchema = Frame.Schema.object([.init("allow", .array(.string))])
            }
            let environment = Frame.Environment([Frame.Module("Agentic", types: [.decodable(Paths.self, named: "Paths")])])
            let source = "import Agentic; let paths: Paths = .{ .allow = [], .deny = [\"~/.ssh\"] };"
            _ = try Frame.parse(source, environment: environment)
            try Expect.equal(Frame.problems(in: try Frame.parse(source), environment: environment).count, 1,
                             "the editor reports the field the schema lacks")
            try Expect.equal(try Paths.frameSchemaProblems(in: Paths(deny: ["x"])).map(\.message),
                             ["'Paths': unknown field 'deny'"], "the drift test catches it")
        }

        Test("module files load from a directory; a broken one does not stop the rest") {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("frame-modules-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            try "import Frame;\nlet Mode: Type = .{ .members = [.review] };\n"
                .write(to: directory.appendingPathComponent("Agentic.frame"), atomically: true, encoding: .utf8)
            try "import Frame;\nlet Broken: Type = .{ .members = 1 };\n"
                .write(to: directory.appendingPathComponent("Broken.frame"), atomically: true, encoding: .utf8)
            try "not frame".write(to: directory.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
            let installed = try Frame.Module("Concatenation", types: [
                .described(.init(.members([.init("full")])), named: "Show"),
            ]).install(into: directory)
            try Expect.equal(installed.lastPathComponent, "Concatenation.frame", "installed by module name")
            let loaded = Frame.Environment.loading(modulesIn: directory)
            try Expect.equal(loaded.environment.modules.map(\.name), ["Frame", "Agentic", "Concatenation"],
                             "modules by file name")
            _ = try Frame.parse("import Concatenation; let show: Show = .full;", environment: loaded.environment)
            try Expect.equal(loaded.failures.map(\.file.lastPathComponent), ["Broken.frame"], "the broken file")
            _ = try Frame.parse("import Agentic; let mode: Mode = .review;", environment: loaded.environment)
            try Expect.throwsError("a loaded type checks by its schema") {
                _ = try Frame.parse("import Agentic; let mode: Mode = .approval;", environment: loaded.environment)
            }
            try Expect.equal(Frame.Environment.loading(modulesIn: directory.appendingPathComponent("none"))
                .environment.modules.map(\.name), ["Frame"], "no directory, no modules")
        }

        Test("names that start with a keyword stay whole") {
            let document = try Frame.parse(
                "let letter = 1; var variable = .imported; let nullable = null; let truth = true;"
            )
            try Expect.equal(document.bindings.map(\.name), ["letter", "variable", "nullable", "truth"], "names")
            try Expect.equal(document.bindings[1].value, .member("imported"), "member starting with a keyword")
            try Expect.equal(document.bindings[3].value, .boolean(true), "keyword values still lex")
        }

        Test("the value syntax embeds in another language") {
            let values = Frame.ValueSyntax.self
            let emit = Grammar.Terminal("emit_keyword", .literal("emit"), priority: 1, role: "keyword")
            let statement = Grammar.Group { emit; values.value.field("value"); ";" }
            let host = try Grammar.Language(
                name: "host",
                start: Grammar.Rule("document") { statement.many() },
                terminals: values.terminals + values.keywords + [emit],
                extras: values.extras,
                highlights: values.highlights
            )
            let parser = try GrammarParser(language: host)
            _ = try parser.parse(
                """
                emit .{ .size = .gigabytes(2.5), .tags = ["a",], .body = \"\"\"
                    text
                    \"\"\", };
                // comments and references come along
                emit config.paths;
                """,
                filePath: nil
            )
            try Expect.throwsError("host statements only") {
                _ = try parser.parse("let a = 1;", filePath: nil)
            }
        }

        Test("an interpolated string takes the text of what it names") {
            let source = #"""
                let client = .{ .dog = "Mauro", .sessions = 6, .price = 12.5, .paid = false, .mode = .home };
                let title = "Plan for \(client.dog)";
                let nested = "\(title), \(client.sessions) x \(client.price) \(client.paid) \(client.mode)";
                let alias = nested;
                let intro = """
                    \(client.dog) waits.
                      "\(client.dog)" \\(client.dog)
                    """;
                let plain = "a (b) \\(c)";
                var place = "Alkmaar";
                let visit = .{ .at = "in \(place)" };
                place = "Bergen";
                """#
            let document = try Frame.parse(source)
            func text(_ path: String...) throws -> Frame.Value {
                try document.resolve(try Frame.Reference(components: path))
            }
            let dog = try Frame.Reference(components: ["client", "dog"])
            try Expect.equal(document.binding(named: "title")?.value,
                             .interpolated([.text("Plan for "), .reference(dog)]), "segments")
            try Expect.equal(document.binding(named: "plain")?.value, .string("a (b) \\(c)"), "an escaped backslash is text")
            try Expect.equal(try text("title"), .string("Plan for Mauro"), "resolved")
            try Expect.equal(try text("alias"), .string("Plan for Mauro, 6 x 12.5 false home"), "nested, every scalar")
            try Expect.equal(try text("intro"), .string("Mauro waits.\n  \"Mauro\" \\(client.dog)"), "block string")
            try Expect.equal(try text("visit", "at"), .string("in Bergen"), "a var's last value, as references read it")

            struct Visit: Decodable { let at: String }
            try Expect.equal(try document.decode(Visit.self, binding: "visit").at, "in Bergen", "decodes as a string")
            try Expect.throwsError("preserved references stay segments") {
                _ = try document.decode(Visit.self, binding: "visit", using: .init(references: .preserve))
            }
            let rendered = try Frame.parse(document.source)
            try Expect.equal(rendered.bindings.map(\.name), document.bindings.map(\.name), "rendered names")
            for name in ["title", "nested", "intro", "plain"] {
                try Expect.equal(rendered.binding(named: name)?.value, document.binding(named: name)?.value,
                                 "\(name) renders as it was written")
            }
        }

        Test("interpolation takes only a path to something with text") {
            for source in [
                #"let a = "\(";"#, #"let a = "\()";"#, #"let a = "\(b.)";"#, #"let a = "\(b c)";"#,
                #"let a = "\(b + 1)";"#, #"let a = "\(true)";"#,
            ] {
                try Expect.throwsError(source) { _ = try Frame.parse(source) }
            }
            let document = try Frame.parse(#"""
                let list = [1];
                let object = .{ .none = null };
                let self = "\(self)";
                let first = "\(second)";
                let second = first;
                let of_list = "\(list)";
                let of_object = "\(object)";
                let of_null = "\(object.none)";
                let of_nothing = "\(nothing)";
                """#)
            func failure(_ name: String) -> Frame.ResolutionFailure? {
                do {
                    _ = try document.resolve(try Frame.Reference(components: [name]))
                    return nil
                } catch { return error as? Frame.ResolutionFailure }
            }
            try Expect.equal(failure("self"), .cycle(try .init(components: ["self"])), "names itself")
            try Expect.equal(failure("first"), .cycle(try .init(components: ["first"])), "through a reference")
            try Expect.equal(failure("of_list"), .not_text(try .init(components: ["list"])), "array")
            try Expect.equal(failure("of_object"), .not_text(try .init(components: ["object"])), "object")
            try Expect.equal(failure("of_null"), .not_text(try .init(components: ["object", "none"])), "null")
            try Expect.equal(failure("of_nothing"), .missing(try .init(components: ["nothing"])), "undeclared")
        }

        Test("interpolation is checked against types, with other files in scope") {
            struct Page: Decodable { let title: String }
            let schema = Frame.Schema.object([.init("title", .string, required: true)])
            let environment = Frame.Environment([.init("site", types: [
                .decodable(Page.self, named: "Page"), .described(schema, named: "Described"),
            ])])
            let client = try Frame.parse("let client = .{ .dog = \"Mauro\" };")
            for type in ["Page", "Described"] {
                let page = try Frame.parse("import site; let page: \(type) = .{ .title = \"\\(client.dog)\" };")
                try Expect.throwsError("\(type): client is not declared here") { try Frame.check(page, in: environment) }
                try Frame.check(page, in: environment, context: client.bindings)
                try Expect.equal(try page.including(client.bindings).decode(Page.self, binding: "page").title,
                                 "Mauro", "\(type): decoded in scope")
            }
        }

        Test("a loop adds its body to the array for each element") {
            let document = try Frame.parse(#"""
                let products = [for name in names { "t_\(name)" }];
                let names = ["frame", "roots"];
                let clients = [.{ .dog = "Mauro" }, kenzo];
                let kenzo = .{ .dog = "Kenzo" };
                let dogs = ["Penny", for client in clients { client.dog }, "Rex",];
                let lines = [for client in clients { "for \(client.dog)" }];
                let pairs = [for name in names { for mode in [.debug, .release] { .{ .name = name, .mode = mode } } }];
                let chained = [for product in products { product }];
                let beside = .{ .names = ["a"], .upper = [for name in beside.names { "\(name)!" }] };
                let none = [for name in [] { name }];
                var extra = ["x"];
                let last = [for item in extra { item }];
                extra = ["y", "z"];
                """#)
            struct Pair: Decodable, Equatable { let name: String; let mode: String }
            struct Beside: Decodable { let names: [String]; let upper: [String] }
            func strings(_ name: String) throws -> [String] { try document.decode([String].self, binding: name) }
            try Expect.equal(document.binding(named: "products")?.value, .array([.string("t_frame"), .string("t_roots")]),
                             "plain strings, over an array declared later")
            try Expect.equal(try strings("dogs"), ["Penny", "Mauro", "Kenzo", "Rex"], "between other elements, through a reference")
            try Expect.equal(try strings("lines"), ["for Mauro", "for Kenzo"], "interpolated fields")
            try Expect.equal(try document.decode([Pair].self, binding: "pairs"), [
                .init(name: "frame", mode: "debug"), .init(name: "frame", mode: "release"),
                .init(name: "roots", mode: "debug"), .init(name: "roots", mode: "release"),
            ], "nested loops make one array")
            try Expect.equal(try strings("chained"), ["t_frame", "t_roots"], "over what another loop made")
            try Expect.equal(try document.decode(Beside.self, binding: "beside").upper, ["a!"], "over the field beside it")
            try Expect.equal(try strings("none"), [], "nothing to run over")
            try Expect.equal(try strings("last"), ["y", "z"], "a var's last value")
            let rendered = try Frame.parse(document.source)
            try Expect.equal(rendered.binding(named: "products")?.value, document.binding(named: "products")?.value,
                             "written back as the values")
        }

        Test("a function stands for its result; return may be left out of a single value") {
            let document = try Frame.parse(#"""
                func product(name) { "t_\(name)" }
                func explicit(name) { return product(name); }
                func fallback() { .ask }
                func size(amount) { .gigabytes(amount) }
                func grant(tool, mode) {
                    let note = "for \(tool)";
                    let label = "\(note) (\(mode))";
                    return .{ .tool = tool, .mode = mode, .note = label };
                }
                func grants(tools, mode) { [for tool in tools { grant(tool, mode) }] }
                func title(client) { "Plan for \(client.dog)" }
                func same(value) { value }

                let client = .{ .dog = "Mauro" };
                let text = product("a");
                let returned = explicit("a");
                let member = fallback();
                let limit = size(2.5);
                let settings = .{ .grants = grants(["gm", "sbm"], .allow) };
                let named = title(client);
                let inline = title(.{ .dog = "Kenzo" });
                let reference = same(client);
                let dotted = .product("a");
                let looped = [for item in grants(["gm"], .ask) { item.note }];
                """#)
            struct Grant: Decodable, Equatable { let tool: String; let mode: String; let note: String }
            struct Settings: Decodable { let grants: [Grant] }
            func value(_ name: String) -> Frame.Value? { document.binding(named: name)?.value }
            try Expect.equal(value("text"), .string("t_a"), "implicit return")
            try Expect.equal(value("returned"), .string("t_a"), "explicit return, one function calling another")
            try Expect.equal(value("member"), .member("ask"), "no parameters")
            try Expect.equal(try document.decode([String: Double].self, binding: "limit"), ["gigabytes": 2.5], "a dotted call")
            try Expect.equal(try document.decode(Settings.self, binding: "settings").grants, [
                .init(tool: "gm", mode: "allow", note: "for gm (allow)"),
                .init(tool: "sbm", mode: "allow", note: "for sbm (allow)"),
            ], "locals, and a loop in a function")
            try Expect.equal(try document.resolve(.init(components: ["named"])), .string("Plan for Mauro"),
                             "a parameter hides a binding of the same name")
            try Expect.equal(value("inline"), .string("Plan for Kenzo"), "an object argument")
            try Expect.equal(value("reference"), .reference(try .init(components: ["client"])), "a reference stays one")
            guard case .object(let dotted)? = value("dotted") else { throw Frame.SyntaxFailure(.init("Expected an object")) }
            try Expect.equal(dotted.map(\.name), ["product"], "with a dot it is the one-field object")
            try Expect.equal(try document.decode([String].self, binding: "looped"), ["for gm (ask)"], "a loop over a call")
        }

        Test("loops and functions fail at the line that is wrong") {
            for (source, expected) in [
                ("let a = 1;\nlet b = [for x in a { x }];", "2:10: A loop runs over an array"),
                ("let b = [for x in a { x }];", "1:10: Cannot loop: nothing named 'a' is declared"),
                ("let a = [for x in a { x }];", "1:10: Cannot loop: 'a' refers to itself"),
                ("let a = [1];\nlet b = [for a in a { a }];", "2:10: 'a' is already declared"),
                ("let b = [for x in [1] { x.y }];", "1:25: 'x.y' is not an object, so it has no fields"),
                ("let b = [for x in [.{ .a = 1 }] { x.y }];", "1:35: 'x.y': no field 'y'"),
                ("let b = [for x in [[1]] { \"\\(x)\" }];", "1:27: 'x' has no text, so it cannot be interpolated"),
                ("let a = f(1);", "1:9: No function named 'f' in this file"),
                ("func f(a) { a }\nlet b = f();", "2:9: 'f(a)' takes 1 arguments, found 0"),
                ("func f(a) { g(a) }\nfunc g(a) { f(a) }", "1:1: 'f' calls itself; functions cannot recurse"),
                ("func f(a, a) { a }", "1:1: Two parameters of 'f' have the same name"),
                ("func f(a) { let a = 1; return a; }", "1:13: 'a' is already declared"),
                ("func f() { 1 }\nfunc f() { 2 }", "2:1: 'f' is already declared"),
                ("func f() { 1 }\nlet f = 1;", "1:1: 'f' is already declared"),
            ] {
                do {
                    _ = try Frame.parse(source)
                    try Expect.true(false, "must fail: \(source)")
                } catch let failure as Frame.SyntaxFailure {
                    try Expect.equal(failure.description, expected, source)
                }
            }
            let ten = "[1, 2, 3, 4, 5, 6, 7, 8, 9, 10]"
            let loops = "abcdef".map { "for \($0) in \(ten) { " }.joined()
            try Expect.throwsError("a million passes") {
                _ = try Frame.parse("let many = [\(loops)a\(String(repeating: " }", count: 6))];")
            }
        }

        Test("for and in stay names after a dot") {
            enum Flow: String, Codable { case `in`, out }
            struct Entry: Codable, Equatable { let `in`: String; let `for`: Flow }
            let document = try Frame.parse(#"""
                let entry = .{ .in = "x", .for = .in };
                let path = entry.in;
                let text = "\(entry.in)";
                """#)
            let entry = try document.decode(Entry.self, binding: "entry")
            try Expect.equal(entry, .init(in: "x", for: .in), "fields and members")
            try Expect.equal(try document.resolve(.init(components: ["path"])), .string("x"), "in a path")
            try Expect.equal(try document.resolve(.init(components: ["text"])), .string("x"), "in a string")
            try Expect.equal(Frame.render(try FrameEncoder().encode(entry)), #".{ .in = "x", .for = .in }"#, "written")
        }

        Test("a script is declarations and one value, evaluated to plain data") {
            let names = Frame.Binding(constant: "names", .array([.string("a"), .string("b c")]))
            try Expect.equal(
                try Frame.evaluate(#"""
                    let base = "/libs";
                    func path(name) { "\(base)/\(name)" }
                    let shared = .{ .base = base };
                    [.{ .all = shared }, for name in names { path(name) }]
                    """#, with: [names]).lines_or_values,
                ["object", "/libs/a", "/libs/b c"], "references inside are followed, loops run over the context"
            )
            try Expect.equal(try Frame.evaluate("1"), .integer(1), "a value alone")
            try Expect.equal(try Frame.evaluate("var a = 1; a = 2; a"), .integer(2), "an assignment before a reference")
            for source in ["let a = 1; a", "[1]"] {
                try Expect.throwsError("a document holds declarations only: \(source)") { _ = try Frame.parse(source) }
            }
            for source in ["", "let a = 1;", "1 2", "import a; 1", "let names = 1; names", "f(1)", "func f(a) { a } f()", "nothing",
                           "let a = .{ .b = a }; a"] {
                try Expect.throwsError(source) { _ = try Frame.evaluate(source, with: [names]) }
            }
        }

        Test("commands start without a shell and read as one") {
            func commands(_ source: String) throws -> [ShellCommand] {
                try ShellCommand.commands(in: Frame.evaluate(source))
            }
            let made = try commands(#"""
                [for name in ["a b", "it's", "$(x)"] { .{ .in = "/tmp", .run = ["echo", name, 2, .all] } }]
                """#)
            try Expect.equal(made.map(\.line), [
                "(cd /tmp && echo 'a b' 2 all)", #"(cd /tmp && echo 'it'\''s' 2 all)"#, "(cd /tmp && echo '$(x)' 2 all)",
            ], "quoted only where needed")
            try Expect.equal(try commands(#".{ .run = ["ls"] }"#).map(\.line), ["ls"], "one command, here")
            try Expect.equal(try commands(#".{ .in = "~/x", .run = ["ls"] }"#)[0].directory, NSHomeDirectory() + "/x", "home")
            for source in [#"["ls"]"#, ".{ .run = [] }", #".{ .run = "ls" }"#, #".{ .run = ["ls"], .cd = "/" }"#,
                           #".{ .run = [["ls"]] }"#, #".{ .in = 1, .run = ["ls"] }"#] {
                try Expect.throwsError(source) { _ = try commands(source) }
            }

            func status(_ source: String) throws -> Int32 { try commands(source)[0].run() }
            try Expect.equal(try status(#".{ .run = ["true"] }"#), 0, "found in PATH")
            try Expect.equal(try status(#".{ .run = ["sh", "-c", "exit 3"] }"#), 3, "exit status")
            try Expect.equal(try status(#".{ .run = ["sh", "-c", "kill -9 $$"] }"#), 137, "ended by a signal")
            try Expect.equal(try status(#".{ .in = "/usr", .run = ["test", "-d", "bin"] }"#), 0, "in its directory")
            try Expect.equal(try status(#".{ .run = ["test", "$HOME", "=", "\u{24}HOME"] }"#), 0, "nothing is expanded")
            try Expect.throwsError("no such program") { _ = try status(#".{ .run = ["frame-no-such-program"] }"#) }
            try Expect.throwsError("no such directory") { _ = try status(#".{ .in = "/no/such", .run = ["true"] }"#) }
        }

        Test("named sets are taken only by name") {
            let sets = try Frame.evaluate(#".{ .web = ["a", "b"], .books = ["c"], .one = "d" }"#)
            try Expect.equal(try sets.selecting(["books", "web", "one"]).lines(), ["c", "a", "b", "d"], "in the order asked for")
            func problem(_ value: Frame.Value, _ names: String...) -> String {
                do { return "\(try value.selecting(names))" } catch { return "\(error)" }
            }
            try Expect.equal(problem(sets), "choose one or more of: web, books, one", "never everything")
            try Expect.equal(problem(sets, "wbe"), "no set named 'wbe'; choose from: web, books, one", "unknown")
            try Expect.equal(problem(sets, "web", "web"), "'web' is chosen twice", "twice")
            let command = try Frame.evaluate(#".{ .run = ["ls"] }"#)
            try Expect.equal(try command.selecting([]), command, "a command is not a set")
            try Expect.throwsError("an array has no sets") { _ = try Frame.evaluate("[1]").selecting(["web"]) }
        }

        Test("lines are the texts of an array") {
            try Expect.equal(try Frame.evaluate(#"["a", 2, .b]"#).lines(), ["a", "2", "b"], "an array")
            try Expect.equal(try Frame.evaluate(#""a""#).lines(), ["a"], "one value")
            for source in ["[[1]]", #"["a\nb"]"#, "null"] {
                try Expect.throwsError(source) { _ = try Frame.evaluate(source).lines() }
            }
        }

        Test("syntax failures") {
            let invalid = [
                "let name = \"missing-semicolon\"",
                "let names = [\"a\" \"b\"];",
                "let name = [1, 2;",
                "let name = \"bad\\q\";",
                "let package = packages.;",
                "let config = { .x = true };",
                "let config = .{ x = true };",
                "let config = .{ .x: true };",
                "let value = 01;",
                // Tree-sitter reads a keyword as a name where only a name fits, so not in the parity samples.
                "let for = 1;",
                "let func = 1;",
                "import;",
                "let a: = 1;",
                "# hash comments are gone\nlet a = 1;",
            ]
            for (index, source) in invalid.enumerated() {
                try Expect.throwsError("invalid Frame fixture \(index)") {
                    _ = try Frame.parse(source)
                }
            }
            try Expect.equal(try Frame.parse("let name = \"ok\"; // fine").bindings.count, 1, "valid")
            let cyclic = try Frame.parse("let a = b; let b = a;")
            try Expect.throwsError("reference cycle") { _ = try cyclic.resolve(try Frame.Reference(components: ["a"])) }
        }

        Test("native parser and generated Tree-sitter recognize identical Frame syntax") {
            try FrameParity.run()
        }

        Test("an invariant is written and read like its raw value") {
            let prices = Prices(amount: Amount(Decimal(125) / 100), name: Label("fixed"))
            let value = try FrameEncoder().encode(prices)
            guard case .object(let fields) = value else {
                throw Frame.SyntaxFailure(.init("Expected an object"))
            }
            try Expect.equal(fields.map(\.value), [.decimal(Decimal(125) / 100), .string("fixed")], "raw values")

            let document = try Frame.parse("let prices = .{ .amount = 1.25, .name = \"fixed\" };")
            try Expect.equal(try FrameCoding().decode(Prices.self, binding: "prices", in: document), prices, "read back")
        }
    }
}

private enum FrameParity {
    static func run() throws {
        let language = try Frame.language()
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("frame-grammar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let src = workspace.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let artifacts = try GrammarTreeSitter.emit(language)
        let repeated = try GrammarTreeSitter.emit(language)
        try Expect.equal(artifacts.grammarJSON, repeated.grammarJSON, "deterministic grammar export")
        try Expect.equal(artifacts.queries, repeated.queries, "deterministic highlight export")
        try write(artifacts.grammarJSON, at: src.appendingPathComponent("grammar.json"))
        guard let highlights = artifacts.queries["highlights.scm"] else {
            throw Frame.SyntaxFailure(.init("Frame highlights.scm was not generated"))
        }
        let queryDirectory = workspace.appendingPathComponent("queries", isDirectory: true)
        try FileManager.default.createDirectory(at: queryDirectory, withIntermediateDirectories: true)
        let queryPath = queryDirectory.appendingPathComponent("highlights.scm")
        try write(highlights, at: queryPath)
        try write(#"{"name":"tree-sitter-frame","version":"0.1.0"}"#,
                  at: workspace.appendingPathComponent("package.json"))
        let metadata = #"""
        {
            "grammars": [{
                "name": "frame",
                "scope": "source.frame",
                "path": ".",
                "file-types": ["frame"]
            }],
            "metadata": { "version": "0.1.0", "authors": [{"name": "Frame Conformance"}] }
        }
        """#
        try write(metadata, at: workspace.appendingPathComponent("tree-sitter.json"))
        let generated = try command(["generate", "src/grammar.json"], in: workspace)
        try Expect.equal(generated.status, 0, "Tree-sitter generation: \(generated.output)")
        let settingsFixture = """
            // settings.frame
            import agentic;

            let notes: PathScope = .{
                .path = "~/notes/**",
                .sessions = .all,
            };

            /* every field in one place */
            var settings: agentic.AgenticSettings = .{
                .paths = .{ .allow = [], .ask = [notes], .deny = [] },
                .mutations = .{ .publication = .review },
                .retries = 3,
                .ratio = -0.5,
                .enabled = true,
                .missing = null,
                .notes = \"\"\"
                    Spans "lines".
                    \"\"\",
            };
            settings.paths.deny = ["~/.ssh"];
            """
        let settingsURL = workspace.appendingPathComponent("settings.frame")
        try write(settingsFixture, at: settingsURL)
        _ = try Frame.parse(settingsFixture)
        let settingsParse = try command(["parse", "--grammar-path", workspace.path, settingsURL.path], in: workspace)
        try Expect.equal(settingsParse.status, 0, "Tree-sitter settings.frame parsing: \(settingsParse.output)")
        try Expect.true(!settingsParse.output.contains("(ERROR") && !settingsParse.output.contains("(MISSING"),
                        "complete Tree-sitter syntax tree")
        let query = try command(["query", "--grammar-path", workspace.path,
                                 queryPath.path, settingsURL.path], in: workspace)
        try Expect.equal(query.status, 0, "Tree-sitter highlights query: \(query.output)")
        for capture in ["keyword", "namespace", "type", "property", "variable", "constant", "boolean",
                        "constant.builtin", "string", "number", "comment", "operator",
                        "punctuation.bracket", "punctuation.delimiter"] {
            try Expect.true(query.output.contains(capture), "highlight capture \(capture)")
        }
        let native = try GrammarParser(language: language)
        let samples: [(String, Bool)] = [
            ("let name = \"Frame\";", true),
            ("import agentic;", true),
            ("let scope: agentic.PathScope = .{ .path = \"x\" };", true),
            ("var a = .{ .b = .{ .c = 1 } }; a.b.c = 2;", true),
            ("let values = [1, 2, 3,];", true),
            ("let stages = [.{ .id = \"a\" }, .{ .id = \"b\", }];", true),
            ("let mode = .review;", true),
            ("let threshold = -1.25;", true),
            ("let empty = []; let object = .{};", true),
            ("// line\nlet name = true;", true),
            ("/* block */ let name = null;", true),
            ("let package = packages.agentic.runtime;", true),
            ("let text = \"\"\"\n    a \"b\" \"\"c\"\"\n    \"\"\";", true),
            ("let text = \"\"\"inline\"\"\"; let next = \"x\";", true),
            ("let title = \"for \\(client.dog)\";", true),
            ("let a = [1, for x in xs { x }, for x in xs { for y in x.ys { .{ .a = y } } },];", true),
            ("func f() { 1 } func g(a, b,) { let c = a; return [c, b]; } let x = f(); let y = g(f(), [1]);", true),
            ("func f(a) { return a; }", true),
            ("let format = 1; let index = [format]; let functions = index; let returned = 1;", true),
            ("let a = [1]; [for x in a { x }]", true),
            ("a.b", true),
            ("var a = 1; a = 2; let b = a; a = 3; a", true),
            ("let a = .{ .in = 1, .for = .in }; let b = a.in;", true),
            ("a.b let c = 1;", false),
            ("let a = for x in xs { x };", false),
            ("let a = .f(for x in xs { x });", false),
            ("let a = [for x in xs { x; }];", false),
            ("func f(a) { let b = a; b }", false),
            ("func f(a) { }", false),
            ("func f(a) { return a }", false),
            ("let a = \"\"\"x\"\"\"; let b = \"\"\"y\"\"\";", true),
            ("let text = \"\"\"\n    unterminated\n;", false),
            ("let name = \"missing semicolon\"", false),
            ("let names = [\"a\" \"b\"];", false),
            ("let package = packages.;", false),
            ("let object = { .a = 1 };", false),
            ("let object = .{ a = 1 };", false),
            ("name { a = 1; }", false),
            ("# hash\nlet name = false;", false),
        ]
        for (index, fixture) in samples.enumerated() {
            let path = workspace.appendingPathComponent("case-\(index).frame")
            try write(fixture.0, at: path)
            let nativeAccepted = (try? native.parse(fixture.0)) != nil
            let parsed = try command(["parse", "--grammar-path", workspace.path, path.path], in: workspace)
            let sitterAccepted = parsed.status == 0
                && !parsed.output.contains("(ERROR")
                && !parsed.output.contains("(MISSING")
            try Expect.equal(nativeAccepted, fixture.1, "native fixture \(index)")
            try Expect.equal(sitterAccepted, fixture.1, "Tree-sitter fixture \(index): \(parsed.output)")
        }
    }

    static func write(_ text: String, at path: URL) throws {
        try text.write(to: path, atomically: true, encoding: .utf8)
    }

    static func command(_ arguments: [String], in workspace: URL) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["tree-sitter"] + arguments
        process.currentDirectoryURL = workspace
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        return (process.terminationStatus,
                String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }
}

private extension Frame.Value {
    /// The texts of an array's elements; `object` for an object.
    var lines_or_values: [String] {
        guard case .array(let values) = self else { return [] }
        return values.map { $0.text ?? "object" }
    }
}

private struct Amount: CodableInvariant, Equatable {
    let raw: Decimal
    init(_ raw: Decimal) { self.raw = raw }
}

private struct Label: CodableInvariant, Equatable {
    let raw: String
    init(_ raw: String) { self.raw = raw }
}

private struct Prices: Codable, Equatable {
    let amount: Amount
    let name: Label
}
