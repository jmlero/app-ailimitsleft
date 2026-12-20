# AGENTS.md

Notes for AI coding agents working on this repo.

## What it is

ailimitsleft is a small native macOS menu bar app (Swift, SwiftUI `MenuBarExtra`, macOS 14+). It shows 5 hour and weekly limits, tokens and estimated API cost for Claude Code, Codex and Antigravity, read from local log files only.

## Build and check

- Build, install to `~/Applications` and start: `./build.sh`
- Print all numbers in the terminal: `swift build -c release && .build/release/ailimitsleft --dump`
- Render the panel to a PNG: `.build/release/ailimitsleft --panel /path/out.png`
- Render a sample menu bar icon to a PNG: `.build/release/ailimitsleft --icon /path/out.png`
- Run the tests: `./test.sh` (plain `swift test` also works with Xcode; with only the Command Line Tools the script adds the Testing library paths)

## Files

| File | What it does |
|---|---|
| `Sources/ailimitsleft/App.swift` | App entry, `Store` (refresh timer, state, menu bar icon), `scanAll` shared with `--dump`, formatting |
| `Sources/ailimitsleft/Views.swift` | All SwiftUI views of the panel |
| `Sources/ailimitsleft/Limits.swift` | Codex limits from session logs, real Claude limits saved by the status line script, local 5h and weekly window estimate |
| `Sources/ailimitsleft/Usage.swift` | Parses local `.jsonl` logs into token records (a grown file only from where it stopped), totals per period |
| `Sources/ailimitsleft/Prices.swift` | API prices, local budgets, `PriceBook` (price lookup per model), safe loading of the editable copies in `~/Library/Application Support/ailimitsleft/` |
| `Sources/ailimitsleft/Dump.swift` | `--dump`, `--panel` and `--icon` modes |
| `Tests/ailimitsleftTests/` | Parser, incremental read, window and config tests, with made-up log lines only |
| `scripts/claude-statusline.sh` | Claude Code status line: saves only `rate_limits` to the app's folder, one file per account |
| `build.sh` | Builds `ailimitsleft.app`, ad-hoc signs it, installs it |
| `test.sh` | Runs the tests |

## Hard rules

1. Offline. No network calls of any kind, not even `localhost`.
2. Read only. Never write to any tool's files, never read Keychain, login or auth files.
3. No subprocesses (`security`, `ps`, `lsof`, `pgrep` or others).
4. The app writes only to its own folder in `~/Library/Application Support/ailimitsleft/`.
5. No account risk: only data the tools write or hand over through documented features. Never call a usage API or reuse a login, even if it would be more exact.
6. Keep it light on battery: rescan only changed files, no timers faster than the 10 minute refresh.

## Style

- Plain, simple English in code comments, UI text and docs. No em dashes.
- No personal data in the repo: no names, emails, account details, usage numbers or local paths.
