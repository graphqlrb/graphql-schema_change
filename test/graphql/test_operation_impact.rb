# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"

class TestOperationImpact < Minitest::Test
  # [change, old schema, new schema, operations]. The change concerns the operations whose name starts with "Used", and
  # breaks those that start with "UsedBroken".
  CASES = [
    ["ROOT_OPERATION_TYPE_REMOVED", "schema { query: Q mutation: M } type Q { a: Int } type M { b: Int }",
      "schema { query: Q } type Q { a: Int } type M { b: Int }", "mutation UsedBroken { b } query Other { a }"],
    ["ROOT_OPERATION_TYPE_CHANGED", "schema { query: Q } type Q { a: Int b: Int } type R { a: Int }",
      "schema { query: R } type Q { a: Int b: Int } type R { a: Int }",
      "query Used { a } query UsedBroken { b } query UsedBrokenFragment { a ... on Q { a } }"],
    ["TYPE_REMOVED User", "type Query { user: User a: Int } type User { id: ID }", "type Query { a: Int }",
      "query UsedBroken { user { id } } query Other { a }"],
    ["TYPE_REMOVED Filter", "input Filter { a: Int } type Query { a(f: Filter): Int b: Int }", "type Query { a: Int b: Int }",
      "query UsedBroken($f: Filter) { a(f: $f) } query Other { b }"],
    ["TYPE_KIND_CHANGED T", "type Query { t: T a: Int } type T { a: Int }", "type Query { t: T a: Int } scalar T",
      "query UsedBroken { t { a } } query Other { a }"],
    ["SCALAR_SPECIFIED_BY_CHANGED Date", 'scalar Date @specifiedBy(url: "https://example.com/1") type Query { a(d: Date): Int b: Date c: Int }',
      'scalar Date @specifiedBy(url: "https://example.com/2") type Query { a(d: Date): Int b: Date c: Int }',
      "query UsedInput($d: Date) { a(d: $d) } query UsedOutput { b } query Other { c }"],
    ["FIELD_REMOVED User.old", "type Query { user: User post: Post } type User { id: ID old: Int } type Post { id: ID old: Int }",
      "type Query { user: User post: Post } type User { id: ID } type Post { id: ID old: Int }",
      "query UsedBroken { user { old } } query Other { user { id } post { old } }"],
    ["FIELD_TYPE_CHANGED Query.a", "type Query { a: Int b: Int }", "type Query { a: T b: Int } type T { c: Int }",
      "query UsedBroken { a } query Other { b }"],
    ["FIELD_TYPE_CHANGED Query.t", "type Query { t: T u: T } type T { a: Int } type V { b: Int }",
      "type Query { t: V u: T } type T { a: Int } type V { b: Int }", "query UsedBroken { t { a } } query Other { u { a } }"],
    ["IMPLEMENTED_INTERFACE_ADDED T", "interface Node { id: ID } type Query { node: Node t: T } type T { id: ID }",
      "interface Node { id: ID } type Query { node: Node t: T } type T implements Node { id: ID }",
      "query Used { node { id } } query Other { t { id } }"],
    ["IMPLEMENTED_INTERFACE_REMOVED T",
      "interface Node { id: ID } type Query { node: Node t: T } type T implements Node { id: ID } type S implements Node { id: ID }",
      "interface Node { id: ID } type Query { node: Node t: T } type T { id: ID } type S implements Node { id: ID }",
      "query Used { node { id } } query UsedBroken { node { ... on T { id } } } query Other { t { id } }"],
    ["UNION_MEMBER_ADDED U", "union U = A type A { a: Int } type B { b: Int } type Query { u: U a: A }",
      "union U = A | B type A { a: Int } type B { b: Int } type Query { u: U a: A }",
      "query Used { u { ... on A { a } } } query Other { a { a } }"],
    ["ENUM_VALUE_ADDED E.B", "enum E { A } type Query { a: E b(e: E): Int }", "enum E { A B } type Query { a: E b(e: E): Int }",
      "query Used { a } query Other { b(e: A) }"],
    ["ENUM_VALUE_REMOVED E.B", "enum E { A B } type Query { a(e: E): Int }", "enum E { A } type Query { a(e: E): Int }",
      "query UsedBroken { a(e: B) } query UsedVariable($e: E) { a(e: $e) } query Other { a(e: A) }"],

    ["ARGUMENT_ADDED Query.a(n:)", "type Query { a: Int b: Int }", "type Query { a(n: Int!): Int b: Int }",
      "query UsedBroken { a } query Other { b }"],
    ["ARGUMENT_ADDED Query.a(n:)", "type Query { a: Int }", "type Query { a(n: Int): Int }", "query Other { a }"],
    ["ARGUMENT_REMOVED Query.a(n:)", "type Query { a(n: Int): Int }", "type Query { a: Int }",
      "query UsedBroken { a(n: 1) } query Other { a }"],
    ["ARGUMENT_TYPE_CHANGED Query.a(n:)", "type Query { a(n: Int m: Int): Int }", "type Query { a(n: String m: Int): Int }",
      "query UsedBroken { a(n: 1) } query UsedBrokenVariable($n: Int) { a(n: $n) } query Other { a(m: 1) }"],
    ["ARGUMENT_TYPE_CHANGED Query.a(n:)", "type Query { a(n: Int m: Int): Int b: Int }", "type Query { a(n: Int! m: Int): Int b: Int }",
      "query Used { a(n: 1) } query UsedBroken { a(m: 1) } query Other { b }"],
    ["ARGUMENT_DEFAULT_VALUE_CHANGED Query.a(n:)", "type Query { a(n: Int! = 1): Int }", "type Query { a(n: Int!): Int }",
      "query UsedBroken { a } query Other { a(n: 2) }"],

    ["INPUT_FIELD_ADDED I.b", "input I { a: Int } type Query { q(i: I): Int }", "input I { a: Int b: Int! } type Query { q(i: I): Int }",
      "query UsedBroken { q(i: {a: 1}) } query UsedVariable($i: I) { q(i: $i) } query Other { q }"],
    ["INPUT_FIELD_ADDED I.b", "input I { a: Int } type Query { q(i: I): Int }", "input I { a: Int b: Int } type Query { q(i: I): Int }",
      "query Other { q(i: {a: 1}) } query OtherVariable($i: I) { q(i: $i) }"],
    ["INPUT_FIELD_REMOVED I.b", "input I { a: Int b: Int } type Query { q(i: I): Int }", "input I { a: Int } type Query { q(i: I): Int }",
      "query UsedBroken { q(i: {b: 1}) } query UsedVariable($i: I) { q(i: $i) } query Other { q(i: {a: 1}) }"],
    ["INPUT_FIELD_TYPE_CHANGED I.b", "input I { a: Int b: Int } type Query { q(i: I): Int }", "input I { a: Int b: Int! } type Query { q(i: I): Int }",
      "query Used { q(i: {b: 1}) } query UsedBroken { q(i: {a: 1}) } query Other { q }"],
    ["INPUT_FIELD_TYPE_CHANGED I.b", "input I { a: Int b: Int } type Query { q(i: I): Int }", "input I { a: Int b: String } type Query { q(i: I): Int }",
      "query UsedBroken { q(i: {b: 1}) } query Other { q(i: {a: 1}) }"],
    ["INPUT_FIELD_DEFAULT_VALUE_CHANGED I.b", "input I { a: Int b: Int = 1 } type Query { q(i: I): Int }",
      "input I { a: Int b: Int = 2 } type Query { q(i: I): Int }", "query Used { q(i: {a: 1}) } query Other { q(i: {b: 1}) }"],

    ["DIRECTIVE_REMOVED @d", "directive @d on FIELD type Query { a: Int }", "type Query { a: Int }",
      "query UsedBroken { a @d } query Other { a }"],
    ["DIRECTIVE_LOCATION_REMOVED @d", "directive @d on FIELD | QUERY type Query { a: Int }", "directive @d on FIELD type Query { a: Int }",
      "query UsedBroken @d { a } query Other { a }"],
    ["DIRECTIVE_REPEATABLE_REMOVED @d", "directive @d repeatable on FIELD type Query { a: Int }", "directive @d on FIELD type Query { a: Int }",
      "query UsedBroken { a @d @d } query Used { a @d } query Other { a }"],
    ["DIRECTIVE_ARGUMENT_ADDED @d(n:)", "directive @d on FIELD type Query { a: Int }", "directive @d(n: Int!) on FIELD type Query { a: Int }",
      "query UsedBroken { a @d } query Other { a }"],
    ["DIRECTIVE_ARGUMENT_REMOVED @d(n:)", "directive @d(n: Int) on FIELD type Query { a: Int }", "directive @d on FIELD type Query { a: Int }",
      "query UsedBroken { a @d(n: 1) } query Other { a }"],
    ["DIRECTIVE_ARGUMENT_DEFAULT_VALUE_CHANGED @d(n:)", "directive @d(n: Int! = 1) on FIELD type Query { a: Int }",
      "directive @d(n: Int!) on FIELD type Query { a: Int }", "query UsedBroken { a @d } query Used { a @d(n: 1) } query Other { a }"],
    ["DEPRECATION_ADDED Query.a", "type Query { a: Int b: Int }", "type Query { a: Int @deprecated b: Int }", "query Used { a } query Other { b }"]
  ].freeze

  def test_links_each_change_to_the_operations_it_concerns
    CASES.each do |name, old, new, operations|
      result = check(old, new, operations)
      names = operations.scan(/(?:query|mutation) (\w+)/).flatten
      broken = names.grep(/\AUsedBroken/)
      change = result.changes.find { |item| [item.type, item.coordinate].compact.join(" ") == name }
      refute_nil change, "#{name}: #{result.changes.map { |item| [item.type, item.coordinate] }}"
      related = change.related_operations.map { |use| use.fetch(:operation) }.uniq
      assert_equal names.grep(/\AUsed/).sort, related.sort, "#{name}: related"
      assert_equal broken.sort, change.broken_operations.map { |use| use.fetch(:operation) }.sort, "#{name}: broken by it"
      assert_empty result.broken_operations.select { |entry| entry.fetch(:unattributed) }, "#{name}: unattributed"
    end
  end

  def test_blames_only_the_changes_that_break_an_operation
    old = <<~GRAPHQL
      directive @d repeatable on FIELD directive @e repeatable on FIELD
      type Query { a(n: Int): Int b(n: Int): Int user: User post: Post u: U v: V }
      type User { id: ID name: String } type Post { id: ID name: String } union U = User | Post union V = User | Post
    GRAPHQL
    new = <<~GRAPHQL
      directive @d on FIELD directive @e on FIELD
      type Query { a(n: Int!): Int b(n: Int!): Int user: User post: Post u: U v: V }
      type User { id: ID } type Post { id: ID } union U = User union V = User
    GRAPHQL
    result = check(old, new, <<~GRAPHQL)
      query Argument { a(n: 1) b }
      query Aliases { x: a(n: 1) y: a }
      query Directive { a(n: 1) @d b(n: 1) @e @e }
      query Member { u { __typename } v { ... on Post { id } } }
      query Field { user { name } post { id } }
      query Two { user { name } post { name } b }
    GRAPHQL
    blamed = result.broken_operations.to_h do |entry|
      [entry.fetch(:operation), entry.fetch(:caused_by).map { |cause| cause.fetch(:coordinate) }.sort]
    end
    assert_equal({
      "Argument" => ["Query.b(n:)"], "Aliases" => ["Query.a(n:)"], "Directive" => ["@e"], "Member" => ["V"],
      "Field" => ["User.name"], "Two" => ["Post.name", "Query.b(n:)", "User.name"]
    }, blamed)
  end

  private

  def check(old, new, operations)
    Dir.mktmpdir("graphql-operation-impact") do |directory|
      files = {"old" => old, "new" => new, "operations" => operations}.to_h do |name, source|
        path = File.join(directory, "#{name}.graphql")
        File.write(path, source)
        [name, path]
      end
      GraphQL::SchemaChange.check(old: files["old"], new: files["new"], documents: [files["operations"]], config: {version: 1})
    end
  end
end
