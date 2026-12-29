# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"

class TestChangeCatalog < Minitest::Test
  Checker = GraphQL::SchemaChange
  QUERY = "type Query { value: Int }"

  def test_detects_every_change_type_in_the_catalog
    covered = []
    each_case do |before, after, expected|
      forward = compare(before, after)
      reverse = compare(after, before)
      assert_equal expected.sort, forward.changes.map(&:type).sort, forward.diagnostics.map(&:message).join("\n")
      assert_equal expected.map { |id| reverse_type(id) }.sort, reverse.changes.map(&:type).sort,
        reverse.diagnostics.map(&:message).join("\n")
      refute_equal 3, forward.exit_status
      refute_equal 3, reverse.exit_status
      covered.concat(forward.changes.map(&:type), reverse.changes.map(&:type))
    end
    assert_equal Checker::Catalog::ENTRIES.keys.sort, covered.uniq.sort
  end

  def test_the_policy_reference_has_a_valid_example_with_every_option
    reference = File.read(File.expand_path("../../docs/policy.md", __dir__))
    options = Psych.safe_load(reference[/```yaml\n(.*?)```/m, 1], permitted_classes: [Date]).fetch("policy")
    assert_equal Checker::Policy::DEFAULTS.keys.sort, options.keys.sort
    assert_empty compare(QUERY, QUERY, policy: options.except("allow", "closed_world")).diagnostics
    Checker::Policy.new(options, today: "2030-01-01")
    described = reference.scan(/^\| `([a-z_.]+)`/).flatten.map { |name| name.split(".").first }.uniq
    assert_equal Checker::Policy::DEFAULTS.keys.sort, described.sort
  end

  def test_nullable_required_and_optional_input_classifications
    old = "input Input { a: Int b: Int! = 1 } type Query { value(criteria: Input, count: Int! = 1): Int }"
    new = "input Input { a: Int! b: Int } type Query { value(criteria: Input, count: Int!): Int! }"
    changes = compare(old, new).changes.to_h { |change| [[change.type, change.coordinate], change] }
    assert_equal :breaking, changes.fetch(["INPUT_FIELD_TYPE_CHANGED", "Input.a"]).classification
    assert_equal :safe, changes.fetch(["INPUT_FIELD_TYPE_CHANGED", "Input.b"]).classification
    assert_equal :dangerous, changes.fetch(["INPUT_FIELD_DEFAULT_VALUE_CHANGED", "Input.b"]).classification
    assert_equal :breaking, changes.fetch(["ARGUMENT_DEFAULT_VALUE_CHANGED", "Query.value(count:)"]).classification
    assert_equal :safe, changes.fetch(["FIELD_TYPE_CHANGED", "Query.value"]).classification
  end

  def test_directive_position_restrictions_and_conservative_profile
    prefix = "directive @meta on FIELD | FIELD_DEFINITION "
    prefix_without_sdl = "directive @meta on FIELD "
    change = compare(prefix + QUERY, prefix_without_sdl + QUERY).changes.fetch(0)
    assert_equal "DIRECTIVE_LOCATION_REMOVED", change.type
    assert_equal :safe, change.classification
    change = compare("directive @meta on FIELD_DEFINITION " + QUERY, QUERY,
      policy: {classification_profile: "conservative"}).changes.fetch(0)
    assert_equal :breaking, change.classification
    assert_equal [:request], change.impacts
  end

  def test_a_directive_change_is_safe_when_operations_cannot_use_the_directive
    query = "type Query { value: Int }"
    {
      "directive @d on %s" => ["", "DIRECTIVE_REMOVED"],
      "directive @d repeatable on %s" => ["directive @d on %s", "DIRECTIVE_REPEATABLE_REMOVED"],
      "directive @d(a: Int) on %s" => ["directive @d on %s", "DIRECTIVE_ARGUMENT_REMOVED"],
      "directive @d(a: Int b: Int) on %s" => ["directive @d(a: Int! b: Int) on %s", "DIRECTIVE_ARGUMENT_TYPE_CHANGED"],
      "directive @d(b: Int) on %s" => ["directive @d(b: Int a: Int!) on %s", "DIRECTIVE_ARGUMENT_ADDED"],
      "directive @d(a: Int! = 1) on %s" => ["directive @d(a: Int!) on %s", "DIRECTIVE_ARGUMENT_DEFAULT_VALUE_CHANGED"]
    }.each do |before, (after, type)|
      {"FIELD" => [:breaking, [:request]], "OBJECT" => [:safe, []]}.each do |location, expected|
        changes = compare("#{before.gsub("%s", location)} #{query}", "#{after.gsub("%s", location)} #{query}").changes
        assert_equal [[type, *expected]], changes.map { |change| [change.type, change.classification, change.impacts] }, location
      end
    end
  end

  def test_a_changed_scalar_specification_concerns_requests_only_where_the_scalar_is_an_input
    schema = 'scalar S @specifiedBy(url: "https://example.com/%s") type Query { %s }'
    {"a: S" => [:response], "a(s: S): Int" => %i[request response], "a(s: S): S" => %i[request response]}.each do |fields, impacts|
      change = compare(format(schema, "a", fields), format(schema, "b", fields)).changes.fetch(0)
      assert_equal [:dangerous, impacts], [change.classification, change.impacts], fields
    end
  end

  def test_descriptions_of_every_kind_of_element_are_compared
    schema = '"%1$s" directive @d("%1$s" a: Int) on FIELD "%1$s" enum E { "%1$s" A } "%1$s" input I { "%1$s" a: Int } ' \
      '"%1$s" type Query { "%1$s" value("%1$s" i: I, e: E): Int }'
    changes = compare(format(schema, "old"), format(schema, "new")).changes
    assert_equal ["DESCRIPTION_CHANGED"], changes.map(&:type).uniq
    assert_equal ["@d", "@d(a:)", "E", "E.A", "I", "I.a", "Query", "Query.value", "Query.value(i:)"], changes.map(&:coordinate).sort
  end

  def test_changes_point_to_the_place_in_each_schema
    old = "type Query {\n  a: Int\n  b: Int\n}\ntype M { a: Int }"
    new = "schema { query: Query mutation: M }\ntype M { a: Int }\ntype Query {\n\n  a: String\n}"
    lines = compare(old, new).changes.to_h { |change| [change.type, [change.old_location&.line, change.new_location&.line]] }
    assert_equal({"FIELD_REMOVED" => [3, nil], "FIELD_TYPE_CHANGED" => [2, 5], "ROOT_OPERATION_TYPE_ADDED" => [nil, 1]}, lines)
  end

  def test_repeated_applications_are_paired_by_their_arguments
    schema = 'directive @marker(a: Int) repeatable on FIELD_DEFINITION type Query { value: Int %s }'
    policy = {applied_directives: {track: ["marker"], classification: "breaking"}}
    changes = compare(format(schema, "@marker(a: 1) @marker(a: 2)"), format(schema, "@marker(a: 2)"), policy: policy).changes
    assert_equal [["APPLIED_DIRECTIVE_REMOVED", {"a" => "1"}, nil, :breaking]],
      changes.map { |change| [change.type, change.old_value, change.new_value, change.classification] }
  end

  def test_conservative_classifier_matches_optional_input_addition_categories
    old = "input Input { existing: Int } type Query { q(input: Input): Int }"
    new = "input Input { existing: Int offset: Int } type Query { q(input: Input, limit: Int = 10): Int }"
    expected = %w[ARGUMENT_ADDED INPUT_FIELD_ADDED]
    assert_equal expected, compare(old, new).changes.map(&:type).sort
    assert_equal [:safe, :safe], compare(old, new).changes.map(&:classification)
    changes = compare(old, new, policy: {classification_profile: "conservative"}).changes
    assert_equal [:dangerous, :dangerous], changes.map(&:classification)
  end

  def test_normalizes_numbers_without_treating_string_literals_as_enums
    old = 'scalar Any input Filter { code: Any number: Float } type Query { q(f: Filter = {code: A, number: 2}): Int }'
    new = 'scalar Any input Filter { number: Float code: Any } type Query { q(f: Filter = {number: 2.0, code: "A"}): Int }'
    changes = compare(old, new).changes
    assert_equal ["ARGUMENT_DEFAULT_VALUE_CHANGED"], changes.map(&:type)
  end

  private

  def each_case
    yield QUERY, QUERY + " type Mutation { update: Int }", %w[ROOT_OPERATION_TYPE_ADDED TYPE_ADDED]
    yield "schema { query: Old } type Old { value: Int }", "schema { query: New } type New { value: Int }",
      %w[ROOT_OPERATION_TYPE_CHANGED TYPE_ADDED TYPE_REMOVED]
    yield "scalar A type Query { a: A }", "enum A { B } type Query { a: A }", %w[TYPE_KIND_CHANGED]
    yield 'scalar A @specifiedBy(url: "https://example.com/a") type Query { a: A }',
      'scalar A @specifiedBy(url: "https://example.com/b") type Query { a: A }', %w[SCALAR_SPECIFIED_BY_CHANGED]
    yield QUERY, "type Query { value: String existing(arg: Int): Int }", %w[FIELD_TYPE_CHANGED FIELD_ADDED]
    yield "interface Node { id: ID } type A { id: ID } type Query { a: A }",
      "interface Node { id: ID } type A implements Node { id: ID } type Query { a: A }",
      %w[IMPLEMENTED_INTERFACE_ADDED]
    yield QUERY, "type Query { value(a: Int): Int }", %w[ARGUMENT_ADDED]
    yield "type Query { value(a: Int = 1): Int }", "type Query { value(a: Float = 2): Int }",
      %w[ARGUMENT_TYPE_CHANGED ARGUMENT_DEFAULT_VALUE_CHANGED]
    yield "input I { a: Int } type Query { q(i: I): Int }",
      "input I { a: String b: Int } type Query { q(i: I): Int }", %w[INPUT_FIELD_TYPE_CHANGED INPUT_FIELD_ADDED]
    yield "input I { a: Int = 1 } type Query { q(i: I): Int }",
      "input I { a: Int = 2 } type Query { q(i: I): Int }", %w[INPUT_FIELD_DEFAULT_VALUE_CHANGED]
    yield "input I { a: Int } type Query { q(i: I): Int }",
      "input I @oneOf { a: Int } type Query { q(i: I): Int }", %w[INPUT_OBJECT_ONE_OF_ADDED]
    yield "enum E { A } type Query { q: E }", "enum E { A B } type Query { q: E }", %w[ENUM_VALUE_ADDED]
    yield "type A { a: Int } type B { b: Int } union U = A type Query { u: U }",
      "type A { a: Int } type B { b: Int } union U = A | B type Query { u: U }", %w[UNION_MEMBER_ADDED]
    yield QUERY, "directive @marker on FIELD " + QUERY, %w[DIRECTIVE_ADDED]
    yield "directive @marker on FIELD " + QUERY,
      "directive @marker repeatable on FIELD | QUERY " + QUERY, %w[DIRECTIVE_REPEATABLE_ADDED DIRECTIVE_LOCATION_ADDED]
    yield "directive @marker on FIELD " + QUERY, "directive @marker(a: Int) on FIELD " + QUERY, %w[DIRECTIVE_ARGUMENT_ADDED]
    yield "directive @marker(a: Int = 1) on FIELD " + QUERY,
      "directive @marker(a: Float = 2) on FIELD " + QUERY, %w[DIRECTIVE_ARGUMENT_TYPE_CHANGED DIRECTIVE_ARGUMENT_DEFAULT_VALUE_CHANGED]
    yield "directive @marker on FIELD_DEFINITION " + QUERY,
      "directive @marker on FIELD_DEFINITION type Query { value: Int @marker }", %w[APPLIED_DIRECTIVE_ADDED]
    yield "directive @marker(a: Int) on FIELD_DEFINITION type Query { value: Int @marker(a: 1) }",
      "directive @marker(a: Int) on FIELD_DEFINITION type Query { value: Int @marker(a: 2) }", %w[APPLIED_DIRECTIVE_ARGUMENT_CHANGED]
    yield QUERY, 'type Query { "The value." value: Int @deprecated(reason: "Use another field.") }',
      %w[DESCRIPTION_CHANGED DEPRECATION_ADDED]
    yield 'type Query { value: Int @deprecated(reason: "Old.") }',
      'type Query { value: Int @deprecated(reason: "New.") }', %w[DEPRECATION_REASON_CHANGED]
  end

  def reverse_type(type)
    return type.sub(/_ADDED\z/, "_REMOVED") if type.end_with?("_ADDED")
    return type.sub(/_REMOVED\z/, "_ADDED") if type.end_with?("_REMOVED")

    type
  end

  def compare(before, after, policy: {})
    Dir.mktmpdir("graphql-change-catalog") do |directory|
      old = File.join(directory, "old.graphql")
      new = File.join(directory, "new.graphql")
      File.write(old, before)
      File.write(new, after)
      policy = {applied_directives: {track: ["marker"]}}.merge(policy)
      Checker.check(old: old, new: new, config: {version: 1, policy: policy})
    end
  end
end
