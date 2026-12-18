# Instructions for my fellow AI friends

## Technical considerations
- External dependencies should be kept reasonably small.
- Code is written with TDD in mind. Each bugs or regression should be covered by a test preventing them from reappearing. 

## Session workflow
- Milestone requests: read DEVLOG.md, README.md and docs/roadmap.md, identify the next unshipped milestone, freeze its acceptance criteria before editing.
- Commit messages follow the Conventional Commits convention.
- Gitflow: implement on feature/<name>, merge to dev with --no-ff, push to origin for review.`master` once a release is ready to be tagged and published.
- Log completed work in DEVLOG.md; Try to keep entry shorts.
