# Policy

The `policy` mapping in `.graphql-schema-change.yml` decides which changes fail the check. This example sets every option:

```yaml
version: 1
old: git:origin/main:schema.graphql
new: schema.graphql
documents: ["operations/**/*.graphql"]
policy:
  fail_on: [breaking]
  warn_on: [dangerous]
  fail_on_broken_operations: true
  classification_profile: standard
  unreachable: downgrade
  report_safe: false
  allow_removal_of_deprecated:
    min_days: 90
  applied_directives:
    track: [auth]
    classification: dangerous
  closed_world:
    enabled: true
    statement: All clients keep their operations in this repository.
  overrides:
    - change: ENUM_VALUE_ADDED
      coordinate: Color.*
      classification: safe
  allow:
    - change: FIELD_REMOVED
      coordinate: Query.legacyUser
      reason: The last client stopped using it in May.
      expires: 2030-06-30
```

## Result

| Option | Default | Meaning |
| --- | --- | --- |
| `fail_on` | `[breaking]` | The classifications that fail the check. |
| `warn_on` | `[dangerous]` | The classifications that are reported as warnings. |
| `fail_on_broken_operations` | `true` | Fail when an operation of `documents` becomes invalid, unless `allow` covers every change that breaks it. `always` fails even then, and `false` never does. |
| `report_safe` | `true` | List the changes classified as `safe`. |

## Classification

| Option | Default | Meaning |
| --- | --- | --- |
| `classification_profile` | `standard` | `conservative` classifies changes as GraphQL.js does. For example, a new optional argument is `dangerous`. |
| `unreachable` | `downgrade` | A change to a type that no root type leads to is `safe`. `keep` classifies it like any other. GraphQL.js does so too. |
| `applied_directives.track` | `[]` | Names of the directives whose applications in the schema are compared. |
| `applied_directives.classification` | `safe` | The classification of a change to one of these applications. |
| `overrides` | `[]` | Give a kind of change another classification, or `ignore` it. The last entry that matches applies. |
| `closed_world` | off | State that `documents` holds every operation that clients send. A breaking change is then `dangerous` if no operation uses the element, provided that all the documents are valid and none breaks. It stays `breaking` if a `${...}` in a JavaScript template can hold a part of an operation, or if the Relay compiler may add the element to operations, such as the field `id`. `statement` is required and appears in the report. |

An entry of `overrides` needs `change`, an ID from the [change catalog](changes.md) that can contain `*`, and `classification`. It can also have a `coordinate` and `impacts`, which has to list all the impacts of the change.

## Exceptions

| Option | Default | Meaning |
| --- | --- | --- |
| `allow` | `[]` | Accept single changes. An entry needs `change`, `coordinate` and `reason`. After the optional `expires` date the entry is an error. |
| `allow_removal_of_deprecated` | `false` | Accept the removal of anything deprecated. With `min_days`, the deprecation reason has to contain a date such as `2026-01-31` that is at least so many days ago. |

In a `coordinate`, `*` stands for one name and `**` for anything: `User.*` matches the fields of `User`, and `User**` also matches their arguments. The option `today` next to `policy` and the environment variable `GRAPHQL_LINT_TODAY` replace the current date.
