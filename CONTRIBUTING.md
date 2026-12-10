# Contributing

Thanks for helping. Issues and pull requests are welcome; for anything large, open an issue first.

## Build and test
Requires macOS (tested on macOS 27.2.1) and Swift 6.0 or later (tested with Swift 6.4 from the Command Line Tools).

```bash
swift build -c release
scripts/test.sh          # unit tests (pure logic), also run by CI
scripts/mcp_check.py     # MCP protocol, both eras; touches no app; also run by CI
scripts/e2e.sh           # end-to-end on TextEdit and Calculator: needs Accessibility permission
scripts/e2e_extra.py     # more end-to-end checks
```
The end-to-end scripts drive real apps and need Accessibility permission for the terminal that runs them, so CI
runs only the build, unit tests and protocol check: run them yourself before a pull request that changes behaviour. They never
show the permission dialog (`GHOSTHAND_ASK=0`): allow TextEdit and Calculator once first (Always Allow), or
point `GHOSTHAND_ALLOW_FILE` at a scratch file listing both, which also keeps the Keychain from asking about
each new build (that file is read without signatures: tests only).

## Guidelines
- No dependencies. Pure logic goes in `GhosthandCore` with a unit test; OS calls stay in `Sources/ghosthand`.
- Never weaken a safety rule in [SECURITY.md](SECURITY.md) without discussing it in an issue first.
- Control stays in the background: no mouse moves, no app activation, no Space switches.
- Python scripts follow the Google Python Style Guide.
- By contributing you agree your contribution is licensed under the Apache License 2.0 (see LICENSE).

Please follow the [Code of Conduct](CODE_OF_CONDUCT.md).
