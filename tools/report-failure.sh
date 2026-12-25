#!/usr/bin/env bash
# Print the tail of a build log as GitHub Actions annotations.
#
# CI logs cannot be pulled from every environment, but check-run annotations
# are readable through the REST API. Emitting the log tail as ::error:: lines
# makes the actual compiler error visible without downloading the run log.
set -uo pipefail

LOG="${1:-}"
LINES="${LINES:-80}"

if [ -z "$LOG" ] || [ ! -f "$LOG" ]; then
	echo "::error::no log file to report ($LOG)"
	exit 0
fi

echo "===== tail of $LOG ====="
tail -n "$LINES" "$LOG"

# One annotation, newlines encoded as %0A so it survives the workflow command.
MSG="$(tail -n "$LINES" "$LOG" | python3 -c 'import sys; print(sys.stdin.read().replace("\n", "%0A"))')"
echo "::error title=build-failure::${MSG}"
