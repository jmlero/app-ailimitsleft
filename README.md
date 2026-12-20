# ailimitsleft

A small macOS menu bar app that shows your AI subscription usage for Claude Code, Codex and Antigravity.

Written in Swift and SwiftUI. Needs macOS 14 or later and the Swift toolchain (Xcode or the Command Line Tools).

The menu bar shows a tiny icon (about 16 points wide) with two rows of mini life bars: top row is the 5 hour limit, bottom row is the weekly limit. One column per tool, filled with how much is left. Green above 50%, yellow 20 to 50%, red below 20%, dark red when used up.

Click it to see:

- 5 hour and weekly limit per tool: % left and when it resets
- Tokens and estimated API cost for today, last 7 days and last 30 days

## Privacy

- 100% offline and read only. Zero network calls (no external APIs, not even `localhost`).
- Never reads Keychain, login or auth files.
- Never starts other programs (`security`, `ps`, `lsof`, `pgrep`).
- Nothing ever leaves your Mac.

Every 10 minutes (paused while the display is asleep) it rescans only the local `.jsonl` log files that changed. A file that only grew is read from where the last scan stopped.

## Install

```
./build.sh
```

This builds `ailimitsleft.app`, copies it to `~/Applications` and starts it. Use the "Open at login" checkbox in the panel to start it automatically.

Check the numbers from the terminal:

```
.build/release/ailimitsleft --dump
```

Run the tests:

```
./test.sh
```

## Where the data comes from

| | Limits (5h, week) | Tokens and cost |
|---|---|---|
| Claude Code | Real limits from the Claude Code status line (see below), else a local estimate vs `budgets.json` | `~/.claude/projects/**/*.jsonl` |
| Claude (2nd) | Same, shown only if `~/.claude-personal` exists | `~/.claude-personal/projects/**/*.jsonl` |
| Codex | Last `rate_limits` written in the session logs | `~/.codex/sessions/**/*.jsonl` |
| Antigravity | Local estimate: usage in the current 5h and weekly window vs `budgets.json` | `~/.gemini/antigravity*/brain/**/transcript_full.jsonl` |

### Real Claude limits

Claude Code passes your real 5 hour and weekly limits to its status line script. `scripts/claude-statusline.sh` (copied by `build.sh` to `~/Library/Application Support/ailimitsleft/`) keeps only those limits in that folder and prints a short status line. Turn it on in `~/.claude/settings.json`, and in the settings of a second account:

```json
"statusLine": { "type": "command", "command": "sh \"$HOME/Library/Application Support/ailimitsleft/claude-statusline.sh\"" }
```

This is a normal Claude Code feature: the app makes no network call and reads no login data. The numbers update with every Claude Code message. Calls logged after the last update are added at the rate the real numbers show. Once a window resets, the app estimates again from the real reset time. Needs `jq` (part of macOS 15 and later). Usage on claude.ai or other computers shows up with your next Claude Code message.

### Local estimate

Antigravity does not write its limits to local logs, and Claude only does through the status line, so otherwise the app estimates them. Edit `~/Library/Application Support/ailimitsleft/budgets.json` (button "Budgets" in the panel) to set the 5h and weekly USD-equivalent budgets that match your plan.

A window starts with your first call (rounded down to the hour) and resets all at once 5 hours (or 7 days) later. The next call after that starts a new one.

### Calibrate the estimate

Compare a card with the real numbers from the tool itself (for example the Antigravity CLI quota screen):

1. Budget: the card shows the USD used in the current window. Set the budget to `USD used / real % used`. Example: $3 used while the tool says 12% used gives a budget of $25.
2. Weekly reset: if the tool's weekly reset does not follow your first call, copy one real reset time into `weeklyResetAt`. Weeks then line up with it.

```json
"Antigravity" : { "fiveHourUSD" : 25, "weeklyUSD" : 75, "weeklyResetAt" : "2026-01-08T10:00:00+01:00" }
```

If `budgets.json` or `prices.json` has a typo, the app keeps your file, uses the defaults and shows a warning in the panel.

## Cost

Cost is what the same tokens would cost on the pay-as-you-go API, not what you pay. Prices are in
`~/Library/Application Support/ailimitsleft/prices.json` (button "Prices" in the panel). Keys are model id prefixes; the longest match wins.

## Second Claude account (optional)

If you use a second Claude Code account, run it with its own config folder:

```
CLAUDE_CONFIG_DIR=~/.claude-personal claude
```

The app then shows it as its own column, "Claude (2nd)".

## License

Apache 2.0, see `LICENSE`.
