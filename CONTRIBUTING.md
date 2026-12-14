# Contributing

Search existing issues before opening a new one. For major changes, discuss the scope in an issue first.

## Pull requests

Keep changes focused, explain the problem and resulting behavior, and verify that all checks pass before pushing:

```sh
make ci
```

Add regression tests in `spec/` (for Lua plugin logic) or `server/` (for the companion HTTP server) for any behavior change, and update translations in `lua/locale/` when UI strings change.

## Commit conventions

This repository uses [Conventional Commits](https://www.conventionalcommits.org/) (`feat:`, `fix:`, `perf:`, `docs:`, `test:`, `chore:`, `ci:`) to drive automated `semantic-release` versioning.
