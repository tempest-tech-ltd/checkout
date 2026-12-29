#!/bin/bash
# Behavioral integration tests: Bash 3.2+, Git 2.35+, standard Unix utilities.
# Script stdout/stderr is only diagnostic. Exit status means zero/nonzero.
# Each case uses fresh real repositories; expected files come from a separate fixture.
set -u
SCRIPT=${CHECKOUT_SCRIPT:-$(cd "$(dirname "$0")" && pwd -P)/git-checkout.sh}
case "$SCRIPT" in /* | ?:[/\\]*) ;; *) SCRIPT=$PWD/$SCRIPT ;; esac
SH=${SH:-bash}; TEST_FILTER=${TEST_FILTER:-}
if [ -n "${TEST_RESULTS_DIR:-}" ]; then
	mkdir -p "$TEST_RESULTS_DIR" || exit 1
	T=$(cd "$TEST_RESULTS_DIR" && pwd -P)
	[ -z "$(ls -A "$T")" ] || { echo 'TEST_RESULTS_DIR must be empty' >&2; exit 1; }
else
	T=$(mktemp -d) || exit 1
fi
echo "Results: $T"
unset GITHUB_TOKEN CHECKOUT_TOKEN GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE \
	GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE \
	GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT GIT_REPLACE_REF_BASE \
	GIT_SHALLOW_FILE GIT_GRAFT_FILE GIT_ATTR_SOURCE
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=$T/config
export GIT_FETCH_RETRIES=${GIT_FETCH_RETRIES:-1} GIT_FETCH_DELAY=${GIT_FETCH_DELAY:-0}
printf '[init]\n defaultBranch = main\n[user]\n name = Test\n email = test@example.invalid\n' > "$T/config"
PASS=0 FAIL=0 SKIP=0
die() { echo "FAIL: $*" >&2; exit 1; }
equal() { [ "$1" = "$2" ] || die "$3 (expected '$1', got '$2')"; }
present() { [ -e "$1" ] || [ -L "$1" ] || die "missing: $1"; }
absent() { { [ ! -e "$1" ] && [ ! -L "$1" ]; } || die "unexpected: $1"; }
content() { printf '%s\n' "$2" > "$CASE/expected-file"; cmp -s "$CASE/expected-file" "$1" || die "wrong content: $1"; }
success() { [ "$RC" -eq 0 ] || die 'checkout returned nonzero'; }
refused() { [ "$RC" -ne 0 ] || die 'checkout returned zero'; }
cache_kept() { content "$TARGET/KEEP" CACHE; content "$TARGET/out/cache" IGNORED; }

(
	set -e -o pipefail
	git init -q "$T/seed"
	mkdir -p "$T/seed/sub" "$T/expected/A" "$T/expected/B"
	printf 'AAA\n' > "$T/seed/a"; printf 'BBB\n' > "$T/seed/sub/b"
	printf 'old\n' > "$T/seed/old"; printf 'out/\n' > "$T/seed/.gitignore"
	printf 'a filter=review\n' > "$T/seed/.gitattributes"
	printf '\001\002binary\000\377' > "$T/seed/binary"
	git -C "$T/seed" add .; git -C "$T/seed" commit -qm A
	git -C "$T/seed" rev-parse HEAD > "$T/A"
	git -C "$T/seed" archive HEAD | tar -x -C "$T/expected/A"
	printf 'NEW\n' > "$T/seed/a"; rm "$T/seed/old"; printf 'added\n' > "$T/seed/added"
	git -C "$T/seed" add -A; git -C "$T/seed" commit -qm B
	git -C "$T/seed" rev-parse HEAD > "$T/B"
	git -C "$T/seed" archive HEAD | tar -x -C "$T/expected/B"
	git -C "$T/seed" branch future; git -C "$T/seed" tag -a release -m release
	git -C "$T/seed" reset -q --hard "$(cat "$T/A")"; git -C "$T/seed" tag v1
	git clone -q --bare --no-hardlinks "$T/seed" "$T/template.git"
) > "$T/setup.log" 2>&1
SETUP_RC=$?
[ "$SETUP_RC" -eq 0 ] || { echo "Fixture setup failed: $T/setup.log" >&2; exit 1; }
A=$(cat "$T/A"); B=$(cat "$T/B")
HAVE_SYMLINK=
ln -s seed "$T/symlink-probe" 2>/dev/null && [ -L "$T/symlink-probe" ] && HAVE_SYMLINK=1
rm -rf "$T/symlink-probe"
HAVE_PERM=
mkdir -p "$T/permission-probe/d"; : > "$T/permission-probe/d/file"
chmod a-w "$T/permission-probe/d"
rm "$T/permission-probe/d/file" 2>/dev/null || HAVE_PERM=1
chmod u+w "$T/permission-probe/d"; rm -rf "$T/permission-probe"

fixture() {
	ORIGIN=$CASE/origin.git STORE=$CASE/store.git TARGET=$CASE/target
	RUN_ENV=() REQUEST=main RUNS=0
	git clone -q --bare --no-hardlinks "$T/template.git" "$ORIGIN"
}
physical_path() ( cd "$1" && { if [ -n "${MSYSTEM:-}" ]; then pwd -W; else pwd -P; fi; } )
prepare_store() {
	mkdir -p "$STORE"; git -C "$STORE" init -q --bare
	git -C "$STORE" remote add origin "$ORIGIN"
	git -C "$STORE" -c gc.auto=0 fetch -q --tags origin '+refs/heads/*:refs/remotes/origin/*'
}
prepare_target() {
	mkdir -p "$TARGET"; git -C "$TARGET" init -q
	git -C "$TARGET" remote add origin "$ORIGIN"
	mkdir -p "$TARGET/.git/objects/info"
	printf '%s/objects\n' "$(physical_path "$STORE")" > "$TARGET/.git/objects/info/alternates"
	git -C "$TARGET" fetch -q --tags origin '+refs/heads/*:refs/remotes/origin/*'
	git -C "$TARGET" checkout -q -B main origin/main
	printf 'CACHE\n' > "$TARGET/KEEP"
	mkdir -p "$TARGET/out"; printf 'IGNORED\n' > "$TARGET/out/cache"
}
prepare_pair() { prepare_store; prepare_target; }
advance() { git -C "$ORIGIN" update-ref refs/heads/main "$B"; }
invoke() {
	RUNS=$((RUNS + 1)) RC=0
	env ${RUN_ENV[@]+"${RUN_ENV[@]}"} "$SH" "$SCRIPT" "$@" > "$CASE/run-$RUNS.log" 2>&1 || RC=$?
	return 0
}
checkout_run() { invoke --repo "$ORIGIN" --ref-dir "$STORE" --target-dir "$TARGET" --target-ref "$REQUEST" "$@"; }
assert_checkout() {
	local version=$1 expected file
	case "$version" in A) expected=$A ;; B) expected=$B ;; *) die 'invalid fixture version' ;; esac
	equal "$expected" "$(git -C "$TARGET" rev-parse HEAD)" 'HEAD'
	for file in a sub/b binary .gitignore .gitattributes; do
		cmp -s "$T/expected/$version/$file" "$TARGET/$file" || die "tracked path differs: $file"
	done
	# Without clean, paths outside the requested tree are allowed to remain.
	# Rebuilding lost metadata cannot identify which ones used to be tracked.
	case "$version" in A) content "$TARGET/old" old ;; B) content "$TARGET/added" added ;; esac
}
assert_clean() {
	# Include ignored files and empty directories; status is not the oracle.
	( cd "$TARGET" && find . -path './.git' -prune -o -print | LC_ALL=C sort ) > "$CASE/actual-paths"
	( cd "$T/expected/$1" && find . -print | LC_ALL=C sort ) > "$CASE/expected-paths"
	cmp -s "$CASE/expected-paths" "$CASE/actual-paths" || die 'extra or missing worktree paths after clean'
}
assert_store() {
	equal "$1" "$(git -C "$STORE" rev-parse refs/remotes/origin/main)" 'store remote commit'
	git -C "$STORE" fsck --full > "$CASE/store-fsck.log" 2>&1 || die 'store objects are still damaged'
}
case_run() {
	local name=$1 result; shift
	case "$name" in *"$TEST_FILTER"*) ;; *) return 0 ;; esac
	CASE=$T/$name; mkdir "$CASE"
	(
		# An unconditional subshell keeps errexit active for fixture preparation.
		set -e -o pipefail
		cp "$T/config" "$CASE/config"; export GIT_CONFIG_GLOBAL=$CASE/config
		fixture
		"$@"
	) > "$CASE/case.log" 2>&1
	result=$?
	if [ "$result" -eq 0 ]; then PASS=$((PASS + 1)); echo "PASS $name"
	else FAIL=$((FAIL + 1)); echo "FAIL $name ($CASE/case.log)"; fi
	printf '%s\t%s\n' "$name" "$([ "$result" -eq 0 ] && echo PASS || echo FAIL)" >> "$T/results.tsv"
}
skip_case() {
	case "$1" in *"$TEST_FILTER"*) ;; *) return 0 ;; esac
	SKIP=$((SKIP + 1)); echo "SKIP $1 ($2)"
	printf '%s\tSKIP\n' "$1" >> "$T/results.tsv"
}

fresh() {
	case "$1" in
		missing) ;;
		empty) mkdir "$TARGET" ;;
		uninitialized) mkdir -p "$TARGET/out"; printf 'stale\n' > "$TARGET/a"; printf 'CACHE\n' > "$TARGET/KEEP"; printf 'IGNORED\n' > "$TARGET/out/cache" ;;
		initialized) git init -q "$TARGET" ;;
	esac
	checkout_run; success; assert_checkout A; assert_store "$A"
	[ "$1" != uninitialized ] || cache_kept
}
ordinary_update() {
	prepare_pair; printf 'dirty\n' > "$TARGET/a"; printf 'dirty\n' > "$TARGET/sub/b"
	advance; checkout_run "$@"; success; assert_checkout B
	if [ "$#" -gt 0 ]; then assert_clean B; else cache_kept; fi
}
obstruction() {
	prepare_pair; rm "$TARGET/a"; mkdir -p "$TARGET/a/d"; printf 'obstruction\n' > "$TARGET/a/d/file"
	checkout_run; success; assert_checkout A; cache_kept
}
store_only() { prepare_store; advance; invoke --repo "$ORIGIN" --ref-dir "$STORE"; success; assert_store "$B"; }
paths_with_spaces() {
	STORE=$CASE/'store with spaces.git'; TARGET=$CASE/'target with spaces'
	checkout_run; success; assert_checkout A; advance; checkout_run; success; assert_checkout B
}
target_damage() {
	prepare_pair
	case "$1" in
		git) rm -rf "$TARGET/.git" ;;
		config) rm "$TARGET/.git/config" ;;
		bad-config) printf '[\n' > "$TARGET/.git/config" ;;
		index) printf 'not an index\n' > "$TARGET/.git/index" ;;
		origin) git -C "$TARGET" config --unset remote.origin.url ;;
		alternates) rm "$TARGET/.git/objects/info/alternates" ;;
		wrong-alternates) printf '%s/missing-objects\n' "$CASE" > "$TARGET/.git/objects/info/alternates" ;;
		locks) : > "$TARGET/.git/index.lock"; : > "$TARGET/.git/config.lock"; : > "$TARGET/.git/refs/heads/main.lock" ;;
	esac
	advance; checkout_run; success; assert_checkout B; cache_kept
}
store_damage() {
	prepare_pair
	case "$1" in
		head) rm "$STORE/HEAD" ;;
		config) rm "$STORE/config" ;;
		bad-config) printf '[\n' > "$STORE/config" ;;
		origin) git -C "$STORE" config --unset remote.origin.url; git -C "$STORE" config --unset-all remote.origin.fetch ;;
		objects) rm -rf "$STORE/objects"; printf 'interrupted\n' > "$STORE/objects" ;;
		locks) : > "$STORE/config.lock"; : > "$STORE/refs/remotes/origin/main.lock" ;;
	esac
	advance; checkout_run; success; assert_checkout B; assert_store "$B"; cache_kept
}
half_store() { mkdir -p "$STORE/refs"; checkout_run; success; assert_checkout A; assert_store "$A"; }
object_damage() {
	local blob path
	prepare_pair; blob=$(git -C "$STORE" rev-parse 'refs/remotes/origin/main:a')
	path=$STORE/objects/${blob:0:2}/${blob:2}
	[ -f "$path" ] || die 'fixture did not produce a loose blob'
	case "$1" in
		missing) rm "$path" ;;
		truncated) chmod u+w "$path"; dd if="$path" of="$CASE/fragment" bs=1 count=8 2>/dev/null; cat "$CASE/fragment" > "$path" ;;
	esac
	rm "$TARGET/a"
	checkout_run; success; assert_checkout A; assert_store "$A"; cache_kept
	checkout_run; success; assert_checkout A; cache_kept
}
offline() {
	prepare_pair; [ "$1" != damaged ] || printf '[\n' > "$STORE/config"
	mv "$ORIGIN" "$CASE/offline.git"
	checkout_run --clean; refused; assert_checkout A; cache_kept; present "$STORE/objects"
	mv "$CASE/offline.git" "$ORIGIN"
	checkout_run; success; assert_checkout A; cache_kept
}
ref_selection() {
	prepare_pair
	case "$1" in
		branch) REQUEST=future ;;
		tag) REQUEST=release ;;
		sha) REQUEST=$B ;;
		short-sha) REQUEST=${B:0:12} ;;
		pull) git -C "$ORIGIN" update-ref refs/pull/7/merge "$B"; REQUEST=pull/7/merge ;;
	esac
	checkout_run; success; assert_checkout B; cache_kept
}
github_pull() {
	local round value commit repo file
	prepare_pair; REQUEST=pull/7/$1
	git clone -q --no-hardlinks "$ORIGIN" "$CASE/pull-seed"
	for round in 1 2 3; do
		# Each commit is reachable upstream only through refs/pull, and each
		# replacement is a sibling rather than a fast-forward of the last one.
		git -C "$CASE/pull-seed" checkout -q --detach "$A"
		value="$1-$round"; printf '%s\n' "$value" > "$CASE/pull-seed/a"
		git -C "$CASE/pull-seed" commit -qam "$value"
		commit=$(git -C "$CASE/pull-seed" rev-parse HEAD)
		git -C "$CASE/pull-seed" push -q --force origin "HEAD:refs/$REQUEST"
		if [ "$round" -eq 2 ]; then
			# Also exercise the persisted config with an ordinary later fetch,
			# supplying no refspecs on its command line.
			for repo in "$STORE" "$TARGET"; do
				git -C "$repo" fetch -q origin
				equal "$commit" "$(git -C "$repo" rev-parse "refs/remotes/origin/$REQUEST")" 'plain fetch updated the pull ref'
			done
		fi
		checkout_run; success
		equal "$commit" "$(git -C "$TARGET" rev-parse HEAD)" 'pull checkout commit'
		content "$TARGET/a" "$value"
		for file in sub/b binary .gitignore .gitattributes old; do
			cmp -s "$T/expected/A/$file" "$TARGET/$file" || die "pull checkout differs: $file"
		done
		cache_kept
		for repo in "$STORE" "$TARGET"; do
			equal "$commit" "$(git -C "$repo" rev-parse "refs/remotes/origin/$REQUEST")" 'pull ref fetched'
			equal "$value" "$(git -C "$repo" show "refs/remotes/origin/$REQUEST:a")" 'pull object readable'
		done
	done
	git -C "$ORIGIN" update-ref -d "refs/$REQUEST"
	checkout_run --clean; refused; cache_kept
	equal "$commit" "$(git -C "$TARGET" rev-parse HEAD)" 'deleted pull ref leaves checkout alone'
}
invalid_ref() {
	prepare_pair; REQUEST=missing-ref
	case "$1" in
		index) printf 'not an index\n' > "$TARGET/.git/index" ;;
		git) rm -rf "$TARGET/.git" ;;
		blob-tag) git -C "$ORIGIN" update-ref refs/tags/blob "$(git -C "$ORIGIN" rev-parse main:a)"; REQUEST=blob ;;
	esac
	checkout_run --clean; refused; content "$TARGET/a" AAA; cache_kept
}
deleted_ref() {
	local ref=$1
	prepare_pair
	if [ "$ref" = tag ]; then
		git -C "$ORIGIN" update-ref -d refs/tags/v1; REQUEST=v1
	else
		git -C "$TARGET" branch "$ref" "$A"
		git -C "$TARGET" update-ref "refs/remotes/origin/$ref" "$A"; REQUEST=$ref
	fi
	checkout_run --clean; refused; assert_checkout A; cache_kept
}
fetch_config() {
	local where=$1 kind=$2 repo
	prepare_pair; if [ "$where" = store ]; then repo=$STORE; else repo=$TARGET; fi
	case "$kind" in
		remote) git clone -q --bare --no-hardlinks "$ORIGIN" "$CASE/backup.git"; git -C "$repo" remote add backup "$CASE/backup.git"; git -C "$repo" config branch.main.remote backup ;;
		negative) git -C "$repo" config --add remote.origin.fetch '^refs/heads/main' ;;
		included) printf '[remote "origin"]\n fetch = ^refs/heads/main\n' > "$CASE/include"; git -C "$repo" config include.path "$CASE/include" ;;
		malformed) git -C "$repo" config --add remote.origin.fetch 'not a refspec' ;;
	esac
	advance; checkout_run --clean; success; assert_checkout B; assert_store "$B"; assert_clean B
}
held_path() {
	prepare_pair
	case "$1" in
		sparse) git -C "$TARGET" sparse-checkout set --no-cone /a ;;
		skip) git -C "$TARGET" update-index --skip-worktree sub/b; rm "$TARGET/sub/b" ;;
		assume) git -C "$TARGET" update-index --assume-unchanged sub/b; printf 'wrong\n' > "$TARGET/sub/b" ;;
	esac
	advance; checkout_run --clean; success; assert_checkout B; assert_clean B
}
stat_cache() {
	prepare_pair
	if [ "$1" = global ]; then
		git config --global core.trustctime false; git config --global core.checkStat minimal
	else
		git -C "$TARGET" config core.trustctime false; git -C "$TARGET" config core.checkStat minimal
	fi
	touch -t 200101010101 "$TARGET/a"; git -C "$TARGET" update-index --refresh
	touch -r "$TARGET/a" "$CASE/mtime"; sleep 1
	printf 'BAD\n' > "$TARGET/a"; touch -r "$CASE/mtime" "$TARGET/a"
	checkout_run --clean; success; assert_checkout A; assert_clean A
}
hook() {
	local directory hook_name
	prepare_pair; directory=$TARGET/.git/hooks; hook_name=$1
	if [ "$1" = custom ]; then directory=$CASE/hooks; mkdir "$directory"; hook_name=post-checkout; git -C "$TARGET" config core.hooksPath "$directory"; fi
	# Hooks can run with cwd at .git; address the intended worktree explicitly.
	RUN_ENV=(HOOK_TARGET="$TARGET")
	printf '#!/bin/sh\nprintf "WRONG\\n" > "$HOOK_TARGET/a"\nprintf "SIDE\\n" > "$HOOK_TARGET/hook-output"\n' > "$directory/$hook_name"
	chmod +x "$directory/$hook_name"
	advance; checkout_run --clean; success; assert_checkout B; assert_clean B
}
replacement() {
	prepare_pair; git -C "$TARGET" replace "$B" "$A"; advance
	checkout_run --clean; success; assert_checkout B; assert_clean B
}
redirected_worktree() {
	prepare_pair; mkdir "$CASE/other"; printf 'KEEP\n' > "$CASE/other/marker"
	git -C "$TARGET" config core.worktree "$CASE/other"
	advance; checkout_run --clean
	content "$CASE/other/marker" KEEP; absent "$CASE/other/a"
	success; assert_checkout B; assert_clean B
}
metadata_link() {
	local kind=$1 donor=$CASE/donor
	prepare_pair; git clone -q --no-hardlinks "$ORIGIN" "$donor"; printf 'DONOR\n' > "$donor/a"
	git -C "$donor" show-ref | LC_ALL=C sort > "$CASE/donor-refs-before"
	case "$kind" in
		gitfile) rm -rf "$TARGET/.git"; printf 'gitdir: %s/.git\n' "$donor" > "$TARGET/.git" ;;
		gitlink) rm -rf "$TARGET/.git"; ln -s "$donor/.git" "$TARGET/.git" ;;
		dangling) rm -rf "$TARGET/.git"; ln -s "$CASE/missing" "$TARGET/.git" ;;
		target-refs) rm -rf "$TARGET/.git/refs"; ln -s "$donor/.git/refs" "$TARGET/.git/refs" ;;
		store-refs) rm -rf "$STORE/refs"; ln -s "$donor/.git/refs" "$STORE/refs" ;;
	esac
	advance; checkout_run
	content "$donor/a" DONOR; equal "$A" "$(git -C "$donor" rev-parse HEAD)" 'donor HEAD'
	git -C "$donor" show-ref | LC_ALL=C sort > "$CASE/donor-refs-after"
	cmp -s "$CASE/donor-refs-before" "$CASE/donor-refs-after" || die 'donor refs changed'
	success; assert_checkout B; cache_kept
}
linked_worktree() {
	prepare_pair; git -C "$TARGET" worktree add -q -b linked "$CASE/linked" "$A"
	printf 'LINKED\n' > "$CASE/linked/a"; printf 'broken\n' > "$TARGET/.git/index"
	checkout_run
	content "$CASE/linked/a" LINKED; equal "$A" "$(git -C "$CASE/linked" rev-parse HEAD)" 'linked checkout still resolves'
	if [ "$RC" -eq 0 ]; then assert_checkout A; fi
}
overlap() {
	prepare_pair
	case "$1" in
		equal) TARGET=$STORE ;;
		nested-target) TARGET=$STORE/nested ;;
		nested-store) STORE=$TARGET/nested.git ;;
		alias) ln -s "$STORE" "$CASE/alias"; TARGET=$CASE/alias/nested ;;
	esac
	checkout_run --clean; refused; content "$CASE/target/a" AAA; content "$CASE/target/KEEP" CACHE
}
parent_traversal() {
	prepare_pair; mkdir "$CASE/other"; printf 'KEEP\n' > "$CASE/other/marker"
	case "$1" in target) TARGET=$CASE/other/new/.. ;; store) STORE=$CASE/other/new/.. ;; esac
	checkout_run --clean; refused; content "$CASE/other/marker" KEEP
}
foreign_repo() {
	prepare_pair; git clone -q --bare --no-hardlinks "$T/template.git" "$CASE/foreign.git"
	case "$1" in
		store) ORIGIN=$CASE/foreign.git ;;
		target) STORE=$CASE/another-store.git; ORIGIN=$CASE/foreign.git ;;
		broken-config) printf '[remote "origin"]\n url = %s\n[\n' "$CASE/foreign.git" > "$STORE/config" ;;
	esac
	printf 'STORE\n' > "$CASE/store.git/marker"
	checkout_run --clean; refused; content "$CASE/store.git/marker" STORE; content "$TARGET/a" AAA; cache_kept
}
non_repository_store() {
	mkdir -p "$STORE"; printf 'DATA\n' > "$STORE/valuable"
	checkout_run; refused; content "$STORE/valuable" DATA
}
worktree_as_store() {
	git clone -q --no-hardlinks "$ORIGIN" "$STORE"; printf 'DATA\n' > "$STORE/valuable"
	checkout_run; refused; content "$STORE/valuable" DATA; equal "$A" "$(git -C "$STORE" rev-parse HEAD)" 'foreign worktree HEAD'
}
neighbors() {
	local entry
	prepare_pair
	for entry in target.gone target.gone-journal store.git.gone store.git.gone-journal unrelated; do mkdir "$CASE/$entry"; printf 'NEIGHBOR\n' > "$CASE/$entry/marker"; done
	rm -rf "$STORE/objects"; printf 'broken\n' > "$STORE/objects"
	checkout_run
	for entry in target.gone target.gone-journal store.git.gone store.git.gone-journal unrelated; do content "$CASE/$entry/marker" NEIGHBOR; done
	if [ "$RC" -eq 0 ]; then assert_checkout A; assert_store "$A"; fi
}
readonly_debris() {
	prepare_pair; mkdir -p "$TARGET/junk/sub"; printf 'junk\n' > "$TARGET/junk/sub/file"; chmod a-w "$TARGET/junk/sub"
	checkout_run --clean; success; assert_checkout A; assert_clean A
}
required_filter() {
	prepare_pair; git config --global filter.review.clean cat
	git config --global filter.review.smudge 'exit 1'; git config --global filter.review.required true
	rm "$TARGET/a"; checkout_run; refused
	# Cache may be discarded by the permitted final fallback.
	git config --global filter.review.smudge cat; checkout_run; success; assert_checkout A
}
filter_environment() {
	prepare_pair
	cat > "$CASE/filter.sh" <<'EOF'
#!/bin/sh
if [ "${GITHUB_TOKEN-}" ] || [ "${CHECKOUT_TOKEN-}" ]; then
	printf 'EXPOSED\n' > "$FILTER_MARKER"
else
	printf 'ABSENT\n' > "$FILTER_MARKER"
fi
cat
EOF
	chmod +x "$CASE/filter.sh"
	git config --global filter.review.clean cat
	git config --global filter.review.smudge "\"$CASE/filter.sh\""
	git config --global filter.review.required true
	RUN_ENV=(GITHUB_TOKEN=synthetic-test-token CHECKOUT_TOKEN=synthetic-old-token FILTER_MARKER="$CASE/filter-marker")
	rm "$TARGET/a"; checkout_run; success; assert_checkout A; content "$CASE/filter-marker" ABSENT
}
ordinary_push() {
	checkout_run; success; assert_checkout A
	printf 'PUSHED\n' > "$TARGET/pushed"; git -C "$TARGET" add pushed; git -C "$TARGET" commit -qm pushed
	git -C "$TARGET" push -q > "$CASE/push.log" 2>&1 || die 'plain git push failed'
	equal "$(git -C "$TARGET" rev-parse HEAD)" "$(git -C "$ORIGIN" rev-parse refs/heads/main)" 'remote received the commit'
	equal PUSHED "$(git -C "$ORIGIN" show main:pushed)" 'remote received the file'
}
borrower_survives() {
	prepare_pair
	git clone -q --shared --no-checkout "$STORE" "$CASE/borrower"
	git -C "$CASE/borrower" checkout -q "$B"
	git -C "$ORIGIN" update-ref -d refs/heads/future; git -C "$ORIGIN" update-ref -d refs/tags/release
	checkout_run; success; assert_checkout A
	equal NEW "$(git -C "$CASE/borrower" show HEAD:a)" 'borrowed object survived pruning'
}
inherited_git_environment() {
	prepare_pair; git clone -q --no-hardlinks "$ORIGIN" "$CASE/decoy"; printf 'DECOY\n' > "$CASE/decoy/a"
	RUN_ENV=(GIT_DIR="$CASE/decoy/.git" GIT_WORK_TREE="$CASE/decoy" GIT_INDEX_FILE="$CASE/decoy/.git/index")
	advance; checkout_run --clean
	content "$CASE/decoy/a" DECOY; equal "$A" "$(git -C "$CASE/decoy" rev-parse HEAD)" 'decoy HEAD'
	success; assert_checkout B; assert_clean B
}

for state in missing empty uninitialized initialized; do case_run "fresh-$state" fresh "$state"; done
case_run update-preserves-cache ordinary_update
case_run update-cleans-cache ordinary_update --clean
case_run obstructing-directory obstruction
case_run store-only store_only
case_run paths-with-spaces paths_with_spaces
for kind in git config bad-config index origin alternates wrong-alternates locks; do case_run "target-$kind" target_damage "$kind"; done
for kind in head config bad-config origin objects locks; do case_run "store-$kind" store_damage "$kind"; done
case_run half-created-store half_store
for kind in missing truncated; do case_run "blob-$kind" object_damage "$kind"; done
for kind in healthy damaged; do case_run "offline-$kind" offline "$kind"; done
for ref in branch tag sha short-sha pull; do case_run "ref-$ref" ref_selection "$ref"; done
for kind in head merge; do case_run "github-pull-$kind" github_pull "$kind"; done
for kind in healthy index git blob-tag; do case_run "invalid-ref-$kind" invalid_ref "$kind"; done
for ref in gone cafe tag; do case_run "deleted-$ref" deleted_ref "$ref"; done
for where in store target; do
	for kind in remote negative included malformed; do case_run "fetch-$where-$kind" fetch_config "$where" "$kind"; done
done
for kind in sparse skip assume; do case_run "held-$kind" held_path "$kind"; done
for kind in local global; do case_run "stat-$kind" stat_cache "$kind"; done
for kind in post-checkout reference-transaction custom; do case_run "hook-$kind" hook "$kind"; done
case_run replacement-objects replacement
case_run redirected-worktree redirected_worktree
case_run metadata-gitfile metadata_link gitfile
case_run linked-worktree linked_worktree
for kind in equal nested-target nested-store; do case_run "overlap-$kind" overlap "$kind"; done
for kind in target store; do case_run "parent-traversal-$kind" parent_traversal "$kind"; done
for kind in store target broken-config; do case_run "foreign-$kind" foreign_repo "$kind"; done
case_run non-repository-store non_repository_store
case_run worktree-as-store worktree_as_store
case_run unrelated-neighbors neighbors
case_run required-filter required_filter
case_run filter-environment filter_environment
case_run plain-push ordinary_push
case_run existing-borrower borrower_survives
case_run inherited-git-environment inherited_git_environment
if [ "$HAVE_SYMLINK" ]; then
	for kind in gitlink dangling target-refs store-refs; do case_run "metadata-$kind" metadata_link "$kind"; done
	case_run overlap-alias overlap alias
else
	for kind in gitlink dangling target-refs store-refs; do skip_case "metadata-$kind" 'native symlinks unavailable'; done
	skip_case overlap-alias 'native symlinks unavailable'
fi
if [ "$HAVE_PERM" ]; then case_run readonly-debris readonly_debris
else skip_case readonly-debris 'directory permissions do not block deletion'; fi

echo "$PASS passed, $FAIL failed, $SKIP skipped (cases, not assertions)"
# Keep fixtures/logs, including failed cases, for inspection.
[ "$((PASS + FAIL))" -gt 0 ] || exit 1
[ "$FAIL" -eq 0 ]
