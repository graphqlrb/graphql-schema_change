# Changelog

## 0.1.0 (unreleased)

- Initial release.
- Name the operations that a change breaks in the `compact`, `github` and `sarif` formats too.
- Accept an allowed removal that leaves a variable of an operation unused.
- Fail when no file matches `--documents`, instead of passing without a check of any operation.
- Show the old and new value of a change, and the operations that use it, in the `compact`, `github` and `sarif` formats too.
- Classify the removal of the default value of a required directive argument as `breaking`, like that of a field argument. It was `dangerous`, although operations that omit the argument become invalid.
