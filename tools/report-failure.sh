#!/usr/bin/env bash
# Surface a build failure as GitHub Actions annotations.
#
# CI logs cannot be pulled from every environment, but check-run annotations
# are readable through the REST API. The interesting part of a parallel kernel
# build log is never the tail (make keeps going after the failing file), so
# grep for the error lines and attach those.
set -uo pipefail

LOG="${1:-}"
LINES="${LINES:-40}"
GREPLINES="${GREPLINES:-120}"
MAXCHARS="${MAXCHARS:-60000}"

if [ -z "$LOG" ] || [ ! -f "$LOG" ]; then
	echo "::error::no log file to report ($LOG)"
	exit 0
fi

PAT='error:|Error [0-9]+|ERROR:|fatal error|No such file or directory|undefined reference|cannot find|not found|Permission denied|No space left|Killed|internal compiler error|segmentation fault|ld.lld: error|clang: error|make\[[0-9]+\]: \*\*\*|unable to select|no such package|conflicts with|required by|satisfies constraint|Could not'

echo "===== $LOG ====="
echo "----- error-ish lines -----"
grep -nE "$PAT" "$LOG" | tail -n "$GREPLINES"
echo "----- tail -----"
tail -n "$LINES" "$LOG"

{
	grep -nE "$PAT" "$LOG" | tail -n "$GREPLINES"
	echo "===== tail ====="
	tail -n "$LINES" "$LOG"
} | python3 -c '
import sys
msg = sys.stdin.read().replace("\n", "%0A")
if len(msg) > int(sys.argv[1]):
    msg = msg[:int(sys.argv[1])] + "%0A(truncated)"
print("::error title=build-failure::" + msg)
' "$MAXCHARS"
