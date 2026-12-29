#!/bin/bash
# Runs test-scenarios.sh and compares the result with test-scenarios-known.txt,
# the list of the cases that fail by decision. Exit 0: those cases failed, the
# others passed.
#
#   ./test-scenarios-run.sh            run under bash
#   SH=dash ./test-scenarios-run.sh    run the script under dash
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
CASES=84
R=$(mktemp -d) || exit 1

TEST_RESULTS_DIR=$R bash "$HERE/test-scenarios.sh"
RC=$?
echo

RED=
red() { RED=1; echo "RED: $1"; }
red_case() {
	red "$1 $2"
	[ -f "$R/$1/case.log" ] && tail -n 15 "$R/$1/case.log" | sed 's/^/    /'
}
known() { grep -q "^$1 " "$HERE/test-scenarios-known.txt"; }

WANT_RC=0
[ -f "$R/results.tsv" ] || : > "$R/results.tsv"
while IFS=$'\t' read -r NAME RESULT; do
	case $RESULT in
		PASS)
			known "$NAME" && red_case "$NAME" "passes, and the list says it fails" ;;
		FAIL)
			WANT_RC=1
			known "$NAME" || red_case "$NAME" "fails, and is not in the list"
			# These two may fail only as a refusal that wrote nothing into the
			# other repository.
			case $NAME in metadata-*-refs)
				cmp -s "$R/$NAME/donor-refs-before" "$R/$NAME/donor-refs-after" ||
					red_case "$NAME" "does not show the refs of the other repository unchanged" ;;
			esac ;;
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
