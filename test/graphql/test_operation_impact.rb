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
      "query Used { node { id } } query UsedBroken { node { ... on T { id } } } query UsedBrokenInner { t { ... on Node { id } } } " \
      "query Other { t { id } }"],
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
    ["DIRECTIVE_ARGUMENT_ADDED @d(n:)", "directive @d on FIELD type Query { a: Int }", "directive @d(n: Int) on FIELD type Query { a: Int }",
      "query Other { a @d }"],
    ["DIRECTIVE_ARGUMENT_REMOVED @d(n:)", "directive @d(n: Int) on FIELD type Query { a: Int }", "directive @d on FIELD type Query { a: Int }",
      "query UsedBroken { a @d(n: 1) } query Other { a @d }"],
    ["DIRECTIVE_ARGUMENT_DEFAULT_VALUE_CHANGED @d(n:)", "directive @d(n: Int! = 1) on FIELD type Query { a: Int }",
      "directive @d(n: Int!) on FIELD type Query { a: Int }", "query UsedBroken { a @d } query OtherValue { a @d(n: 1) } query Other { a }"],
    ["DIRECTIVE_ARGUMENT_TYPE_CHANGED @d(n:)", "directive @d(n: Int m: Int) on FIELD type Query { a: Int }",
      "directive @d(n: String m: Int) on FIELD type Query { a: Int }", "query UsedBroken { a @d(n: 1) } query Other { a @d(m: 1) }"],
    ["DEPRECATION_ADDED Query.a", "type Query { a: Int b: Int }", "type Query { a: Int @deprecated b: Int }", "query Used { a } query Other { b }"]
  ].freeze

  # [old schema, new schema, operations, the changes that break the operation]
  CAUSES = [
    ["type Query { u: User } type User { id: ID old: Int }", "type Query { u: [User] } type User { id: ID }",
      "{ u { old } }", ["FIELD_REMOVED User.old"]],
    ["schema { query: Q } type Q { t: T } type R { t: T } type T { v: V } type V { a: Int } type W { b: Int }",
      "schema { query: R } type Q { t: T } type R { t: T } type T { v: W } type V { a: Int } type W { b: Int }",
      "{\n t {\n  v {\n   a\n  }\n }\n}", ["FIELD_TYPE_CHANGED T.v"]],
    ["schema { query: Q } type Q { a: Int x: X } type X { r: R } type R { a: Int b: Int }",
      "schema { query: R } type Q { a: Int x: X } type X { r: R } type R { b: Int }",
      "{\n a\n x {\n  r {\n   a\n  }\n }\n}", ["ROOT_OPERATION_TYPE_CHANGED"]],
    ["schema { query: Q } type Q { x: T } type R { y: Int } type T { x: Int z: Int }",
      "schema { query: R } type Q { x: T } type R { y: Int } type T { z: Int }",
      "{\n x {\n  x\n }\n}", ["ROOT_OPERATION_TYPE_CHANGED"]],

    ["type Query { u: U p: P } union U = A | B type A { a: Int } type B { b: Int } type P { x: Int } type S { x: Int }",
      "type Query { u: U p: S } union U = A type A { a: Int } type B { b: Int } type P { x: Int } type S { x: Int }",
      "{ u { ...X } p { x } }\nfragment X on B { b }", ["UNION_MEMBER_REMOVED U"]],
    ["type Query { u: U } union U = A | B type A { a: Int } type B { b: Int }",
      "type Query { u: U } union U = A type A { a: Int } type B { b: Int }",
      "{\n u {\n  ...X\n }\n}\nfragment X on B { b }", ["UNION_MEMBER_REMOVED U"]],
    ["interface N { id: ID } type A implements N { id: ID } type B implements N { id: ID } union V = A | B type Query { n: N v: V }",
      "interface N { id: ID } type A implements N { id: ID } type B { id: ID } union V = A type Query { n: N v: V }",
      "{ n { ...X } v { __typename } }\nfragment X on B { id }", ["IMPLEMENTED_INTERFACE_REMOVED B"]],
    ["interface N { id: ID } type A implements N { id: ID } type B implements N { id: ID } union V = A | B type Query { n: N v: V }",
      "interface N { id: ID } type A implements N { id: ID } type B { id: ID } union V = A type Query { n: N }",
      "{ n { ...X } v { ... on B { id } } }\nfragment X on B { id }", ["FIELD_REMOVED Query.v", "IMPLEMENTED_INTERFACE_REMOVED B"]],
    ["interface N { id: ID } type A implements N { id: ID } type B implements N { id: ID } type Query { n: N }",
      "interface N { id: ID } type A implements N { id: ID } interface B { id: ID } type C implements B { id: ID } type Query { n: N }",
      "{\n n {\n  ...X\n }\n}\nfragment X on B { id }", ["TYPE_KIND_CHANGED B"]],

    ["union U = A | B type A implements N { a: Int } type B { b: Int } interface N { a: Int } type Query { u: U }",
      "union U = B type A implements N { a: Int } type B { b: Int } interface N { a: Int } type Query { u: U }",
      "{ u { ... on N { a } } }", ["UNION_MEMBER_REMOVED U"]],
    ["interface M { a: Int } interface N { a: Int } type A implements M & N { a: Int } type B implements N { a: Int } type Query { m: M n: N }",
      "interface M { a: Int } interface N { a: Int } type A implements M { a: Int } type B implements N { a: Int } type Query { m: M n: N }",
      "{ m { ...X } }\nfragment X on N { a }", ["IMPLEMENTED_INTERFACE_REMOVED A"]],
    ["interface M { a: Int } interface N { a: Int } type A implements M & N { a: Int } type B implements M { a: Int } type Query { m: M }",
      "interface M { a: Int } interface N { a: Int } type B implements M { a: Int } type Query { m: M }",
      "{ m { ... on N { a } } }", ["TYPE_REMOVED A"]],
    ["interface N { a: Int } type A implements N { a: Int } type B implements N { a: Int } type C implements N { a: Int } type Query { n: N }",
      "interface N { a: Int } type A { a: Int } type B { a: Int } type C implements N { a: Int } type Query { n: N }",
      "{\n n {\n  ... on A {\n   a\n  }\n }\n}", ["IMPLEMENTED_INTERFACE_REMOVED A"]],
    ["union U = A | B | C type A implements N { a: Int } type B implements N { a: Int } type C { c: Int } interface N { a: Int } type Query { u: U }",
      "union U = B | C type A implements N { a: Int } type B { a: Int } type C { c: Int } interface N { a: Int } type Query { u: U }",
      "{ u { ... on N { a } } }", ["IMPLEMENTED_INTERFACE_REMOVED B", "UNION_MEMBER_REMOVED U"]],

    ["input I { l: [I!] a: Int } type Query { q(i: I): Int }", "input I { l: [I!] a: Int! } type Query { q(i: I): Int }",
      "{ q(i: {a: 1, l: [{a: 2} {l: []}]}) }", ["INPUT_FIELD_TYPE_CHANGED I.a"]],
    ["input I { l: [I!] a: Int b: Int } type Query { q(i: I): Int }", "input I { l: [I!] b: Int } type Query { q(i: I): Int }",
      "{ q(i: {l: [{b: 2} {a: 1}]}) }", ["INPUT_FIELD_REMOVED I.a"]],
    ["scalar D type Query { q(d: D): Int r: Int }", "enum D { X } type Query { q(d: D): Int r: Int }", '{ r q(d: "x") }', ["TYPE_KIND_CHANGED D"]],
    ["scalar D directive @d(d: D) on FIELD type Query { r: Int }", "enum D { X } directive @d(d: D) on FIELD type Query { r: Int }",
      '{ r @d(d: "x") }', ["TYPE_KIND_CHANGED D"]],
    ["type Query { t: T } type T { a(n: Int): Int } type V { a(m: Int!): Int }", "type Query { t: V } type T { a(n: Int): Int } type V { a(m: Int!): Int }",
      "{ t { a(n: 1) } }", ["FIELD_TYPE_CHANGED Query.t"]],
    ["type Query { t: T } type T { a(n: Int): Int } type V { a(n: Color): Int } enum Color { RED }",
      "type Query { t: V } type T { a(n: Int): Int } type V { a(n: Color): Int } enum Color { RED }",
      "query Q($n: Int) { t { a(n: 1) b: a(n: $n) } }", ["FIELD_TYPE_CHANGED Query.t"]],
    ["type Query { t: T } type T { a: Int } type V { a(n: Int!): String }", "type Query { t: V } type T { a: String } type V { a(n: Int!): String }",
      "{ t { a } }", ["FIELD_TYPE_CHANGED Query.t"]],
    ["type Query { t: T } type T { a: Int }", "type Query { t: T! } type T { a(n: Int!): Int }", "{ t { a } }", ["ARGUMENT_ADDED T.a(n:)"]],
    ["type Query { a: Int }", "type Query { a(n: Int!): String }", "{ a }", ["ARGUMENT_ADDED Query.a(n:)"]],
    ["directive @d on FIELD | INLINE_FRAGMENT type Query { a: Int }", "directive @d(n: Int!) on FIELD type Query { a: Int }", "{ a @d }",
      ["DIRECTIVE_ARGUMENT_ADDED @d(n:)"]],
    ["union U = A type A { a: Int } type Query { u: U a: A }", "scalar U type A { a: Int } type Query { u: [U!] a: A }",
      "{ u { __typename } }", ["TYPE_KIND_CHANGED U"]],
    ["type Query { a(n: Int): Int }", "type Query { a(n: Boolean): String }", "{ a(n: 1) }", ["ARGUMENT_TYPE_CHANGED Query.a(n:)"]],
    ["directive @d on FIELD type Query { a: Int }", "directive @d(n: Int!) on FIELD type Query { a: String }", "{ a @d }",
      ["DIRECTIVE_ARGUMENT_ADDED @d(n:)"]],

    ["directive @d(n: Int m: Int k: Int) on FIELD type Query { a: Int b: Int }", "directive @d(k: Int) on FIELD type Query { a: Int b: String }",
      "{ a @d(n: 1) b }", ["DIRECTIVE_ARGUMENT_REMOVED @d(n:)"]],
    ["directive @d(n: Int) on FIELD directive @e(n: Int) on FIELD type Query { a: Int b: Int }",
      "directive @d on FIELD directive @e on FIELD type Query { a: Int b: Int }",
      "{\n a @d(n: 1)\n b @e\n}", ["DIRECTIVE_ARGUMENT_REMOVED @d(n:)"]],
    ["directive @d repeatable on FIELD directive @e repeatable on FIELD type Query { a: Int b: Int }",
      "directive @e on FIELD type Query { a: Int b: Int }", "{ a @d @d b @e }", ["DIRECTIVE_REMOVED @d"]],
    ["input I { x: Int y: Int } input J { x: Int y: Int } type Query { a(i: I j: J): Int }",
      "input I @oneOf { x: Int y: Int } input J @oneOf { x: Int y: Int } type Query { a(i: I j: J): Int }",
      "{ a(i: {x: null}, j: {x: 1}) }", ["INPUT_OBJECT_ONE_OF_ADDED I"]],
    ["input I { x: Int y: Int } type Query { a(i: I): Int }", "input I @oneOf { x: Int y: Int } type Query { a(i: I): Int }",
      "{\n a(i: {\n  x: null\n })\n}", ["INPUT_OBJECT_ONE_OF_ADDED I"]],
    ["directive @d(n: ID) on INLINE_FRAGMENT type Query { a: Int }", "directive @d(n: [ID]) on INLINE_FRAGMENT type Query { a: Int }",
      "query Q($n: ID) {\n ... on Query\n @d(\n  n: $n\n ) {\n  a\n }\n}", ["DIRECTIVE_ARGUMENT_TYPE_CHANGED @d(n:)"]],
    ["input I { x: Int y: Int } type Query { a(i: I): Int }", "input I { x: Int } type Query { a(i: I): Int }",
      "query Q($i: I = {y: 1}) { a(i: $i) }", ["INPUT_FIELD_REMOVED I.y"]],

    ["type Query { n: N } union N = A | B | C type A { a: Int } type B { b: Int } type C { c: Int }",
      "type Query { n: N! } union N = B type A { a: Int } type B { b: Int } type C { c: Int }",
      "{ n { ...F ... on C { c } } }\nfragment F on A { a }", ["UNION_MEMBER_REMOVED N", "UNION_MEMBER_REMOVED N"]],
    ["type Query { n: N } union N = A | B | C type A { a: Int } type B { b: Int } type C { c: Int }",
      "type Query { n: N! } union N = B type A { a: Int } type B { b: Int } type C { c: Int }",
      "{ n { ...F } }\nfragment F on A { a }", ["UNION_MEMBER_REMOVED N"]],
    ["type Query { n: N m: M } union N = A | B union M = B type A { a: Int } type B { b: Int }",
      "type Query { n: M m: M } union N = A | B union M = B type A { a: Int } type B { b: Int }",
      "{ n {\n ... on A { a }\n} }", ["FIELD_TYPE_CHANGED Query.n"]],
    ["schema { query: Q } type Q implements I { a: Int } interface I { a: Int }",
      "schema { query: R } type R { a: Int } type Q { a: Int } type I { a: Int }",
      "{ ...F }\nfragment F on I { a }", ["ROOT_OPERATION_TYPE_CHANGED", "TYPE_KIND_CHANGED I"]],
    ["interface P { a: Int } type A implements P { a: Int x: Int } type B implements P { a: Int x: Int } type Query { p: P }",
      "interface P { a: Int } type A implements P { a: Int x: Int } type B implements P { a: Int x: Int! } type Query { p: P }",
      "{ p { ... on A { x } ... on B { x } } }", ["FIELD_TYPE_CHANGED B.x"]],
    ["type Query { a(i: Int): Int }", "type Query { a(i: String @deprecated): Int }", "{ a(i: 1) }", ["ARGUMENT_TYPE_CHANGED Query.a(i:)"]],

    ["type Query { u: U } type U { v: V w: V } type V { a: Int } type W { b: Int }",
      "type Query { u: U } type U { v: W w: V } type V { a: Int } type W { b: Int }",
      "{ u { ...F } }\nfragment F on U {\n v {\n  a\n }\n w { a }\n}", ["FIELD_TYPE_CHANGED U.v"]],
    ["type Query { u: U v: V } type U { v: V } type V { a: Int } type W { b: Int }",
      "type Query { u: U v: W } type U { v: W } type V { a: Int } type W { b: Int }",
      "{\n v { __typename }\n u {\n  ...F\n }\n}\nfragment F on U {\n v {\n  a\n }\n}", ["FIELD_TYPE_CHANGED U.v"]],
    ["type Query { u: U } type U { v: V } type V { a: Int } type W { b: Int }",
      "type Query { u: U } type U { v: W } type V { a: Int } type W { b: Int }",
      "{\n u {\n  ... on U {\n   ... {\n    x: v {\n     a\n    }\n   }\n  }\n }\n}", ["FIELD_TYPE_CHANGED U.v"]],
    ["interface P { a: Int } type A implements P { a: Int x: Int } type B implements P { a: Int x: Int } type Query { p: P }",
      "interface P { a: Int } type A implements P { a: Int x: Int } type B implements P { a: Int x: String } type Query { p: P }",
      "{\n p {\n  ... on A { x }\n  ... on B { x }\n }\n}", ["FIELD_TYPE_CHANGED B.x"]],
    ["interface N { id: ID } type A implements N { id: ID } type B implements N { id: ID } type Query { n: N }",
      "interface N { id: ID } type A implements N { id: ID } type B { id: ID } type Query { n: N }",
      "{\n n {\n  ...X\n }\n}\nfragment X on B { id }", ["IMPLEMENTED_INTERFACE_REMOVED B"]],

    ["input I { x: Int } input J { y: Int } type Query { a(i: I k: Int): Int }", "input I { x: Int } input J { y: Int } type Query { a(i: J k: String): Int }",
      "query($k: Int) {\n a(\n  i: {\n   x: 1\n  }\n  k: $k)\n}", ["ARGUMENT_TYPE_CHANGED Query.a(i:)", "ARGUMENT_TYPE_CHANGED Query.a(k:)"]],
    ["input I { x: Int } input J { x: Int y: Int! } type Query { a(i: I): Int }", "input I { x: Int } input J { x: Int y: Int! } type Query { a(i: J): Int }",
      "{ a(i: {x: 1}) }", ["ARGUMENT_TYPE_CHANGED Query.a(i:)"]],
    ["type Query { a(i: Int j: Int): Int }", "type Query { a(i: Int! j: String): Int }", "{ a(j: null) }", ["ARGUMENT_TYPE_CHANGED Query.a(i:)"]],
    ["directive @d repeatable on FIELD type Query { a: Int }", "type Query { a: Int }", "{\n a @d\n  @d\n}", ["DIRECTIVE_REMOVED @d"]],
    ["directive @d on FIELD | OBJECT type Query { a: Int }", "directive @d(n: Int! m: Int!) on OBJECT type Query { a: Int }", "{ a @d }",
      ["DIRECTIVE_LOCATION_REMOVED @d"]],
    ["directive @d(n: Int) on FIELD directive @e(n: Int) on FIELD type Query { a: Int }",
      "directive @d on FIELD directive @e on FIELD type Query { a: Int }",
      "{ a @d(\n  n: 1) @e }", ["DIRECTIVE_ARGUMENT_REMOVED @d(n:)"]]
  ].freeze

  # [change, old schema, new schema, operation, how the uses match]
  CONFIDENCES = [
    ["TYPE_REMOVED T", "interface N { a: Int } type T implements N { a: Int } type S implements N { a: Int } type Query { n: N t: T }",
      "interface N { a: Int } type S implements N { a: Int } type Query { n: N }",
      "{ n { ... on T { a } } t { __typename } }", %w[direct direct return_type]],
    ["IMPLEMENTED_INTERFACE_REMOVED T", "interface N { a: Int } type T implements N { a: Int } type S implements N { a: Int } type Query { n: N }",
      "interface N { a: Int } type T { a: Int } type S implements N { a: Int } type Query { n: N }",
      "{ n { ... on T { a } } }", %w[return_type direct]],
    ["TYPE_REMOVED F", "input F { a: Int } type Query { a(f: F): Int }", "type Query { a: Int }",
      "query Q($f: F) { a(f: $f) b: a(f: {a: 1}) }", %w[type_level direct]],
    ["DIRECTIVE_ARGUMENT_ADDED @d(n:)", "directive @d on FIELD | OBJECT type Query { a: Int }", "directive @d(n: Int!) on OBJECT type Query { a: Int }",
      "{ a @d }", []]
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

  def test_says_how_a_use_matches_a_change
    CONFIDENCES.each do |name, old, new, operation, expected|
      change = check(old, new, operation).changes.find { |item| "#{item.type} #{item.coordinate}" == name }
      assert_equal expected, change.related_operations.map { |use| use.fetch(:match) }, operation
    end
  end

  def test_blames_the_change_that_is_closest_to_the_error
    CAUSES.each do |old, new, operation, expected|
      entry = check(old, new, operation).broken_operations.fetch(0)
      blamed = entry.fetch(:caused_by).map { |cause| cause.values_at(:type, :coordinate).compact.join(" ") }
      assert_equal expected, blamed.sort, "#{operation}: #{entry.fetch(:errors).map { |error| error.fetch(:message) }}"
      refute entry.fetch(:unattributed), operation
    end
  end

  def test_links_a_tracked_directive_to_the_uses_of_its_target
    result = check("directive @tag on OBJECT | FIELD_DEFINITION type Query { t: T a: Int } type T { b: Int c: Int }",
      "directive @tag on OBJECT | FIELD_DEFINITION type Query { t: T a: Int } type T @tag { b: Int @tag c: Int }",
      "query B { t { b } } query C { t { c } } query Other { a }", policy: {applied_directives: {track: ["tag"]}})
    uses = result.changes.to_h { |change| [change.subject.fetch(:target), change.related_operations.map { |use| use.values_at(:operation, :match) }] }
    assert_equal({"T" => [%w[B return_type], %w[C return_type]], "T.b" => [%w[B direct]]}, uses)
  end

  def test_does_not_blame_a_change_in_another_file
    result = check("type Query { t: T u: U } type U { t: T } type T { a: Int c: Int } type V { c: Int }",
      "type Query { t: V u: U } type U { t: V } type T { a: Int c: Int } type V { c: Int }",
      "{\n t {\n  c\n }\n u {\n  ...F\n }\n}", fragments: "fragment F on U {\n t {\n  a\n }\n}")
    refute_includes result.broken_operations.fetch(0).fetch(:caused_by).map { |cause| cause.fetch(:coordinate) }, "Query.t"

    result = check("directive @d(n: Int) on FIELD directive @e(n: Int) on FIELD type Query { a: Int b: Int }",
      "directive @d on FIELD directive @e on FIELD type Query { a: Int b: Int }",
      "{ a @d(n: 1) ...F }", fragments: "fragment F on Query { b @e }")
    assert_equal ["@d(n:)"], result.broken_operations.fetch(0).fetch(:caused_by).map { |cause| cause.fetch(:coordinate) }
  end

  def test_does_not_blame_a_change_on_the_same_line_of_another_file
    result = check("interface N { a: Int } interface I { x: Int } interface M { a: Int }
      type A implements N & I { a: Int x: Int } type B implements M { a: Int } type C implements M { a: Int } type Query { n: N m: M }",
      "interface N { a: Int } interface I { x: Int } interface M { a: Int }
      type A implements N { a: Int x: Int } type B { a: Int } type C implements M { a: Int } type Query { n: N m: M }",
      "{ n { ... on I { x } } ...F }", fragments: "fragment F on Query { m { a } }")
    entry = result.broken_operations.fetch(0)
    assert_equal ["A"], entry.fetch(:caused_by).map { |cause| cause.fetch(:coordinate) }
  end

  def test_blames_each_change_that_takes_the_last_common_object_away
    types = "interface I { x: Int } type A { a: Int } type B { b: Int } type C implements I { x: Int }"
    result = check("#{types} union N = A | B | C type Query { n(i: Int): N c: C }", "#{types} union N = B type Query { n: N c: C }",
      "{ n(i: 1) { ... on A { a } ... on I { x } } }")
    entry = result.broken_operations.fetch(0)
    assert_equal ["ARGUMENT_REMOVED Query.n(i:)", "UNION_MEMBER_REMOVED N", "UNION_MEMBER_REMOVED N"],
      entry.fetch(:caused_by).map { |cause| cause.values_at(:type, :coordinate).join(" ") }.sort
  end

  def test_an_allowed_change_of_nullability_allows_the_conflict_it_causes
    old, new = %w[Int Int!].map do |type|
      "interface P { a: Int } type A implements P { a: Int x: Int } type B implements P { a: Int x: #{type} } type Query { p: P }"
    end
    allow = [{change: "FIELD_TYPE_CHANGED", coordinate: "B.x", reason: "agreed"}]
    results = [[], allow].map { |entries| check(old, new, "{ p { ... on A { x } ... on B { x } } }", policy: {allow: entries}).exit_status }
    assert_equal [1, 0], results
  end

  def test_an_operation_that_was_invalid_is_not_related_to_a_change
    result = check("type Query { a: Int b: Int }", "type Query { b: Int }", "query Used { a } query Other { a missing }")
    assert_equal ["Used"], result.changes.fetch(0).related_operations.map { |use| use.fetch(:operation) }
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

  def check(old, new, operations, fragments: "", **config)
    Dir.mktmpdir("graphql-operation-impact") do |directory|
      files = {"old" => old, "new" => new, "operations" => operations, "fragments" => fragments}.to_h do |name, source|
        path = File.join(directory, "#{name}.graphql")
        File.write(path, source)
        [name, path]
      end
      GraphQL::SchemaChange.check(old: files["old"], new: files["new"], documents: files.values_at("operations", "fragments"), config: {version: 1, **config})
    end
  end
end
