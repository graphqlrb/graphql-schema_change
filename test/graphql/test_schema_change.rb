# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "json"
require "timeout"

class TestSchemaChange < Minitest::Test
  Checker = GraphQL::SchemaChange

  def test_reports_weaker_response_guarantees_without_invalidating_operations
    result = compare("type Query { label: [String!]! }", "type Query { label: [String]! }", "query Labels { label }")
    assert_equal 1, result.exit_status
    assert_empty result.broken_operations
    change = result.changes.fetch(0)
    assert_equal ["FIELD_TYPE_CHANGED", "Query.label", :breaking, [:response]], [
      change.type, change.coordinate, change.classification, change.impacts
    ]
    assert_equal "[String!]!", change.old_value
    assert_equal "[String]!", change.new_value
    assert_equal "Labels", change.related_operations.first.fetch(:operation)
  end

  def test_input_and_output_type_wrappers_have_opposite_variance
    assert Checker::TypeRefCompat.output_safe?("[[Int]]", "[[Int!]!]!")
    refute Checker::TypeRefCompat.output_safe?("[[Int!]!]!", "[[Int]]")
    assert Checker::TypeRefCompat.input_safe?("[[Int!]!]!", "[[Int]]")
    refute Checker::TypeRefCompat.input_safe?("[[Int]]", "[[Int!]!]!")
    refute Checker::TypeRefCompat.output_safe?("[Int]", "Int")
    refute Checker::TypeRefCompat.input_safe?("ID", "Int")
  end

  def test_distinguishes_enum_input_and_output_usage
    old = "enum In { A } enum Out { A B } type Query { value(arg: In): Out }"
    new = "enum In { A B } enum Out { A } type Query { value(arg: In): Out }"
    changes = compare(old, new).changes.to_h { |change| [change.type, change] }
    assert_equal [:input, :safe, []], change_profile(changes.fetch("ENUM_VALUE_ADDED"))
    assert_equal [:output, :dangerous, [:response]], change_profile(changes.fetch("ENUM_VALUE_REMOVED"))
    changes = compare(old, new, policy: {classification_profile: "conservative"}).changes
    assert_equal %i[dangerous breaking], changes.map(&:classification)
  end

  def test_a_union_that_no_field_returns_can_be_named_in_a_fragment
    old = "type Query { a: A } type A { b: Int } type B { b: Int } union U = A | B union V = B"
    result = compare(old, "type Query { a: A } type A { b: Int } type B { b: Int }")
    assert_equal({"U" => :breaking, "V" => :safe}, result.changes.to_h { |change| [change.coordinate, change.classification] })
  end

  def test_unreachable_types_downgrade_without_an_operation_corpus
    old = "type Query { active: String } type Private { key: String }"
    new = "type Query { active: String }"
    assert_equal :safe, compare(old, new).changes.fetch(0).classification
    assert_equal :breaking, compare(old, new, policy: {unreachable: "keep"}).changes.fetch(0).classification
  end

  def test_normalizes_default_values_and_tracks_omitted_arguments
    old = "input Filter { a: Float b: Int } type Query { count(filter: Filter = {b: 2, a: 1}, first: Int = 10): Int }"
    new = "input Filter { a: Float b: Int } type Query { count(filter: Filter = {a: 1.0, b: 2}, first: Int = 20): Int }"
    result = compare(old, new, "query UsesDefault { count } query SuppliesValue { count(first: 5) }")
    change = result.changes.fetch(0)
    assert_equal 1, result.changes.length
    assert_equal "ARGUMENT_DEFAULT_VALUE_CHANGED", change.type
    assert_equal "Query.count(first:)", change.coordinate
    assert_equal [:behavior], change.impacts
    assert_equal ["UsesDefault"], change.related_operations.map { |operation| operation.fetch(:operation) }
  end

  def test_links_removed_field_in_a_shared_fragment
    old = "type Query { user: User } type User { id: ID old: String }"
    new = "type Query { user: User } type User { id: ID }"
    result = compare(old, new, {
      "query.graphql" => "query UsesFragment { user { ...Shared } }",
      "fragment.graphql" => "fragment Shared on User { old }",
      "invalid.graphql" => "query AlreadyInvalid { missing }"
    })
    assert_equal 1, result.exit_status
    assert_equal 1, result.broken_operations.length
    assert_equal 1, result.documents.fetch(:invalid_before)
    change = result.changes.fetch(0)
    assert_equal "FIELD_REMOVED", change.type
    assert_equal ["Shared"], change.related_operations.fetch(0).fetch(:fragment_chain)
    assert_equal "UsesFragment", change.broken_operations.fetch(0).fetch(:operation)
  end

  def test_links_required_argument_addition
    result = compare("type Query { user: ID }", "type Query { user(id: ID!): ID }", "query User { user }")
    change = result.changes.fetch(0)
    assert_equal :breaking, change.classification
    assert_equal "Query.user(id:)", change.coordinate
    assert_equal "User", change.broken_operations.fetch(0).fetch(:operation)
  end

  def test_links_input_types_reachable_from_a_variable
    old = "input Outer { inner: Inner } input Inner { key: String } type Query { value(input: Outer): Int }"
    new = "input Outer { inner: Inner } input Inner { key: String! } type Query { value(input: Outer): Int }"
    result = compare(old, new, 'query Q($outer: Outer) { value(input: $outer) }')
    assert_empty result.broken_operations
    assert_equal "type_level", result.changes.fetch(0).related_operations.fetch(0).fetch(:match)
  end

  def test_detects_one_of_and_reports_preexisting_document_syntax_as_warning
    old = "input Choice { a: Int b: Int } type Query { value(choice: Choice): Int }"
    new = "input Choice @oneOf { a: Int b: Int } type Query { value(choice: Choice): Int }"
    result = compare(old, new, {"broken.graphql" => "query Q { value(choice: {a: 1, b: 2}) }", "syntax.graphql" => "{"})
    assert_equal "INPUT_OBJECT_ONE_OF_ADDED", result.changes.fetch(0).type
    assert_equal "Q", result.changes.fetch(0).broken_operations.fetch(0).fetch(:operation)
    assert_equal :warning, result.diagnostics.find { |diagnostic| diagnostic.rule_id == "core/syntax-error" }.severity
  end

  def test_undefined_one_of_variable_is_reported_as_preexisting_invalidity
    old = "input Choice { a: Int } type Query { use(choice: Choice): Int }"
    new = "input Choice @oneOf { a: Int } type Query { use(choice: Choice): Int }"
    result = compare(old, new, "query Q { use(choice: {a: $unknown}) }")
    assert_equal 1, result.exit_status
    assert_equal 1, result.documents.fetch(:invalid_before)
    assert_empty result.broken_operations
  end

  def test_unmatched_operation_corpus_never_downgrades_by_default
    result = compare("type Query { a: Int b: Int }", "type Query { b: Int }", "query Q { b }")
    assert result.changes.fetch(0).breaking?
    assert_empty result.changes.fetch(0).related_operations
    assert_match(/no known operation/i, result.render("text"))
  end

  def test_closed_world_requires_a_statement_and_a_usable_operation_corpus
    old = "type Query { a: Int b: Int }"
    new = "type Query { b: Int }"
    assert_equal 2, compare(old, new, policy: {closed_world: {enabled: true}}).exit_status
    policy = {closed_world: {enabled: true, statement: "All queries are persisted."}}
    result = compare(old, new, "query Q { b }", policy: policy)
    assert_equal :dangerous, result.changes.fetch(0).classification
    assert_equal "Operations selecting this field can become invalid. No reference was found in the declared closed set of operations.",
      result.changes.fetch(0).reason
    assert_empty result.diagnostics
    assert_equal "All queries are persisted.", JSON.parse(result.to_json).fetch("closed_world")
    result = compare(old, new, policy: policy)
    assert result.changes.fetch(0).breaking?
    assert_includes result.diagnostics.map(&:rule_id), "policy/empty-closed-world"
  end

  def test_overrides_precede_allow_and_expired_allow_is_an_error
    old = "type Query { drop: Int keep: Int }"
    new = "type Query { keep: Int }"
    allowance = {change: "FIELD_REMOVED", coordinate: "Query.*", reason: "The client was retired", expires: "2026-06-01"}
    config = {today: "2026-06-01", policy: {allow: [allowance]}}
    result = compare(old, new, "query UsesDrop { drop }", **config)
    assert_equal 0, result.exit_status
    assert_equal :allowed, result.changes.fetch(0).policy.fetch(:result)
    assert_equal 1, compare(old, new, "query UsesDrop { drop }",
      today: "2026-06-01", policy: {allow: [allowance], fail_on_broken_operations: "always"}).exit_status
    result = compare(old, new, today: "2026-06-02", policy: {allow: [allowance]})
    assert_equal 1, result.exit_status
    assert_equal ["policy/expired-allow"], result.diagnostics.map(&:rule_id)

    config[:policy][:overrides] = [{change: "FIELD_*", classification: "ignore"}]
    result = compare(old, new, **config)
    assert_equal :ignored, result.changes.fetch(0).policy.fetch(:result)
    assert_empty JSON.parse(result.to_json).fetch("changes")
  end

  def test_allows_deprecated_removals_only_old_enough
    old = 'type Query { remove: Int @deprecated(reason: "2026-06-01") keep: Int }'
    new = "type Query { keep: Int }"
    policy = {allow_removal_of_deprecated: {min_days: 30}}
    assert_equal 1, compare(old, new, today: "2026-06-30", policy: policy).exit_status
    assert_equal 0, compare(old, new, today: "2026-07-01", policy: policy).exit_status
  end

  def test_allows_deprecated_removals_without_a_date_only_when_none_is_asked_for
    removal = ->(field, setting) do
      compare("type Query { remove: Int #{field} keep: Int }", "type Query { keep: Int }", today: "2026-07-01",
        policy: {allow_removal_of_deprecated: setting}).exit_status
    end
    assert_equal 0, removal.('@deprecated(reason: "Unused")', true)
    assert_equal 1, removal.("", true)
    assert_equal 1, removal.('@deprecated(reason: "Unused")', {min_days: 0})
    assert_equal 1, removal.('@deprecated(reason: "2026-02-31")', {min_days: 0})
    assert_equal 0, removal.('@deprecated(reason: "2026-07-01")', {min_days: 0})
    assert_equal 1, removal.('@deprecated(reason: "2026-06-01")', false)
    assert_equal 1, compare("type Query { a: Int @deprecated b: Int }", "type Query { b: Int }").exit_status
    assert_equal 1, compare("type Query { a: Int @deprecated }", "type Query { a: String @deprecated }",
      policy: {allow_removal_of_deprecated: true}).exit_status
  end

  def test_an_override_can_be_limited_to_a_coordinate
    result = compare("type Query { a: Int b: Int c: Int }", "type Query { c: Int }",
      policy: {overrides: [{change: "FIELD_REMOVED", coordinate: "Query.a", classification: "safe"}]})
    assert_equal %i[safe breaking], result.changes.map(&:classification)
  end

  def test_broken_operations_can_be_left_out_of_the_result
    result = compare("type Query { a: Int b: Int }", "type Query { b: Int }", "query A { a }",
      policy: {fail_on: [], fail_on_broken_operations: false})
    assert_equal [0, :allowed], [result.exit_status, result.broken_operations.fetch(0).dig(:policy, :result)]
  end

  def test_the_last_matching_override_decides_and_can_be_limited_to_impacts
    old = "type Query { a: Int! b: Int }"
    new = "type Query { a: Int b: String }"
    overrides = [{change: "FIELD_TYPE_CHANGED", classification: "safe"},
      {change: "FIELD_*", impacts: ["response"], classification: "dangerous"}]
    changes = compare(old, new, policy: {overrides: overrides}).changes
    assert_equal [["Query.a", :dangerous, :warn], ["Query.b", :safe, :pass]],
      changes.map { |change| [change.coordinate, change.classification, change.policy.fetch(:result)] }
    assert_equal 1, compare(old, new, policy: {overrides: overrides, fail_on: %w[breaking dangerous]}).exit_status
  end

  def test_an_unused_allowance_is_only_a_hint
    allow = [{change: "FIELD_REMOVED", coordinate: "Query.gone", reason: "Retired"},
      {change: "FIELD_REMOVED", coordinate: "Query.a", reason: "Retired"}]
    result = compare("type Query { a: Int b: Int }", "type Query { b: Int }", policy: {allow: allow})
    assert_equal 0, result.exit_status
    assert_equal [["policy/unused-allow", :info]], result.diagnostics.map { |item| [item.rule_id, item.severity] }
    assert_empty compare("type Query { a: Int b: Int }", "type Query { b: Int }", policy: {allow: allow.last(1)}).diagnostics
  end

  def test_rejects_policies_that_would_allow_more_than_they_say
    allowance = {change: "FIELD_REMOVED", coordinate: "Query.a", reason: "Retired"}
    [
      {allow: [allowance.merge(change: "FIELD_*")]},
      {allow: [allowance.merge(change: "FIELD_REMOVD")]},
      {allow: [allowance.merge(reason: " ")]},
      {allow: [allowance.reject { |key, _| key == :reason }]},
      {allow: [allowance.reject { |key, _| key == :coordinate }]},
      {allow: [allowance.merge(expires: "soon")]},
      {allow_removal_of_deprecated: {min_days: -1}},
      {allow_removal_of_deprecated: {}},
      {overrides: [{change: "FEILD_*", classification: "safe"}]},
      {overrides: [{change: "FIELD_REMOVED", classification: "harmless"}]},
      {overrides: [{change: "FIELD_REMOVED", impacts: ["requests"], classification: "safe"}]}
    ].each do |policy|
      assert_equal 2, compare("type Query { a: Int b: Int }", "type Query { b: Int }", policy: policy).exit_status, policy
    end
  end

  def test_aliases_select_the_fragment_that_an_operation_imports
    broken = %w[one two].map do |directory|
      with_files("old.graphql" => "type Query { a: Int b: Int }", "new.graphql" => "type Query { a: Int }",
        "q.gql" => "#import \"~/bits.gql\"\nquery Q { ...Bits }") do
        {"one" => "a", "two" => "b"}.each do |name, field|
          Dir.mkdir(name)
          File.write("#{name}/bits.gql", "fragment Bits on Query { #{field} }")
        end
        documents = {include: ["**/*.gql"], aliases: {"~" => directory}}
        Checker.check(config: {version: 1, old: "old.graphql", new: "new.graphql", documents: documents})
          .broken_operations.map { |operation| operation.fetch(:operation) }
      end
    end
    assert_equal [false, true], broken.map { |names| names.include?("Q") }
  end

  def test_says_which_setting_is_invalid
    allowance = {change: "FIELD_REMOVED", coordinate: "Query.a", reason: "Retired"}
    {
      {policy: []} => "policy must be a mapping.",
      {policy: {fail_on: "breaking"}} => "policy.fail_on must be an array.",
      {policy: {allow: [1]}} => "policy.allow must be a mapping.",
      {policy: {allow: [allowance.merge(change: 1)]}} => "policy.allow.change must be a non-empty string.",
      {policy: {allow: [allowance.merge(change: "FIELD_*")]}} => "policy.allow.change doesn't match a known change type.",
      {policy: {allow: [allowance.merge(note: "x")]}} => "Unknown setting policy.allow.note.",
      {policy: {overrides: [{classification: "safe"}]}} => "policy.overrides.change must be a non-empty string.",
      {policy: {overrides: [{change: "FIELD_*", classification: "none"}]}} =>
        'policy.overrides.classification must be one of "breaking", "dangerous", "safe", "ignore".',
      {policy: {applied_directives: {track: [1]}}} => "policy.applied_directives.track must contain directive names.",
      {policy: {applied_directives: {track: ["@tag"]}}} => "policy.applied_directives.track must contain directive names.",
      {policy: {closed_world: true}} => "policy.closed_world must be a mapping.",
      {documents: {include: [], only: []}} => "Unknown setting documents.only.",
      {documents: {include: "a.graphql"}} => "documents.include must be an array of non-empty paths.",
      {documents: {exclude: [1]}} => "documents.exclude must be an array of non-empty paths.",
      {documents: {include: [""]}} => "documents.include must be an array of non-empty paths.",
      {old: {sources: ["a.graphql"], path: "b"}} => "Unknown setting old.path.",
      {old: {prelude: []}} => "A schema source is required.",
      {old: {skip_checks: []}} => "A schema source is required.",
      {old: {emit_generated_sdl: "a.graphql"}} => "A schema source is required."
    }.each do |config, message|
      with_files("query.graphql" => "type Query { a: Int }") do
        result = Checker.check(config: {version: 1, old: "query.graphql", new: "query.graphql", **config})
        assert_equal [2, [message]], [result.exit_status, result.diagnostics.map(&:message).uniq], config
        assert result.diagnostics.all?(&:fatal?), config
      end
    end
  end

  def test_reports_the_errors_of_both_schemas
    result = compare("type Query { a: Missing }", "type Query { a: Lost }")
    assert_equal ["Unknown type `Missing`.", "Unknown type `Lost`."], result.diagnostics.map(&:message)
  end

  def test_an_exception_is_an_internal_error
    Checker.policy_hook { |change, _| raise "cannot decide" if change.coordinate == "Query.undecided" }
    result = compare("type Query { undecided: Int b: Int }", "type Query { b: Int }")
    assert_equal [3, ["core/internal-error"], "cannot decide"], [result.exit_status, result.diagnostics.map(&:rule_id), result.internal_error.message]
    assert result.diagnostics.fetch(0).fatal?
    assert_match(/\AInternal error: cannot decide\. .*graphql-schema_change #{Checker::VERSION}/, result.diagnostics.fetch(0).message)
  end

  def test_reads_the_settings_of_a_schema
    with_files(
      "old.graphql" => "type Query { a: Tag b: Int }", "new.graphql" => "type Query { a: Tag }",
      "old_prelude.graphql" => "scalar Tag scalar Old directive @old on FIELD", "new_prelude.graphql" => 'scalar Tag "Added." scalar New',
      "union.graphql" => "type Query { a: Tag } scalar Tag union Empty"
    ) do
      result = Checker.check(config: {version: 1, old: {sources: ["old.graphql"], prelude: ["old_prelude.graphql"]},
                                      new: {sources: ["new.graphql"], prelude: ["new_prelude.graphql"]}})
      assert_equal ["Query.b"], result.changes.map(&:coordinate), result.diagnostics.map(&:message)

      check = ->(skip_checks) { Checker.check(config: {version: 1, old: "union.graphql", new: {sources: "union.graphql", skip_checks: skip_checks}}) }
      assert_equal 2, check.call([]).exit_status
      skipped = Checker.check(config: {version: 1, old: {sources: "union.graphql", skip_checks: ["TS-07"]}, new: {sources: "union.graphql", skip_checks: ["TS-07"]}})
      assert_equal ["Schema check TS-07 was skipped."], skipped.diagnostics.map(&:message).uniq
    end
  end

  def test_reads_revisions_of_the_configured_repository
    with_files("schema.graphql" => "type Query { a: Int }") do |directory|
      [%w[init -q], %w[add .], %w[-c user.name=Test -c user.email=test@example.com commit -qm Schema]].each do |arguments|
        assert system("git", *arguments)
      end
      result = Dir.chdir(Dir.tmpdir) do
        Checker.check(old: "git:HEAD:schema.graphql", new: File.join(directory, "schema.graphql"), config: {version: 1, git: {repository: directory}})
      end
      assert_equal 0, result.exit_status, result.diagnostics.map(&:message)
    end
  end

  def test_loads_extensions_before_it_decides
    with_files("schema.graphql" => "type Query { a: Int }", "extension.rb" => "puts 'The extension runs.'") do
      assert_output("The extension runs.\n") do
        Checker.check(old: "schema.graphql", new: "schema.graphql", config: {version: 1, require: ["./extension.rb"]})
      end
    end
  end

  def test_documents_can_be_included_and_excluded
    with_files("schema.graphql" => "type Query { a: Int }", "a.gql" => "query A { a }", "b.gql" => "query B { a }") do
      check = ->(documents) { Checker.check(old: "schema.graphql", new: "schema.graphql", config: {version: 1, documents: documents}) }
      assert_equal 2, check.call({include: ["*.gql"]}).documents.fetch(:count)
      assert_equal 1, check.call({include: ["*.gql"], exclude: ["b.*"]}).documents.fetch(:count)
    end
  end

  def test_unresolved_fragments_make_an_operation_invalid_with_both_schemas
    result = compare("type Query { a: Int b: Int }", "type Query { b: Int }", "query A { b ...Missing } query B { b } fragment Unused on Query { a }")
    assert_equal [2, 1, ["A"], []], [
      *result.documents.values_at(:count, :invalid_before),
      *result.documents.values_at(:invalid_before_operations, :newly_valid).map { |entries| entries.map { |entry| entry.fetch(:operation) } }
    ]
    assert_empty result.broken_operations
  end

  def test_an_operation_that_takes_too_long_to_validate_is_unverified
    schema = "type Query { a: Int b: Int }"
    policy = {closed_world: {enabled: true, statement: "All queries are persisted."}}
    result = compare(schema, "type Query { a: Int } type Slow { a: Int }", "query A { a }", policy: policy)
    assert_equal [["A"], 0, 0], [result.documents.fetch(:unverified).map { |entry| entry.fetch(:operation) },
      *result.documents.values_at(:still_valid, :invalid_before)]
    assert_equal ["core/validation-timeout", "policy/incomplete-closed-world"], result.diagnostics.map(&:rule_id).sort
    assert_equal :breaking, result.changes.find { |change| change.type == "FIELD_REMOVED" }.classification
    assert_empty result.broken_operations
    assert_includes result.render("text"), "Unverified: A\n"
  end

  def test_counts_operations_that_were_invalid_before
    operations = "query Fixed { new } query Broken { missing } query Valid { a }"
    documents = compare("type Query { a: Int }", "type Query { a: Int new: Int }", operations).documents
    names = ->(key) { documents.fetch(key).map { |entry| entry.fetch(:operation) } }
    assert_equal [3, 2, 1], documents.values_at(:count, :invalid_before, :still_valid)
    assert_equal ["Broken", "Fixed"], names.(:invalid_before_operations).sort
    assert_equal ["Fixed"], names.(:newly_valid)
  end

  def test_ignores_untracked_directives_and_detects_tracked_applications
    old = 'directive @visibility(role: String) on FIELD_DEFINITION type Query { a: Int @visibility(role: "public") }'
    new = 'directive @visibility(role: String) on FIELD_DEFINITION type Query { a: Int @visibility(role: "private") }'
    assert_empty compare(old, new).changes
    change = compare(old, new, policy: {applied_directives: {track: ["visibility"], classification: "dangerous"}}).changes.fetch(0)
    assert_equal "APPLIED_DIRECTIVE_ARGUMENT_CHANGED", change.type
    assert_nil change.coordinate
    assert_equal "Query.a", change.subject.fetch(:target)
    assert_equal [:behavior], change.impacts
  end

  def test_repeating_directives_preserve_the_order_of_applications
    old = 'directive @order(key: String) repeatable on FIELD_DEFINITION type Query { a: Int @order(key: "first") @order(key: "second") }'
    new = 'directive @order(key: String) repeatable on FIELD_DEFINITION type Query { a: Int @order(key: "second") @order(key: "first") }'
    policy = {applied_directives: {track: ["order"], classification: "dangerous"}}
    changes = compare(old, new, policy: policy).changes
    assert_equal ["APPLIED_DIRECTIVE_ARGUMENT_CHANGED"] * 2, changes.map(&:type)
    assert_equal [0, 1], changes.map { |change| change.subject.fetch(:index) }
    assert_equal changes.map(&:new_value).reverse, changes.map(&:old_value)
  end

  def test_closed_world_does_not_downgrade_when_a_known_document_could_not_be_parsed
    old = "type Query { a: Int b: Int }"
    new = "type Query { b: Int }"
    policy = {closed_world: {enabled: true, statement: "All queries are persisted."}}
    result = compare(old, new, {"usable.graphql" => "query B { b }", "unusable.graphql" => "{"}, policy: policy)
    assert result.changes.fetch(0).breaking?
    assert_includes result.diagnostics.map(&:rule_id), "policy/incomplete-closed-world"
  end

  def test_an_expression_in_a_template_may_select_a_removed_field
    old = "type Query { a: Int b: Int }"
    new = "type Query { b: Int }"
    policy = {closed_world: {enabled: true, statement: "All queries are persisted."}}
    outcome = lambda do |template|
      result = compare(old, new, {"b.graphql" => "query B { b }", "a.js" => "\n#{template}"}, policy: policy)
      [result.changes.fetch(0).classification, result.diagnostics.map(&:rule_id).sort]
    end
    assert_equal [:dangerous, []], outcome.("gql`query A { b }`")
    assert_equal [:breaking, %w[core/limited-input policy/incomplete-closed-world]], outcome.("gql`query A { ${A}(x: 1) }`")
    assert_equal [:breaking, %w[policy/incomplete-closed-world]], outcome.("gql`query A { b ${A} }`")
  end

  def test_the_relay_compiler_may_add_a_removed_field
    old = "type Query { a: A node(id: ID!): A b: Int } type A { id: ID a: Int ids: Int }"
    policy = {closed_world: {enabled: true, statement: "All queries are persisted."}}
    outcome = lambda do |tag, removed|
      result = compare(old, old.sub(removed, ""), {"a.js" => "#{tag}`query A { a { a } }`"}, policy: policy)
      result.changes.to_h { |change| [change.coordinate, change.classification] }
    end
    assert_equal({"A.id" => :dangerous}, outcome.("gql", "id: ID "))
    assert_equal({"A.id" => :breaking}, outcome.("graphql", "id: ID "))
    assert_equal({"Query.node" => :breaking}, outcome.("graphql", "node(id: ID!): A"))
    assert_equal({"A.ids" => :dangerous}, outcome.("graphql", "ids: Int"))
  end

  def test_checks_the_other_templates_of_a_file_with_one_that_cannot_be_read
    result = compare("type Query { a: Int b: Int }", "type Query { b: Int }", {"a.js" => "\ngql`{ ${A}(x: 1) }`; gql`query B { a }`"})
    assert_equal [["B"], []], [result.broken_operations.map { |entry| entry[:operation] }, result.documents[:unverified]]
    assert_match(%r{a definition\.\n    \S*/a\.js:2:5\n}, result.render("text"))
    assert_match(%r{^- \*\*core/limited-input\*\* \(\S*/a\.js:2:5\) This template}, result.render("markdown"))
  end

  def test_locates_a_change_of_a_root_type
    explicit = "schema { query: Q mutation: M }\ntype Q { a: Int }\ntype M { a: Int }\ntype N { a: Int }"
    implicit = "type Query { a: Int }\ntype Mutation { a: Int }"
    {
      [explicit, explicit.sub("mutation: M", "mutation: N")] => [["old.graphql", 1], ["new.graphql", 1]],
      [explicit, explicit.sub("mutation: M", "")] => [["old.graphql", 1], nil],
      [explicit.sub("mutation: M", ""), explicit] => [nil, ["new.graphql", 1]],
      [implicit, "type Query { a: Int }"] => [["old.graphql", 2], nil],
      ["type Query { a: Int }", implicit] => [nil, ["new.graphql", 2]]
    }.each do |(old, new), locations|
      change = compare(old, new).changes.find { |item| item.type.start_with?("ROOT_OPERATION_TYPE_") }
      assert_equal locations, [change.old_location, change.new_location].map { |item| item && [File.basename(item.path), item.line] }, [old, new]
    end
  end

  def test_the_position_of_a_type_comes_from_the_schema_that_has_the_element
    schema = "directive @tag on ENUM directive @other on ENUM enum E%s { %s } type Query { %s }"
    output, both = "e: E", "e: E f(e: E): Int"
    {
      [["", "A", output], [" @tag", "A", both]] => ["APPLIED_DIRECTIVE_ADDED", :both],
      [[" @tag", "A", output], ["", "A", both]] => ["APPLIED_DIRECTIVE_REMOVED", :output],
      [["", "A B", output], ["", "A", both]] => ["ENUM_VALUE_REMOVED", :output],
      [["", "A", output], ["", "A B", both]] => ["ENUM_VALUE_ADDED", :both]
    }.each do |(old, new), expected|
      changes = compare(schema % old, schema % new, policy: {applied_directives: {track: ["tag"]}}).changes
      change = changes.find { |item| item.type == expected.first }
      assert_equal expected, [change&.type, change&.position], [old, new]
    end
    removed = compare(schema % ["", "A", output], "type Query { a: Int }").changes.find { |item| item.type == "TYPE_REMOVED" }
    assert_equal :output, removed.position
  end

  def test_a_removed_enum_value_is_classified_by_its_old_position
    result = compare("enum E { A B } type Query { a(e: E): Int }", "enum E { A } type Query { a: E }")
    assert_equal [:breaking, [:request]], result.changes.find { |change| change.type == "ENUM_VALUE_REMOVED" }.then { |change| [change.classification, change.impacts] }
  end

  def test_a_directive_argument_is_classified_by_the_locations_it_had
    result = compare("directive @d(n: Int) on FIELD | OBJECT type Query { a: Int }", "directive @d on OBJECT type Query { a: Int }")
    assert_equal({"DIRECTIVE_LOCATION_REMOVED" => :breaking, "DIRECTIVE_ARGUMENT_REMOVED" => :breaking},
      result.changes.to_h { |change| [change.type, change.classification] })
  end

  def test_tracks_only_the_changed_uses_of_custom_directives
    schema = 'directive @tag(name: String) repeatable on FIELD_DEFINITION type Query { a: Int %s }'
    track = {policy: {applied_directives: {track: %w[tag deprecated]}}}
    types = ->(old, new) { compare(schema % old, schema % new, **track).changes.map { |change| [change.type, change.old_value, change.new_value] } }
    assert_equal [["APPLIED_DIRECTIVE_ARGUMENT_CHANGED", {"name" => '"b"'}, {"name" => '"c"'}]],
      types.call('@tag(name: "a") @tag(name: "b")', '@tag(name: "a") @tag(name: "c")')
    assert_equal [["APPLIED_DIRECTIVE_REMOVED", {"name" => '"b"'}, nil]], types.call('@tag(name: "a") @tag(name: "b")', '@tag(name: "a")')
    assert_equal ["DEPRECATION_REASON_CHANGED"], types.call('@deprecated(reason: "a")', '@deprecated(reason: "b")').map(&:first)
    assert_empty types.call('@tag(name: "a")', '@tag(name: "a")')
  end

  def test_a_change_can_be_reclassified
    change = compare("type Query { a: Int! b: Int }", "type Query { a: Int b: Int }").changes.fetch(0)
    assert_same change, change.reclassify(:dangerous, reason: "Clients expect null.")
    assert_equal [:dangerous, "Clients expect null.", [:response]], [change.classification, change.reason, change.impacts]
    assert_empty change.reclassify(:safe, reason: "Unused").impacts
    assert_raises(ArgumentError) { change.reclassify(:harmless, reason: "Unused") }
    assert_equal [:safe, "Unused"], [change.classification, change.reason]
  end

  def test_configure_returns_what_the_block_returns
    assert_equal Checker, Checker.configure { |config| config }
  end

  def test_a_policy_hook_needs_a_block
    assert_raises(ArgumentError) { Checker.policy_hook }
  end

  def test_policy_hooks_run_after_overrides
    Checker.configure do |config|
      config.policy_hook do |change, context|
        if change.coordinate == "Hooks.before" && change.classification == :dangerous
          change.reclassify(:breaking, reason: "A binding client contract applies as of #{context.fetch(:today)}.")
        end
      end
    end
    old = "type Query { hooks: Hooks } type Hooks { before: Int after: Int }"
    new = "type Query { hooks: Hooks } type Hooks { after: Int }"
    policy = {overrides: [{change: "FIELD_REMOVED", classification: "dangerous"}]}
    result = compare(old, new, policy: policy, today: "2026-01-01")
    assert_equal 1, result.exit_status
    change = result.changes.fetch(0)
    assert_equal "policy_hook", change.policy.fetch(:matched)
    assert_includes change.reason, "2026-01-01"
  end

  def test_keeps_safe_changes_in_json
    result = compare("type Query { a: Int }", "type Query { a: Int b: Int }", policy: {report_safe: false})
    assert_equal 1, JSON.parse(result.to_json).fetch("changes").length
    refute_includes result.render("text"), "Query.b"
  end

  def test_attributes_removed_union_member_only_in_its_original_scope
    old = "type A { a: Int } type B { b: Int } union U = A | B union V = A | B type Query { u: U v: V }"
    new = "type A { a: Int } type B { b: Int } union U = A union V = A | B type Query { u: U v: V }"
    result = compare(old, new, "query Affected { u { ...OnlyB } } query Unaffected { v { ...OnlyB } } fragment OnlyB on B { b }")
    change = result.changes.fetch(0)
    assert_equal ["Affected"], change.related_operations.map { |operation| operation[:operation] }.uniq
    assert_equal ["Affected"], change.broken_operations.map { |operation| operation[:operation] }
  end

  def test_attributes_required_input_fields_to_the_correct_input_type
    old = "input A { x: Int y: Int } input B { x: Int y: Int } type Query { a(input: A): Int b(input: B): Int }"
    new = "input A { x: Int! y: Int } input B { x: Int! y: Int } type Query { a(input: A): Int b(input: B): Int }"
    result = compare(old, new, "query Q { a(input: {y: 1}) b(input: {x: 1}) }")
    assert_equal ["A.x"], result.broken_operations.fetch(0).fetch(:caused_by).map { |change| change.fetch(:coordinate) }
  end

  def test_schema_descriptions_use_the_schema_subject
    old = '"Before." schema { query: Query } type Query { a: Int }'
    new = '"After." schema { query: Query } type Query { a: Int }'
    result = compare(old, new)
    change = result.changes.fetch(0)
    assert_equal "DESCRIPTION_CHANGED", change.type
    assert_equal({kind: :schema}, change.subject)
    assert_equal "Before.", change.old_value
    assert_equal "After.", change.new_value
    assert_nil change.coordinate
  end

  def test_markdown_bounds_large_output_and_escapes_configured_prose
    old = "type Query { a: Int }"
    new = %Q(type Query { a: Int """#{'x' * 70_000}""" b: Int })
    policy = {closed_world: {enabled: true, statement: "<img src=example> " + "y" * 70_000}}
    markdown = compare(old, new, "query Valid { a }", policy: policy).render("markdown")
    assert_operator markdown.bytesize, :<=, Checker::Result::MARKDOWN_LIMIT
    refute_includes markdown, "<img"
    assert_includes markdown, "&lt;img"
  end

  def test_unknown_policy_configuration_and_invalid_schemas_exit_two
    assert_equal 2, compare("type Query { a: Int }", "type Query { a: Int }", policy: {typo: true}).exit_status
    result = compare("type Query { a: Unavailable }", "type Query { a: Int }")
    assert_equal 2, result.exit_status
    assert_empty result.changes
    assert result.fatal?
  end

  def test_catalog_includes_a_reason_for_each_change
    Checker::Catalog::ENTRIES.each_key do |id|
      assert Checker::Catalog.reason(id).length > 15, id
    end
  end

  def test_equal_schemas_produce_no_changes
    source = "type Query { email: String }"
    assert_empty compare(source, source).changes
  end

  def test_every_format_names_a_broken_operation
    old = "type Query { drop: Int keep: Int }"
    new = "type Query { keep: Int }"
    allowance = {change: "FIELD_REMOVED", coordinate: "Query.drop", reason: "The client was retired"}
    result = compare(old, new, "query UsesDrop { drop }")
    formats = %w[text compact markdown json github sarif]
    formats.each { |format| assert_includes result.render(format), "UsesDrop", format }
    assert_match(/^::error .*operation\.graphql.*UsesDrop/, result.render("github"))

    allowed = compare(old, new, "query UsesDrop { drop }", policy: {allow: [allowance]})
    assert_equal 0, allowed.exit_status
    refute_match(/^::error/, allowed.render("github"))
    always = compare(old, new, "query UsesDrop { drop }",
      policy: {allow: [allowance], fail_on_broken_operations: "always"})
    assert_equal 1, always.exit_status
    assert_match(/^::error .*UsesDrop/, always.render("github"))
  end

  def test_points_at_the_changed_element_below_its_description
    old = "type Query {\n  \"\"\"\n  Long\n  \"\"\"\n  a: Int!\n}"
    change = compare(old, old.sub("!", "")).changes.fetch(0)
    assert_equal [5, 5], [change.old_location.line, change.new_location.line]
  end

  def test_sarif_describes_the_kinds_of_change
    sarif = JSON.parse(compare("type Query { a: Int b: Int }", "type Query { b: Int }", "query Q { a }").render("sarif"))
    url = "https://github.com/graphqlrb/graphql-schema_change/blob/main/docs/changes.md"
    assert_equal [
      {"id" => "change/BROKEN_OPERATION", "shortDescription" => {"text" => "A known operation is no longer valid."}, "helpUri" => url},
      {"id" => "change/FIELD_REMOVED", "shortDescription" => {"text" => "Operations selecting this field can become invalid."}, "helpUri" => url}
    ], sarif.dig("runs", 0, "tool", "driver", "rules")
  end

  def test_every_format_shows_the_values_and_the_operations_of_a_change
    old = "type Query { used: Int! unused: Int! }"
    new = "type Query { used: Int unused: Int }"
    operations = (1..7).map { |number| "query Q#{number} { used }" }.join("\n")
    result = compare(old, new, operations)
    %w[compact github sarif].each do |format|
      output = result.render(format)
      assert_includes output, "Query.used (Int! → Int)", format
      assert_includes output, "Known operations: Q1, Q2, Q3, Q4, Q5 and 2 more.", format
      assert_match(/Query\.unused .*No known operation references this change\./, output, format)
      refute_match(/nown operation/, compare(old, new).render(format), format)
    end
  end

  def test_allowed_removals_pass_when_they_leave_a_variable_unused
    old = "type Query { drop(n: Int): Int other: Int keep: Int }"
    new = "type Query { keep: Int }"
    allow = %w[Query.drop Query.other].map { |name| {change: "FIELD_REMOVED", coordinate: name, reason: "Retired"} }
    result = compare(old, new, "query Q($n: Int) { drop(n: $n) keep }", policy: {allow: allow})
    entry = result.broken_operations.fetch(0)
    assert_equal %w[spec/fields-on-correct-type], entry.fetch(:errors).map { |error| error.fetch(:rule) }
    refute entry.fetch(:unattributed)
    assert_equal 0, result.exit_status

    result = compare(old, new, "query Q($n: Int) { drop(n: $n) other }", policy: {allow: allow.last(1)})
    assert_equal :fail, result.broken_operations.fetch(0).dig(:policy, :result)
  end

  def test_documents_that_match_no_file_are_an_error
    schema = "type Query { keep: Int }"
    result = compare(schema, schema, documents: ["missing/*.graphql"])
    assert_equal 2, result.exit_status
    assert_includes result.render("text"), "No GraphQL documents match missing/*.graphql."
    assert_equal 0, compare(schema, schema, []).exit_status
  end

  private

  # graphql-ruby stops a validation with Timeout. Stop each validation against a schema that has the type Slow.
  module Expire
    def timeout(*, &block)
      query = block.binding.local_variable_get(:query) if block.binding.local_variable_defined?(:query)
      raise Timeout::Error if query.is_a?(GraphQL::Query) && query.schema.get_type("Slow")

      super
    end
  end
  Timeout.singleton_class.prepend(Expire)

  def with_files(files)
    Dir.mktmpdir("graphql-schema-change") do |directory|
      Dir.chdir(directory) do
        files.each { |name, text| File.write(name, text) }
        yield directory
      end
    end
  end

  def change_profile(change)
    [change.position, change.classification, change.impacts]
  end

  def compare(old, new, documents = nil, **config)
    Dir.mktmpdir("graphql-schema-change") do |directory|
      old_path = File.join(directory, "old.graphql")
      new_path = File.join(directory, "new.graphql")
      File.write(old_path, old)
      File.write(new_path, new)
      documents = {"operation.graphql" => documents} if documents.is_a?(String)
      paths = documents&.map do |name, source|
        File.join(directory, name).tap { |path| File.write(path, source) }
      end
      Checker.check(old: old_path, new: new_path, documents: paths, config: {version: 1, **config})
    end
  end
end
