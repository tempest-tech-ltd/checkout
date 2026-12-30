#!/bin/sh

set -e

# These variables send git to another repository than the one it stands in.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
	GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_CONFIG GIT_SHALLOW_FILE GIT_GRAFT_FILE

# Out of the environment, where a filter that git starts would find the token,
# and before --debug turns the trace on.
unset CREDS
[ "$GITHUB_TOKEN" ] && CREDS=$(echo -n "x-access-token:$GITHUB_TOKEN" | base64 | tr -d '\n')
unset GITHUB_TOKEN CHECKOUT_TOKEN

usage() {
	echo Usage: `basename $0` "[--repo REPO_URL] --ref-dir DIR [--target-dir DIR] [--target-ref GIT_REF] [--clean] [--debug]"
	exit 1
}

fail() {
	echo "Error: $*"
	exit 1
}

abs_path() {
	if [ "$MSYSTEM" ]; then
		cd -P "$1" && pwd -W
	else
		cd -P "$1" && pwd
	fi
}

# The run deletes in both directories, so neither may be a whole disk, or a
# place that nobody named.
own_dir() {
	case "/$1/" in *[/\\]..[/\\]*) fail "'..' in the path $1" ;; esac
	mkdir -p "$1"
	DIR=$(abs_path "$1")
	case "$DIR" in / | //* | ?:/) fail "$1 is the root of a file system" ;; esac
}

# Every call of git. A hook or a replacement object puts other files under the
# right commit id, and relaxed stat settings hide an edited file.
GIT=$(command -v git)
git() {
	"$GIT" --no-replace-objects -c core.hooksPath=/dev/null \
		-c core.trustctime=true -c core.checkStat=default "$@"
}

# Only this process gets the token, and no trace of it is printed.
gitm() (
	set +x
	if [ "$CREDS" ]; then
		export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraHeader
		export GIT_CONFIG_VALUE_0="Authorization: basic $CREDS"
	fi
	local retries=${GIT_FETCH_RETRIES:-5}
	local delay=${GIT_FETCH_DELAY:-2}
	local count=0
	while [ $count -lt $retries ]; do
		if git "$@"; then
			return 0
		fi
		echo "Git command failed. Retrying in ${delay}s..."
		sleep $delay
		count=$((count + 1))
		delay=$((delay * 2))
	done
	return 1
)

# For a later push. The common repository serves other jobs and never has it.
keep_token() (
	set +x
	[ -z "$CREDS" ] || git -C "$TARGET_DIR" config http.extraHeader "Authorization: basic $CREDS"
)

# set_git_cfg <the git dir>: writes the settings of the origin anew. A step can
# leave a refspec behind that excludes a branch, and an older run its token.
set_git_cfg() {
	# From a repository it cannot read git goes up to the next one, and
	# core.worktree sends it to another directory. Then this prints more.
	[ "$(git rev-parse --git-dir --show-cdup)" = "$1" ] || fail "git does not work in $PWD"
	git config --replace-all remote.origin.url "$URL"
	git config --replace-all remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
	git config --add remote.origin.fetch '+refs/pull/*/head:refs/remotes/origin/pull/*/head'
	git config --add remote.origin.fetch '+refs/pull/*/merge:refs/remotes/origin/pull/*/merge'
	git config --unset-all http.extraHeader || [ $? = 5 ]
}

# Names the origin and its refs. A plain 'git fetch' takes them from the config:
# the remote of the current branch, and refspecs from an included file. The last
# one marks a branch that has the name of a pull request: git puts both under the
# same origin/pull/N/merge.
fetch() {
	gitm "$@" fetch --prune --force --recurse-submodules=no origin \
		'+refs/heads/*:refs/remotes/origin/*' '+refs/tags/*:refs/tags/*' \
		'+refs/pull/*/head:refs/remotes/origin/pull/*/head' \
		'+refs/pull/*/merge:refs/remotes/origin/pull/*/merge' \
		'+refs/heads/pull/*:refs/checkout/heads/pull/*'
}

# find_ref <full name on the origin>: prints the id that the common repository
# has for it since its fetch. Not with 'git rev-parse': that also takes an
# expression such as main~1, and looks for the name in other places.
find_ref() {
	case "$1" in
		refs/tags/*) ;;
		refs/heads/pull/*) set -- "refs/checkout/${1#refs/}" ;;
		refs/heads/*) set -- "refs/remotes/origin/${1#refs/heads/}" ;;
		refs/pull/*)
			find_ref "refs/heads/${1#refs/}" > /dev/null && return 1
			set -- "refs/remotes/origin/${1#refs/}" ;;
		*) return 1 ;;
	esac
	git -C "$REF_DIR" show-ref --verify --hash "$1" 2> /dev/null
}

# REF is the full name of TARGET_REF on the origin, empty for a commit id. WANT
# is its commit, and stays the wanted one until the end of the run. A plain name
# is a branch, then a tag. A full one, or that of a pull request, is that ref or
# nothing.
resolve_ref() {
	case "$TARGET_REF" in
		refs/*) REF=$TARGET_REF ;;
		pull/[0-9]*/head | pull/[0-9]*/merge) REF=refs/$TARGET_REF ;;
		*)
			REF=refs/heads/$TARGET_REF
			find_ref "$REF" || REF=refs/tags/$TARGET_REF
			find_ref "$REF" || REF= ;;
	esac
	if [ "$REF" ]; then
		WANT=$(find_ref "$REF") || fail "the origin has no $TARGET_REF"
	else
		# The objects with an id that begins like this, and never a name.
		WANT=$(git -C "$REF_DIR" rev-parse --disambiguate="$TARGET_REF")
	fi
	WANT=$(git -C "$REF_DIR" rev-parse --verify "$WANT^{commit}") || fail "the origin has no commit $TARGET_REF"
}

# guess_repo <the directory with the config>: stops at a repository that is not
# ours, or that has a link in it: git would write through it into another one.
guess_repo() {
	[ ! -f "$1" ] && [ -z "$(find "$1" -name hooks -prune -o -type l -print 2>/dev/null)" ] ||
		fail "$1 is a file, or has a symlink in it"
	GURL=$(git config --file "$1/config" remote.origin.url) || true
	URL=${URL:-$GURL}
	[ "${GURL:-$URL}" = "$URL" ] || fail "repo mismatch $URL vs $GURL"
}

# 'git init' makes a new repository, and in one that is there it brings back a
# HEAD or a directory that was lost. The objects stay.
update_ref_repo() {
	cd "$1"
	git init --bare
	set_git_cfg .
	fetch -c gc.auto=0
	cd - > /dev/null
}

update_target_repo() {
	cd "$TARGET_DIR"
	git init
	set_git_cfg .git
	echo "$REF_DIR"/objects > .git/objects/info/alternates
	# The code says that not this machine, but the origin has failed.
	fetch || exit 2
	cd - > /dev/null
}

clean() {
	cd "$TARGET_DIR"

	git merge --abort  >/dev/null 2>&1 || true
	git rebase --abort >/dev/null 2>&1 || true
	git cherry-pick --abort >/dev/null 2>&1 || true
	git revert --abort >/dev/null 2>&1 || true
	git am --abort >/dev/null 2>&1 || true
	git bisect reset >/dev/null 2>&1 || true

	if ! git rev-parse --verify HEAD >/dev/null 2>&1; then
		git read-tree --empty
	fi
	git clean -dffx
	if git rev-parse --verify HEAD >/dev/null 2>&1; then
		git reset --hard HEAD
	fi

	git submodule foreach 'cd "$toplevel" && rm -fr -- "$sm_path"'
	cat <<EOF
	Note: The next command may produce error and warning messages due to
	the nature of submodule deinitialization.
	This is expected behavior and _usually_ does not indicate a problem.
EOF
	git submodule deinit --force --all
	rm -fr .git/modules

	[ "$(git status --porcelain --ignored)" ] && echo Clean failed && exit 1
	cd - > /dev/null
}

checkout() {
	cd "$TARGET_DIR"
	# With a sparse checkout, or a root tree that does not read, git leaves out
	# files and says exit 0. The setting alone, without patterns, does nothing.
	[ "$(git config --bool core.sparseCheckout)" = true ] && [ -e .git/info/sparse-checkout ] &&
		fail "a sparse checkout in $TARGET_DIR"
	git cat-file -p "$WANT^{tree}" > /dev/null
	case "$REF" in
		refs/heads/* | refs/pull/*)
			BRANCH=${REF#refs/}
			BRANCH=${BRANCH#heads/}
			git checkout --force -B "$BRANCH" "$WANT"
			# For a later push. Not from origin/$BRANCH: the second fetch can
			# have moved or deleted it.
			git config "branch.$BRANCH.remote" origin
			git config "branch.$BRANCH.merge" "$REF" ;;
		*) git checkout --force --detach "$WANT" ;;
	esac
	[ "$(git rev-parse HEAD)" = "$WANT" ] || fail "HEAD is not $WANT"
	cd - > /dev/null
}

target_steps() {
	update_target_repo
	[ "$CLEAN" ] && clean
	[ "$TARGET_REF" ] && checkout
	keep_token
}

# Runs a function under 'set -e' in a shell of its own. Its exit code goes to
# RESULT: behind 'if' or '||' the shell would switch 'set -e' off in it.
attempt() {
	set +e
	( set -e; "$@" )
	RESULT=$?
	set -e
}

# Puts a new clone in the place of the common repository, once in a run. It is
# made beside the old one, which stays when the clone fails.
replace_ref_repo() {
	[ -z "$REPLACED" ] || fail "the new clone in $REF_DIR is damaged too"
	REPLACED=yes
	echo "Repair: a new clone for $REF_DIR"
	NEW=$(mktemp -d "$REF_DIR.XXXXXX")
	mkdir "$NEW/new"
	attempt update_ref_repo "$NEW/new"
	if [ "$RESULT" != 0 ] || ! mv "$REF_DIR" "$NEW/old"; then
		rm -rf "$NEW"
		fail "no new clone, $REF_DIR stays as it was"
	fi
	mv "$NEW/new" "$REF_DIR"
	rm -rf "$NEW"
}


[ $# -eq 0 ] && usage

URL=
REF_DIR=
TARGET_DIR=
TARGET_REF=
CLEAN=
while [ $# -gt 0 ]; do
	case "$1" in
		--repo)
			[ -z "$2" ] && echo Error: --repo requires an argument && usage
			URL=$2
			shift 2
			;;
		--ref-dir)
			[ -z "$2" ] && echo Error: --ref-dir requires an argument && usage
			REF_DIR=$2
			shift 2
			;;
		--target-dir)
			[ -z "$2" ] && echo Error: --target-dir requires an argument && usage
			TARGET_DIR=$2
			shift 2
			;;
		--target-ref)
			[ -z "$2" ] && echo Error: --target-ref requires an argument && usage
			TARGET_REF=$2
			shift 2
			;;
		--clean)
			CLEAN="clean"
			shift
			;;
		--debug)
			set -x
			shift
			;;
		-h|--help)
			usage
			;;
		*)
			echo Error: Unknown option: $1
			usage
			;;
	esac
done

[ "$URL" ] && [ "$URL" = "${URL%.git}" ] && URL=$URL.git

# Every check comes before the first change in either directory.
[ -z "$REF_DIR" ] && echo Error: reference dir required && usage
[ "$TARGET_REF" ] && [ -z "$TARGET_DIR" ] && echo Error: target dir required to checkout && usage
own_dir "$REF_DIR"
REF_DIR=$DIR
guess_repo "$REF_DIR"
[ -z "$URL" ] && echo Error: repo not defined && usage
[ "$URL" = "https://${URL#https://}" ] || CREDS=
[ -d "$REF_DIR/refs" ] || [ -d "$REF_DIR/objects" ] || [ -z "$(ls -A "$REF_DIR")" ] ||
	fail "$REF_DIR has files and is no common repository"
if [ "$TARGET_DIR" ]; then
	own_dir "$TARGET_DIR"
	TARGET_DIR=$DIR
	case "$REF_DIR/" in "$TARGET_DIR/"*) fail "$REF_DIR is in $TARGET_DIR" ;; esac
	case "$TARGET_DIR/" in "$REF_DIR/"*) fail "$TARGET_DIR is in $REF_DIR" ;; esac
	guess_repo "$TARGET_DIR/.git"
	[ -e "$TARGET_DIR/.git" ] || [ ! -e "$TARGET_DIR/HEAD" ] || fail "$TARGET_DIR is a bare repository"
fi
# One run at a time uses the two, so a lock is one that a dead run left.
find "$REF_DIR" ${TARGET_DIR:+"$TARGET_DIR/.git"} -name '*.lock' -type f -delete 2>/dev/null || true

REPLACED=
attempt update_ref_repo "$REF_DIR"
[ "$RESULT" = 0 ] || replace_ref_repo
[ "$TARGET_REF" ] && resolve_ref
[ "$TARGET_DIR" ] || exit 0
attempt target_steps
[ "$RESULT" = 0 ] && exit 0

# The repair. Every step is done once, and the first success ends the run.
# Without a ref nothing would be checked out again.
[ "$TARGET_REF" ] || exit $RESULT
echo "Repair: a new .git in $TARGET_DIR"
rm -rf "$TARGET_DIR/.git"
attempt target_steps
[ "$RESULT" = 0 ] && exit 0

# The objects of the commit, read from the common repository. 'git rev-list'
# says exit 0 for an empty object file, but it does print an error. The trace of
# --debug is no error.
if [ "$(set +x; git -C "$REF_DIR" rev-list --objects --verify-objects --no-walk "$WANT" 2>&1 > /dev/null)" ]; then
	replace_ref_repo
	attempt target_steps
	[ "$RESULT" = 0 ] && exit 0
fi

# The last step is for an error on this machine that is still there. It deletes
# the untracked files too, also without --clean.
[ "$RESULT" = 2 ] && fail "the origin does not answer, $TARGET_DIR keeps its files"
echo "Repair: everything in $TARGET_DIR is deleted and checked out again"
find "$TARGET_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
target_steps
