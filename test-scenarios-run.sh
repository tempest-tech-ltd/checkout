#!/bin/bash
# Runs test-scenarios.sh and compares the result with test-scenarios-known.txt,
# the list of the cases that fail by decision. Exit 0: those cases failed for
# the reason given there, the others passed.
#
#   ./test-scenarios-run.sh            run under bash
#   SH=dash ./test-scenarios-run.sh    run the script under dash
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
CASES=84
R=$(mktemp -d) || exit 1

TEST_RESULTS_DIR=$R bash "$HERE/test-scenarios.sh" < /dev/null
RC=$?
echo

RED=
red() { RED=1; echo "RED: $1"; }
red_case() {
	red "$1 $2"
	[ -f "$R/$1/case.log" ] && tail -n 15 "$R/$1/case.log" | sed 's/^/    /'
}
known() { grep -q "^$1 " "$HERE/test-scenarios-known.txt"; }
# Git for Windows has the creation time of a file in place of ctime, so it does
# not see an edit that keeps size and time. There, and only there, these two
# cases may fail, with that edit still in the file.
unseen_edit() {
	[ "${MSYSTEM:-}" ] || return 1
	case $1 in stat-local | stat-global) ;; *) return 1 ;; esac
	[ "$(tail -n 1 "$R/$1/case.log")" = 'FAIL: tracked path differs: a' ] &&
		printf 'BAD\n' | cmp -s - "$R/$1/target/a"
}

WANT_RC=0
[ -f "$R/results.tsv" ] || : > "$R/results.tsv"
while IFS=$'\t' read -r NAME RESULT; do
	case $RESULT in
		PASS)
			known "$NAME" && red_case "$NAME" "passes, and the list says it fails" ;;
		FAIL)
			WANT_RC=1
			unseen_edit "$NAME" && echo "Expected on Windows: $NAME fails" && continue
			known "$NAME" || red_case "$NAME" "fails, and is not in the list"
			# A case of the list may fail only for the reason the list gives. The
			# last line of its log is the check that stopped it.
			WHY=
			case $NAME in
				linked-worktree) WHY="linked checkout still resolves (expected '$(cat "$R/A")', got '')" ;;
				foreign-broken-config) WHY='checkout returned zero' ;;
				held-skip)
					WHY='tracked path differs: sub/b'
					[ ! -e "$R/$NAME/target/sub/b" ] || red_case "$NAME" "leaves a file with other content, not a missing one" ;;
			esac
			[ -z "$WHY" ] || [ "$(tail -n 1 "$R/$NAME/case.log")" = "FAIL: $WHY" ] ||
				red_case "$NAME" "fails for another reason than '$WHY'" ;;
		SKIP)
			# What the suite cannot set up without symlinks, or where directory
			# permissions do not stop a delete.
			case $NAME in
				metadata-gitlink | metadata-dangling | metadata-target-refs | metadata-store-refs) ;;
				overlap-alias | readonly-debris) ;;
				*) red_case "$NAME" "is skipped, and nothing it needs can be missing" ;;
			esac ;;
		*)
			red_case "$NAME" "has no result" ;;
	esac
done < "$R/results.tsv"

NAMES=$(cut -f 1 "$R/results.tsv" | sort -u | wc -l | tr -d ' ')
[ "$NAMES" = "$CASES" ] || red "$NAMES different cases ran, not $CASES"
[ "$RC" = "$WANT_RC" ] || red "the suite ended with exit code $RC, not $WANT_RC as its results say"

if [ "$RED" ]; then
	echo "The files of every case are in $R"
	exit 1
fi
echo "As expected: the cases that failed are those of test-scenarios-known.txt"
# One case leaves a directory without write permission.
chmod -R u+rwX "$R"; rm -rf "$R"
