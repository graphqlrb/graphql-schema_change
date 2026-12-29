# Changelog

## 0.1.0 (unreleased)

- Initial release.
- Name the operations that a change breaks in the `compact`, `github` and `sarif` formats too.
- Accept an allowed removal that leaves a variable of an operation unused.
- Fail when no file matches `--documents`, instead of passing without a check of any operation.
- Show the old and new value of a change, and the operations that use it, in the `compact`, `github` and `sarif` formats too.
- Classify the removal of the default value of a required directive argument as `breaking`, like that of a field argument. It was `dangerous`, although operations that omit the argument become invalid.
- Find the change that breaks an operation for errors inside fragments, conflicting fields (also after a safe change to a non-null type), other fields of an input object, and several directives. An `allow` entry for that change did not let the operation pass.
- Name the coordinate of an unused or expired `allow` entry, and report each of them. Entries for the same kind of change appeared as one.
- Describe every option of `policy` in docs/policy.md.
- Find the operations that a change breaks in JavaScript, TypeScript, Vue, and Svelte files, such as ``gql`query { id }` ``. They had to be exported to `.graphql` files first.
- Describe each kind of change in SARIF reports and link its reference, which GitHub code scanning shows.
- Report the line of the changed element instead of the first line of its description.
- Report only the error that a removed field causes, and not also that the variables of its arguments are unused.
- List the broken operations first in Markdown reports, and name at most five operations for a change. In a large change, the table of changes left no room for the operations.
- Show the file and line of each broken operation in text and Markdown reports.
- Accept `documents.aliases`, the directories that aliases in `#import` comments stand for.
- Do not lower a breaking change to `dangerous` under `closed_world` when a `${...}` in a JavaScript template can select the element.
- Check the other operations of a JavaScript file that has a template which cannot be read.
- Show the file and line of each warning in text and Markdown reports.
- Check operations that spread a fragment with several equal definitions, such as those of a `.graphql` file and of the code generated from it. They were reported as unclear.
- Validate an operation as Apollo Client sends it, without the parts marked with `@client` and without `@connection`, `@nonreactive` and `@unmask`. Such operations counted as already invalid, so that a change which breaks them was not found.
- Validate the operations in ``graphql`...` `` templates as Relay sends them, with the arguments that `@arguments` passes and without its directives. They counted as already invalid. The `closed_world` policy does not call fields such as `id` unused, because the Relay compiler adds them to operations.
- Do not stop with an internal error when a change breaks an operation inside a list of input objects, such as `items: [{id: 1}]`.
- Classify a change of a union that no field returns like any other when one of its members is reachable. It was `safe`, but an operation can name the union in a fragment.
- Find the change that breaks an operation when a fragment on an interface or union no longer fits, when a scalar becomes an enum, when a field returns another type whose fields take other arguments, and when an input object with `null` for its only field becomes `@oneOf`. The cause was unknown, and an `allow` entry for the change did not allow the operation.
- Relate the operations that give a value for a scalar to a change of the scalar. Only variables of its type counted.
- Relate a change of a directive argument only to the operations that give or omit the argument, like that of a field argument. All operations with the directive were listed.
- Name fewer changes that did not cause an error, such as an interface that types stop implementing next to a removed field, or `U` to `[U]` when `U` itself becomes a scalar.
