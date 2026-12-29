# GraphQL Schema Change

Compare two GraphQL schemas for breaking, dangerous and safe changes. Optionally
check existing operations against both schemas to find newly invalid operations
and changes that affect the requests or responses they use.

## Installation

This gem is unreleased. Place a `graphql-lint_core` checkout beside this
repository or set `GRAPHQL_LINT_CORE_PATH` to its location, then run
`bundle install`. Bundler uses RubyGems when a local Core checkout is unavailable.

## Quick start

```sh
bundle exec ruby exe/graphql-schema-change check --old before.graphql --new after.graphql
bundle exec ruby exe/graphql-schema-change check --old git:HEAD:schema.graphql --new schema.graphql \
  --documents 'operations/**/*.graphql' --format json
bundle exec ruby exe/graphql-schema-change explain FIELD_TYPE_CHANGED
```

To use the Ruby API:

```ruby
require "graphql/schema_change"

result = GraphQL::SchemaChange.check(old: "before.graphql", new: "after.graphql")
result.changes.select(&:breaking?).each { |change| puts change.coordinate }
puts result.exit_status
```

Run `graphql-schema-change init` to create `.graphql-schema-change.yml`. The
default policy fails on breaking changes or newly invalid operations. Use
`policy.allow` with a reason to approve individual changes, and
`--format github` to surface findings as GitHub Actions annotations. The
[policy reference](docs/policy.md) describes every option. See the
[shared configuration](https://github.com/graphqlrb/graphql-lint_core/blob/main/docs/configuration.md)
for schema sources and output formats.

The files of `--documents` can also be JavaScript, TypeScript, Vue, or Svelte, as
in `src/**/*.{ts,tsx}`. The tool reads the operations in templates that are marked
with `gql`, `graphql`, or `/* GraphQL */`. It leaves out what Apollo Client does not
send, such as the fields marked with `@client`. In ``graphql`...` `` templates, it
checks what Relay sends, with the arguments that `@arguments` passes to a fragment.

If several files define a fragment of the same name, a comment such as
`#import "~/user.fragment.graphql"` selects one. Set the directory of `~` in the
configuration file, as in `documents: { aliases: { "~": app/javascript } }`.

In CI, fetch the base revision before running a check with a `git:` source.

The tool reports what the supplied operations use. Variable inputs are matched
by type because their runtime values are unavailable. Use only trusted
configuration and Ruby files because `require` and `ruby:` execute Ruby code.

## Compatibility classifications

The checker uses input reachability and output guarantees to classify changes.
A field that becomes nullable can break the response contract while known
operations continue to validate. See the [change catalog](docs/changes.md) for
the IDs you can use in `policy.allow` and `policy.overrides`.
To classify changes as GraphQL.js does, set `policy.classification_profile` to
`conservative` and `policy.unreachable` to `keep`. Both then find the same breaking
and dangerous changes between versions of the public schemas of GitHub and Saleor.

The development tests compare supported changes against
`graphql-schema_comparator` 1.2.1. This checker also detects changes to
`@oneOf`, directive repeatability, tracked directive applications, and
`@specifiedBy`. It reports GraphQL schema coordinates such as
`Query.results(first:)`.

## Development

Run `bundle exec rake test docs:check build` at this repository's root, and
`bundle exec rake random`, which changes random schemas and compares the result with
what graphql-ruby says about random operations. Run
`bundle exec rake docs:generate` after changing the change catalog. This gem has its
own version and accepts Core 0.1.x. Before Core is published, GitHub CI can
use a public Core checkout named by the `GRAPHQL_LINT_CORE_REPOSITORY`
repository variable (`owner/repository`). The release workflow resolves Core
from RubyGems.

## License

MIT.
