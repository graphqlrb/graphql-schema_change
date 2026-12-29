# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "open3"
require "tmpdir"

class TestChangeReports < Minitest::Test
  Checker = GraphQL::SchemaChange
  COMPLETE_SIZE = 60_000 - 200

  OLD = <<~GRAPHQL
    enum Kind { A }
    type Query {
      agreed: Int
      gone: Int
      kind: Kind
      legacy: Int
      lost: Int
      used: Int!
    }
  GRAPHQL
  NEW = <<~GRAPHQL
    enum Kind { A B }
    type Query {
      added: Int
      kind: Kind
      legacy: Int @deprecated(reason: "Old")
      used: Int
    }
  GRAPHQL
  OPERATIONS = <<~GRAPHQL
    query Used { used legacy }
    query Gone { gone }
    query Broken { missing }
    query Fixed { added }
  GRAPHQL
  POLICY = {
    allow: [{change: "FIELD_REMOVED", coordinate: "Query.gone", reason: "Retired"},
      {change: "FIELD_REMOVED", coordinate: "Query.never", reason: "Retired"}],
    closed_world: {enabled: true, statement: "Only | these."}
  }.freeze

  LONG_VALUE = "type Query { a(n: String = \"%s\"): Int %s }"

  Checker.policy_hook do |change, _|
    change.reclassify(:dangerous, reason: "The client agreed.") if change.coordinate == "Query.agreed"
  end

  def test_text_report
    result = compare(OLD, NEW, OPERATIONS, policy: POLICY)
    assert_equal <<~TEXT, result.render("text")
      Closed world: Only | these.
      Before: old.graphql
      After: new.graphql
      Known operations: 4 (2 already invalid)

      Breaking changes (3)
        FIELD_REMOVED Query.gone  Int → ∅
          Operations selecting this field can become invalid. (impact: request)
          old.graphql:4:3
          allow: FIELD_REMOVED: Retired
          Gone
        FIELD_REMOVED Query.lost  Int → ∅
          Operations selecting this field can become invalid. (impact: request)
          old.graphql:7:3
          No known operation references this change. Other clients were not evaluated.
        FIELD_TYPE_CHANGED Query.used  Int! → Int
          A non-null guarantee was removed. Check code that consumes the response. (impact: response)
          new.graphql:6:3
          Used

      Dangerous changes (2)
        ENUM_VALUE_ADDED Kind.B
          Clients handling every possible response value may need to handle the new enum value. (impact: response)
          new.graphql:1:15
          No known operation references this change. Other clients were not evaluated.
        FIELD_REMOVED Query.agreed  Int → ∅
          The client agreed. (impact: request)
          old.graphql:3:3
          policy_hook
          No known operation references this change. Other clients were not evaluated.

      Safe changes (2)
        FIELD_ADDED Query.added  ∅ → Int
          Adding a field preserves existing selections.
          new.graphql:3:3
        DEPRECATION_ADDED Query.legacy  ∅ → Old
          This element is deprecated. Migrate its existing uses before it is removed.
          new.graphql:5:3
          Used

      Broken known operations: 1
        Gone
          operations.graphql:2:1
          Field 'gone' doesn't exist on type 'Query'
      Already invalid: Broken, Fixed
      Newly valid: Fixed
      info [policy/unused-allow] The allowance for FIELD_REMOVED at Query.never did not match a change.

      Result: fail
    TEXT
    assert_equal({breaking: 3, dangerous: 2, safe: 2, broken_operations: 1, result: :fail, exit_status: 1}, result.stats)
    refute result.fatal?
    assert_equal ["policy/unused-allow"], result.reportable.map(&:rule_id)
  end

  def test_quiet_text_report
    assert_equal <<~TEXT, compare(OLD, NEW, OPERATIONS, policy: POLICY, quiet: true).render("text")
      Closed world: Only | these.
      Before: old.graphql
      After: new.graphql
      Known operations: 4 (2 already invalid)

      Breaking changes (2)
        FIELD_REMOVED Query.lost  Int → ∅
          Operations selecting this field can become invalid. (impact: request)
          old.graphql:7:3
          No known operation references this change. Other clients were not evaluated.
        FIELD_TYPE_CHANGED Query.used  Int! → Int
          A non-null guarantee was removed. Check code that consumes the response. (impact: response)
          new.graphql:6:3
          Used

      Broken known operations: 1
        Gone
          operations.graphql:2:1
          Field 'gone' doesn't exist on type 'Query'

      Result: fail
    TEXT
    expired = {allow: [{change: "FIELD_REMOVED", coordinate: "Query.a", reason: "Retired", expires: "2026-01-01"}]}
    assert_includes compare("type Query { a: Int }", "type Query { a: Int }", policy: expired, today: "2026-01-02", quiet: true).render("text"),
      "error [policy/expired-allow]"
  end

  def test_reports_each_allowance_that_has_no_effect
    allow = %w[Query.b Query.c].flat_map do |coordinate|
      [{}, {expires: "2026-01-01"}].map { |expires| {change: "FIELD_REMOVED", coordinate: coordinate, reason: "Retired", **expires} }
    end
    result = compare("type Query { a: Int }", "type Query { a: Int }", policy: {allow: allow}, today: "2026-01-02")
    assert_equal ["The allowance for FIELD_REMOVED at Query.b did not match a change.", "The allowance for FIELD_REMOVED at Query.b expired on 2026-01-01.",
      "The allowance for FIELD_REMOVED at Query.c did not match a change.", "The allowance for FIELD_REMOVED at Query.c expired on 2026-01-01."],
      result.diagnostics.map(&:message).sort
  end

  def test_reports_say_when_an_operation_only_uses_the_type_of_a_change
    result = compare("enum E { A B } type Query { a(e: E): Int b: E }", "enum E { A } type Query { a(e: E): Int b: E }",
      "query Literal { a(e: B) } query Return { b } query Variable($e: E) { a(e: $e) }")
    assert_includes result.render("text"), "    Literal, Return (return type), Variable (type-level)\n"
  end

  def test_text_report_of_an_error_that_no_change_explains
    old = "interface N { a: Int } type A implements N { a: Int v: Int } type B implements N { a: Int v: Int } type Query { n: N }"
    old = "#{old} type S { x: Int } type U { x: String }".gsub("v: Int", "v: S")
    result = compare(old, old.sub("v: S", "v: U"), "query Q { n { ... on A { v {\nx } } ... on B { v {\nx } } } }")
    assert_match(/^  Q\n    operations\.graphql:1:1\n    A responsible change could not be identified for every error\.\n    Field 'x' /, result.render("text"))
  end

  def test_text_report_without_changes_or_operations
    result = compare(OLD, OLD)
    assert_equal <<~TEXT, result.render("text")
      Before: old.graphql
      After: old.graphql
      Known operations: 0 (0 already invalid)

      Broken known operations: 0

      Result: pass
    TEXT
    assert_equal({breaking: 0, dangerous: 0, safe: 0, broken_operations: 0, result: :pass, exit_status: 0}, result.stats)

    assert_includes compare(OLD, NEW).render("text"), "    No known operations were provided.\n"
    invalid = Checker.check(config: {version: 1, policy: []})
    assert invalid.fatal?
    assert_equal <<~TEXT, invalid.render("text")
      Known operations: 0 (0 already invalid)

      Broken known operations: 0
      error [core/config-error] policy must be a mapping.

      Result: fail
    TEXT
  end

  def test_markdown_report
    assert_equal <<~'MARKDOWN', compare(OLD, NEW, OPERATIONS, policy: POLICY).render("markdown")
      ## GraphQL schema changes · Fail

      Closed world: Only \| these.

      | Classification | Count |
      |---|---:|
      | Breaking changes | 3 |
      | Dangerous changes | 2 |
      | Safe changes | 2 |
      | Broken known operations | 1 |

      - **policy/unused-allow** The allowance for FIELD\_REMOVED at Query.never did not match a change.

      ### Broken known operations

      - **Gone** (operations.graphql:2:1) Field 'gone' doesn't exist on type 'Query'

      ### Breaking changes

      | Change | Coordinate | Values | Reason | Operations |
      |---|---|---|---|---|
      | FIELD\_REMOVED | Query.gone | Int → ∅ | Operations selecting this field can become invalid. (impact: request) Retired | Gone |
      | FIELD\_REMOVED | Query.lost | Int → ∅ | Operations selecting this field can become invalid. (impact: request) | No known operation references this change. Other clients were not evaluated. |
      | FIELD\_TYPE\_CHANGED | Query.used | Int\! → Int | A non-null guarantee was removed. Check code that consumes the response. (impact: response) | Used |

      ### Dangerous changes

      | Change | Coordinate | Values | Reason | Operations |
      |---|---|---|---|---|
      | ENUM\_VALUE\_ADDED | Kind.B |  | Clients handling every possible response value may need to handle the new enum value. (impact: response) | No known operation references this change. Other clients were not evaluated. |
      | FIELD\_REMOVED | Query.agreed | Int → ∅ | The client agreed. (impact: request) | No known operation references this change. Other clients were not evaluated. |

      <details><summary>Safe changes</summary>

      | Change | Coordinate | Values | Reason | Operations |
      |---|---|---|---|---|
      | FIELD\_ADDED | Query.added | ∅ → Int | Adding a field preserves existing selections.  |  |
      | DEPRECATION\_ADDED | Query.legacy | ∅ → Old | This element is deprecated. Migrate its existing uses before it is removed.  | Used |

      </details>
    MARKDOWN

    assert_equal <<~MARKDOWN, compare(OLD, OLD).render("markdown")
      ## GraphQL schema changes · Pass

      | Classification | Count |
      |---|---:|
      | Breaking changes | 0 |
      | Dangerous changes | 0 |
      | Safe changes | 0 |
      | Broken known operations | 0 |

    MARKDOWN
  end

  def test_compact_report
    assert_equal <<~TEXT, compare(OLD, NEW, OPERATIONS, policy: POLICY).render("compact")
      info [policy/unused-allow] The allowance for FIELD_REMOVED at Query.never did not match a change.
      new.graphql:1:15: warning [change/ENUM_VALUE_ADDED] Kind.B Clients handling every possible response value may need to handle the new enum value. No known operation references this change. (Kind.B)
      new.graphql:3:3: info [change/FIELD_ADDED] Query.added Adding a field preserves existing selections. (Query.added)
      new.graphql:5:3: info [change/DEPRECATION_ADDED] Query.legacy This element is deprecated. Migrate its existing uses before it is removed. (Query.legacy)
      new.graphql:6:3: error [change/FIELD_TYPE_CHANGED] Query.used (Int! → Int) A non-null guarantee was removed. Check code that consumes the response. Known operations: Used. (Query.used)
      old.graphql:3:3: warning [change/FIELD_REMOVED] Query.agreed The client agreed. No known operation references this change. (Query.agreed)
      old.graphql:4:3: info [change/FIELD_REMOVED] Query.gone Operations selecting this field can become invalid. Retired Known operations: Gone. (Query.gone)
      old.graphql:7:3: error [change/FIELD_REMOVED] Query.lost Operations selecting this field can become invalid. No known operation references this change. (Query.lost)
      operations.graphql:2:1: info [change/BROKEN_OPERATION] Gone is no longer valid. Field 'gone' doesn't exist on type 'Query'
    TEXT
  end

  def test_long_values_and_messages_are_cut
    values = lambda do |old, new|
      result = compare("type Query { a(n: String = \"#{old}\"): Int }", "type Query { a(n: String = \"#{new}\"): Int }")
      result.render("compact")[/\((".*)\) Requests/, 1]
    end
    assert_equal "\"#{"x" * 90}\" → \"#{"y" * 101}\"", values.call("x" * 90, "y" * 101)
    assert_equal "\"#{"x" * 90}\" → \"#{"y" * 102}…", values.call("x" * 90, "y" * 102)

    name = "f" * 3000
    result = compare("type Query { #{name}: Int b: Int }", "type Query { b: Int }",
      {"query.graphql" => "query Q { #{name} }", "syntax.graphql" => "query R { b } #{name}"},
      policy: {closed_world: {enabled: true, statement: "y" * 5000}})
    markdown = result.render("markdown")
    assert_includes markdown, "\nClosed world: #{"y" * 4096}…\n"
    assert_includes markdown, "\n- **Q** (query.graphql:1:1) #{"Field '#{name}".slice(0, 2048)}…\n"
    syntax_error = result.diagnostics.find { |item| item.rule_id == "core/syntax-error" }.message
    assert_operator syntax_error.bytesize, :>, 2048
    assert_equal syntax_error.slice(0, 2048), markdown[/^- \*\*core\/syntax-error\*\* \(syntax\.graphql:1:15\) (.*)…$/, 1].delete("\\")
  end

  def test_markdown_is_complete_up_to_a_size_that_leaves_room_for_a_note
    ["", "added: Int"].each do |safe|
      markdown = ->(length) { compare(LONG_VALUE % ["", ""], LONG_VALUE % ["x" * length, safe]).render("markdown") }
      others = markdown.call(1).bytesize - 1
      complete = markdown.call(COMPLETE_SIZE - others)
      assert_equal COMPLETE_SIZE, complete.bytesize
      refute_includes complete, "omitted"
      cut = markdown.call(COMPLETE_SIZE - others + 1)
      assert_includes cut, "\n\n1 changes and 0 diagnostics or operations omitted.\n"
      assert_equal safe.empty?, !cut.include?("</details>")
    end
  end

  def test_markdown_starts_a_table_only_with_room_for_more_than_its_heading
    markdown = ->(length, safe) { compare(LONG_VALUE % ["", ""], LONG_VALUE % ["x" * length, safe]).render("markdown") }
    room = 40 + ["<details><summary>Safe changes</summary>", "</details>", "| Change | Coordinate | Values | Reason | Operations |"].sum(&:bytesize)
    length = COMPLETE_SIZE - room - (markdown.call(1, "").bytesize - 1)
    tables = [length, length + 1].map do |size|
      report = markdown.call(size, "added: Int also: Int")
      assert_includes report, "\n\n2 changes and 0 diagnostics or operations omitted.\n"
      report.include?("<details>")
    end
    assert_equal [true, false], tables
  end

  def test_markdown_shares_its_room_between_broken_operations_and_changes
    fields = Array.new(900) { |number| "field#{number}: Int" }
    documents = Array.new(900) { |number| ["query#{number}.graphql", "query Q#{number} { field#{number} }"] }.to_h
    markdown = compare("type Query { b: Int #{fields.join(" ")} }", "type Query { b: Int }", documents).render("markdown")
    operations, changes = markdown.scan(/^- \*\*Q/).size, markdown.scan(/^\| FIELD/).size
    assert_operator markdown.index("### Broken known operations"), :<, markdown.index("### Breaking changes")
    assert_includes markdown, "\n\n#{900 - changes} changes and #{900 - operations} diagnostics or operations omitted.\n"
    halves = markdown.split("### Breaking changes").map(&:bytesize)
    assert_in_delta 30_000, halves.first, 500
    assert_in_delta 30_000, halves.last, 500
  end

  def test_markdown_keeps_every_change_when_only_the_operations_or_diagnostics_are_many
    old, new = "type Query { a: Int b: Int c: Int d(e: Int): Int }", "type Query { b: Int c: Int! d(e: Int f: Int): Int g: Int }"
    documents = Array.new(1500) { |number| ["query#{number}.graphql", "query Q#{number} { a }"] }.to_h
    markdown = compare(old, new, documents).render("markdown")
    assert_includes markdown, "\n\n0 changes and #{1500 - markdown.scan(/^- \*\*Q/).size} diagnostics or operations omitted.\n"
    assert_operator markdown.bytesize, :>, 59_000

    documents = Array.new(40) { |number| ["query#{number}.graphql", "query Q { b } #{"f" * 2100}"] }.to_h
    markdown = compare(old, new, documents).render("markdown")
    assert_includes markdown, "\n\n0 changes and #{40 - markdown.scan(/^- \*\*core/).size} diagnostics or operations omitted.\n"
  end

  def test_markdown_names_a_few_operations_and_errors
    documents = Array.new(7) { |number| ["query#{number}.graphql", "query Q#{number} { a }"] }.to_h
    markdown = compare("type Query { a: Int b: Int }", "type Query { b: Int }", documents).render("markdown")
    assert_includes markdown, " | Q0, Q1, Q2, Q3, Q4 and 2 more |\n"

    fields = ("c".."i").map { |name| "#{name}: Int" }.join(" ")
    markdown = compare("type Query { b: Int #{fields} }", "type Query { b: Int }", "query Q { c d e f g h i }").render("markdown")
    assert_match(/^- \*\*Q\*\* \(operations\.graphql:1:1\) Field 'c' [^·]+( · Field '[d-g]' [^·]+){4} and 2 more$/, markdown)
  end

  def test_markdown_counts_the_operations_and_diagnostics_that_it_leaves_out
    name = "f" * 2100
    documents = Array.new(35) { |number| ["query#{number}.graphql", "query Q#{number} { #{name} }"] }.to_h
    syntax_errors = Array.new(3) { |number| ["syntax#{number}.graphql", "query R { b } #{name}"] }.to_h
    markdown = compare("type Query { #{name}: Int b: Int }", "type Query { b: Int }", documents.merge(syntax_errors)).render("markdown")
    shown = markdown.scan(/^- \*\*(Q|core)/).size
    assert_operator shown, :>, 20
    assert_includes markdown, "\n\n0 changes and #{38 - shown} diagnostics or operations omitted.\n"
  end

  def test_annotations_of_removals_point_to_the_new_schema_when_the_old_one_comes_from_git
    in_repository("a.graphql" => "type Query { a: T }", "b.graphql" => "type T { b: Int c: Int }", "c.graphql" => "type Lost { c: Int }") do
      File.write("a.graphql", "\n\ntype Query { a: T }")
      File.write("b.graphql", "\ntype T { c: Int }")
      File.write("schema.graphql", "schema { query: Query }")
      result = Checker.check(old: ["git:HEAD:a.graphql", "git:HEAD:b.graphql", "c.graphql"], new: ["a.graphql", "b.graphql", "schema.graphql"],
        config: {version: 1})
      github = result.render("github").lines.map { |line| line[/(?<=file=)[^,]*,line=\d+/] + line[/( Original location: \S+)?$/] }
      assert_equal ["b.graphql,line=2 Original location: b.graphql@HEAD:1.", "c.graphql,line=1"], github

      result = Checker.check(old: "git:HEAD:{a,b,c}.graphql", new: ["a.graphql", "b.graphql", "schema.graphql"], config: {version: 1})
      github = result.render("github").lines.map { |line| line[/(?<=file=)[^,]*,line=\d+/] + line[/( Original location: \S+)?$/] }
      assert_equal ["b.graphql,line=2 Original location: b.graphql@HEAD:1.", "schema.graphql,line=1 Original location: c.graphql@HEAD:1."], github
    end
  end

  def test_a_change_in_a_file_that_both_schemas_read_from_git_has_no_other_location
    in_repository("a.graphql" => "type Query { id: ID }", "b.graphql" => "extend type Query implements Node interface Node { id: ID }") do
      result = Checker.check(old: "git:HEAD:a.graphql", new: ["git:HEAD:a.graphql", "git:HEAD:b.graphql"], config: {version: 1})
      line = result.render("compact").lines.grep(/IMPLEMENTED_INTERFACE_ADDED/).fetch(0)
      assert_match(/\Aa\.graphql@HEAD:1:1: /, line)
      refute_includes line, "Original location"
    end
  end

  def test_changes_of_schemas_without_a_location_are_reported
    Dir.mktmpdir("graphql-change-reports") do |directory|
      paths = ["type Query { a: Int b: Int }", "type Query { b: Int }"].map.with_index do |sdl, index|
        File.join(directory, "#{index}.json").tap { |path| File.write(path, GraphQL::Schema.from_definition(sdl).to_json) }
      end
      result = Checker.check(old: paths.first, new: paths.last, config: {version: 1})
      assert_includes result.render("compact").lines, "error [change/FIELD_REMOVED] Query.a Operations selecting this field can become invalid. (Query.a)\n"
      assert_includes result.render("text"), "  FIELD_REMOVED Query.a  Int → ∅\n    Operations selecting this field can become invalid. (impact: request)\n    No known"
    end
  end

  private

  def in_repository(files)
    Dir.mktmpdir("graphql-change-reports") do |directory|
      Dir.chdir(directory) do
        files.each { |name, text| File.write(name, text) }
        [%w[init -q], %w[add .], %w[-c user.name=Test -c user.email=test@example.com commit -qm Schema]].each do |arguments|
          output, status = Open3.capture2e("git", *arguments)
          assert status.success?, output
        end
        yield
      end
    end
  end

  def compare(old, new, operations = nil, **config)
    Dir.mktmpdir("graphql-change-reports") do |directory|
      Dir.chdir(directory) do
        File.write("old.graphql", old)
        File.write("new.graphql", new)
        operations = {"operations.graphql" => operations} if operations.is_a?(String)
        operations&.each { |name, text| File.write(name, text) }
        Checker.check(old: "old.graphql", new: old.equal?(new) ? "old.graphql" : "new.graphql",
          documents: operations&.keys, config: {version: 1, **config})
      end
    end
  end
end
