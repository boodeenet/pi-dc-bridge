# Instructions for my fellow AI friends

## Technical considerations
- External dependencies should be kept reasonably small.
- Code is written with TDD in mind. Each bugs or regression should be covered by a test preventing them from reappearing. 
- Never call `String.to_atom/1` on user input or unvalidated config values. Map known values to atoms explicitly or keep them as strings.

## Tests
- Prefer `start_supervised!/1` to start processes in tests so they are cleaned up between tests.
- Avoid `Process.sleep/1` and `Process.alive?/1`. To wait for a process to finish, use `Process.monitor/1` and assert on the DOWN message. To wait for a process to handle prior messages, use `_ = :sys.get_state/1`.
- Use `async: true` only when the test owns its own rows and mutates no process-wide state. Keep tests that replace global modules, change application config, or own shared resources synchronous.
- Assert invariants directly instead of through timing. Key assertions on stable identities such as record IDs.

## Changelog
- Always add an entry to `CHANGELOG.md` for every user-facing change (new feature, bug fix, behavior change) before committing. Bullets are for users of the previous published version: what they can do, what they must configure, or what existing behavior changed.
- Do not changelog CI, harness, tooling, or other changes with no user effect. Do not changelog polish or bugfixes of a feature that is itself new in the unpublished version.
- Treat the version in `mix.exs` as unpublished until a matching git tag exists. While unpublished, append entries to that existing `# vX.Y.Z` section and do not bump `mix.exs`.
- Only start a new `# vX.Y.Z` section and bump `mix.exs` when the current version already has a matching git tag and that section has at least one user-facing bullet. Do not create an empty changelog heading or a git tag.

## Session workflow
- Read README.md and recent git history for context before editing. Milestone scope is agreed in the session; there is no milestone document.
- Commit messages follow the Conventional Commits convention.
- Gitflow: implement on feature/<name>, merge to dev with --no-ff, push to origin for review.`master` once a release is ready to be tagged and published.
- Before each code commit, have an adversarial reviewer subagent look at that commit's diff only (not unrelated work). Ask it to look for bugs, security issues, missed requirements, and broken edge cases, and to label each finding bug, suggestion, or nit. A nit is wording, naming, or formatting that changes no behavior.
  - Fix every bug and suggestion, apply nits, then commit. Do not commit while a bug or suggestion is open.
  - Run one review pass per code commit. Re-review only when a pass reports a bug or suggestion, and repeat until only nits remain.
  - Skip the reviewer for docs-only, changelog, and formatting commits.
