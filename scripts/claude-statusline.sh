#!/bin/sh
# Claude Code status line for ailimitsleft.
#
# Claude Code runs this script itself and passes the session data on stdin, including the real
# 5 hour and weekly limits of your plan (rate_limits). This script keeps only rate_limits and a time
# stamp in the app's own folder, so the menu bar app can show the real numbers without any network
# call and without reading any login data. It then prints a short status line.
#
# Set it up in ~/.claude/settings.json (and in the settings of a second account, if you have one):
#   "statusLine": { "type": "command", "command": "sh \"$HOME/Library/Application Support/ailimitsleft/claude-statusline.sh\"" }

input=$(cat)
dir="$HOME/Library/Application Support/ailimitsleft"
# One file per account: "claude" for ~/.claude, "claude-personal" for ~/.claude-personal.
account=$(basename "${CLAUDE_CONFIG_DIR:-$HOME/.claude}")
account=${account#.}

if command -v jq >/dev/null 2>&1; then
  limits=$(printf '%s' "$input" | jq -c 'select(.rate_limits != null) | {saved: now, rate_limits: .rate_limits}' 2>/dev/null)
  if [ -n "$limits" ]; then
    mkdir -p "$dir"
    tmp="$dir/.claude-limits-$account.tmp"
    printf '%s\n' "$limits" > "$tmp" && mv "$tmp" "$dir/claude-limits-$account.json"
  fi
  printf '%s' "$input" | jq -r '[.model.display_name // empty,
      (.rate_limits.five_hour.used_percentage | select(. != null) | "5h \(floor)%"),
      (.rate_limits.seven_day.used_percentage | select(. != null) | "week \(floor)%")] | join(" · ")' 2>/dev/null
fi
