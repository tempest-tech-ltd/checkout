#!/bin/sh

set -e

# Each of these sends git to another repository than the one it stands in.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
	GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_CONFIG GIT_SHALLOW_FILE \
	GIT_GRAFT_FILE

usage() {
	echo Usage: `basename $0` "--repo REPO_URL --ref-dir DIR [--target-dir DIR] [--target-ref GIT_REF] [--clean] [--debug]"
	exit 1
}

abs_path() {
	if [ "$MSYSTEM" ]; then
		cd "$1" && pwd -W
	else
		# -P: check_disjoint compares strings, and a symlink gives one
		# directory two of them.
		cd "$1" && pwd -P
	fi
}

# A replacement object or a hook puts other files under the right commit id,
# and relaxed stat settings hide an edited file. The last two are git's own
# defaults, so a healthy index stays valid. By its path and not as 'command git':
# in bash 3.2 a command that fails behind 'command' ends the script under
# 'set -e', also in front of '|| true'.
GIT_PATH=`command -v git`
git() {
	"$GIT_PATH" --no-replace-objects -c core.hooksPath=/dev/null \
		-c core.trustctime=true -c core.checkStat=default "$@"
}

gitm() {
	local retries=$FETCH_RETRIES
	local delay=$FETCH_DELAY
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
}

add_refspec() {
	local spec="$1"
	if ! git config --get-all remote.origin.fetch | grep -Fqx "$spec"; then
		git config --add remote.origin.fetch "$spec"
	fi
}

# Runs a function in a shell of its own under 'set -e' and keeps its exit code.
# Call attempt and repair_target as plain commands: behind 'if', '!', '&&' or
# '||' the shell switches 'set -e' off in everything they run.
attempt() {
	set +e
	( set -e; "$@" )
	RESULT=$?
	set -e
}

# 'git config', not 'git remote add': add fails on a remote section that has
# no url. --replace-all on the fetch list: a negative refspec someone left
# behind ('^refs/heads/main') survives --add and holds the checkout at an
# older commit with exit 0.
set_git_cfg() {
	git config --replace-all remote.origin.url "$URL"
	git config --replace-all remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
	add_refspec '+refs/pull/*/head:refs/remotes/origin/pull/*/head'
	add_refspec '+refs/pull/*/merge:refs/remotes/origin/pull/*/merge'
}

# The remote and the refspecs are named here as well as in the config: a bare
# 'git fetch' follows branch.<current>.remote, and a refspec that an included
# config file adds survives set_git_cfg. Either one leaves origin/X behind and
# the checkout green on an older commit. Tags are a refspec too: git ignores
# --prune-tags once a refspec is on the command line. The last one marks a
# branch named like a pull ref: both land on origin/pull/N/merge, and only the
# mark tells them apart (see resolve_ref).
# In a shell of its own: the token leaves the environment with it.
fetch_origin() (
	untraced grant_token_env
	gitm "$@" fetch --prune --force --recurse-submodules=no origin \
		'+refs/heads/*:refs/remotes/origin/*' \
		'+refs/tags/*:refs/tags/*' \
		'+refs/pull/*/head:refs/remotes/origin/pull/*/head' \
		'+refs/pull/*/merge:refs/remotes/origin/pull/*/merge' \
		'+refs/heads/pull/*:refs/checkout/heads/pull/*'
)

# Runs a function that handles the token without its trace.
untraced() {
	case $- in *x* ) ;; * ) "$@"; return ;; esac
	set +x
	"$@"
	set -- $?
	set -x
	return $1
}

# Git starts filters and other programs of the machine, and they inherit what
# is exported. The unset comes first: a variable the caller exported stays
# exported when it gets a new value.
take_token() {
	unset CHECKOUT_TOKEN
	CHECKOUT_TOKEN=$GITHUB_TOKEN
	unset GITHUB_TOKEN
}

creds() {
	echo -n "x-access-token:$CHECKOUT_TOKEN" | base64 | tr -d '\n'
}

# The store is shared by every job on the runner, so its token lives in the
# environment for the fetch only; the target keeps one in its config.
grant_token_env() {
	if [ "$URL" = "https://${URL#https://}" ] && [ "$CHECKOUT_TOKEN" ]; then
		GIT_CONFIG_COUNT=1
		GIT_CONFIG_KEY_0=http.extraHeader
		GIT_CONFIG_VALUE_0="Authorization: basic `creds`"
		export GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
	fi
}

# So that later steps of the job can push, as actions/checkout does with
# persist-credentials.
grant_token_config() {
	if [ "$URL" = "https://${URL#https://}" ] && [ "$CHECKOUT_TOKEN" ]; then
		git config --replace-all http.extraHeader "Authorization: basic `creds`"
	fi
}

is_fs_root() {
	case "$1" in
		"" | / | // | ?:[/\\] | ?:[/\\][/\\] ) return 0 ;;
		//*/*/* ) return 1 ;;
		//* ) return 0 ;;
	esac
	return 1
}

# A '..' in a path that does not exist yet resolves elsewhere once the dirs
# above it appear: 'base/keep/new/..' is 'base/keep', somebody else's.
prepare_dir() {
	is_fs_root "$1" && echo "Error: unsafe repository directory: '$1'" && exit 1
	if [ ! -d "$1" ]; then
		# Both separators: Win32 collapses '\..' the same way.
		case "$1" in
			.. | ../* | */.. | */../* | \
			..\\* | *\\.. | *\\..\\* | */..\\* | *\\../* )
				echo "Error: '..' is not allowed in a path that does not exist yet: '$1'" && exit 1 ;;
		esac
	fi
	mkdir -p "$1"
	DIR_ABS=`abs_path "$1"`
	is_fs_root "$DIR_ABS" && echo "Error: unsafe repository directory: '$1' resolves to '$DIR_ABS'" && exit 1
	return 0
}

# Neither dir may contain the other: a store inside a work tree is removed by
# clean as untracked, and a target inside the store is walked by the lock sweep.
check_disjoint() {
	[ "$REF_DIR" = "$TARGET_DIR" ] && echo "Error: reference and target dirs are the same: $REF_DIR" && exit 1
	case "$TARGET_DIR" in "$REF_DIR"/* ) echo "Error: target dir $TARGET_DIR is inside reference dir $REF_DIR" && exit 1 ;; esac
	case "$REF_DIR" in "$TARGET_DIR"/* ) echo "Error: reference dir $REF_DIR is inside target dir $TARGET_DIR" && exit 1 ;; esac
	return 0
}

# The stored url may lack the '.git' this script appends, and on git-bash git
# stores the windows spelling of a posix path - one directory, two strings.
same_repo() {
	SRA=${1%.git}
	SRB=${2%.git}
	[ "$SRA" = "$SRB" ] && return 0
	case "$SRA$SRB" in *://* ) return 1 ;; esac
	[ "$MSYSTEM" ] || return 1
	command -v cygpath >/dev/null 2>&1 || return 1
	SRA=`cygpath -m -- "$SRA" 2>/dev/null`
	[ "$SRA" ] && [ "$SRA" = "`cygpath -m -- "$SRB" 2>/dev/null`" ]
}

# Nothing here runs two gits over one repo, so any lock found is a dead job's.
clear_locks() {
	find "$1" -name '*.lock' -type f -delete 2>/dev/null || true
}

refuse() {
	echo "Error: $1" && exit 1
}

# The directory of another repository is not ours to change. Read from the file:
# the repository may not open at all. No url counts as ours.
check_url() {
	GURL=`git config --file "$1/config" --get remote.origin.url 2>/dev/null` || return 0
	[ -z "$GURL" ] || same_repo "$GURL" "$URL" || refuse "$1 belongs to $GURL, not $URL"
}

# 'init --bare' over a live store rewrites the files a full disk leaves torn
# and touches no object, so it runs every time rather than after a diagnosis.
clone_ref_repo() {
	cd "$1"
	# git would write through a symlink. objects may be one, to another disk.
	LINKS=$(find . -path ./objects -prune -o -type l -print)
	[ -z "$LINKS" ] || refuse "a symlink in $1"
	clear_locks .
	git init --bare
	# With a HEAD git cannot read this is no repository to it, and the commands
	# below would work on the next one up the path.
	git rev-parse --resolve-git-dir . >/dev/null
	set_git_cfg
	# A token an older version of this script left in the store.
	git config --unset-all http.extraHeader 2>/dev/null || true
	fetch_origin -c gc.auto=0
	cd - > /dev/null
}

update_ref_repo() {
	SWAPPED=
	[ -d "$REF_DIR/objects" ] || [ -d "$REF_DIR/refs" ] || [ -z "$(ls -A "$REF_DIR")" ] ||
		refuse "not a repository store: $REF_DIR"
	attempt clone_ref_repo "$REF_DIR"
	if [ "$RESULT" != 0 ]; then
		reclone_ref_repo
	fi
}

# The new store is cloned beside the old one: an origin that is down, or that
# lists its refs and then sends no pack, costs no store. Once in a run.
reclone_ref_repo() {
	[ "$SWAPPED" ] && refuse "$REF_DIR is damaged again after a new clone"
	SWAP=$(mktemp -d "$REF_DIR.XXXXXX")
	# mktemp closes its directory to other users; the store must not be.
	mkdir "$SWAP/new"
	attempt clone_ref_repo "$SWAP/new"
	if [ "$RESULT" != 0 ]; then
		rm -rf "$SWAP"
		refuse "$URL not answering with a clone; keeping $REF_DIR"
	fi
	echo "SELF-HEAL: store reclone $REF_DIR"
	rm -rf "$REF_DIR"
	mv "$SWAP/new" "$REF_DIR"
	rmdir "$SWAP"
	SWAPPED=1
}

# The git dir is the .git of this directory and the work tree starts here: not
# a repository further up the path, nor a work tree the config names.
git_is_here() {
	[ "`git rev-parse --git-dir --show-cdup`" = .git ]
}

clone_target_repo() {
	# A dir with files but no .git is a repair, not a fresh clone.
	[ -z "$(ls -A "$TARGET_DIR")" ] || echo "SELF-HEAL: target git-dir $TARGET_DIR"
	# A file or a link: the repository behind it is not this directory's own.
	rm -f "$TARGET_DIR/.git"
	update_target_repo
}

update_target_repo() {
	cd "$TARGET_DIR"
	if [ -d .git ]; then
		# git would write through a symlink.
		[ -z "$(find .git -type l)" ] || refuse "a symlink in $TARGET_DIR/.git"
		clear_locks .git
	fi
	git init
	# After init: a config in the template directory of the machine can name
	# another work tree too.
	git_is_here || refuse "$TARGET_DIR/.git is not the repository of this directory"
	set_git_cfg
	# Rewritten every run: the file goes with the .git that held it, and a
	# store the caller moved is the caller's decision, not a mismatch.
	echo "$REF_DIR"/objects > .git/objects/info/alternates
	git config --unset-all http.extraHeader 2>/dev/null || true
	untraced grant_token_config
	# A sparse checkout leaves tracked files unwritten at exit 0; a new .git has
	# no patterns. The key alone, set for the whole machine, is harmless.
	[ "`git config --bool core.sparseCheckout`" = true ] && [ -e .git/info/sparse-checkout ] &&
		refuse "a sparse checkout in $TARGET_DIR"
	# From the store, which has just been fetched: no second connection, and
	# the same commits as there.
	git fetch --prune --force --recurse-submodules=no "$REF_DIR" \
		'+refs/remotes/origin/*:refs/remotes/origin/*' \
		'+refs/tags/*:refs/tags/*'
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

	LEFT=$(git status --porcelain --ignored)
	[ "$LEFT" ] && echo Clean failed && exit 1
	cd - > /dev/null
}

# pull/N/head or pull/N/merge, N all digits.
is_pull() {
	case "$1" in pull/*/head | pull/*/merge ) ;; * ) return 1 ;; esac
	PULL=${1#pull/}
	case "${PULL%/*}" in "" | *[!0-9]* ) return 1 ;; esac
	return 0
}

# Only origin says what a name means: 'git checkout X' would take a local
# branch left by an earlier run after X was deleted upstream. VALUE is the id
# the name stands for, known also where the object behind it does not read; then
# this returns 1. A wrong request ends the run.
resolve_ref() {
	VALUE=
	# A full ref is that ref or nothing: a branch deleted before a rerun must
	# not become the tag of its name. A plain pull/N/merge is a pull request
	# too. Any other plain name is a branch, then a tag, then an id.
	BRANCH=$TARGET_REF
	TAG=$TARGET_REF
	if is_pull "${TARGET_REF#refs/}"; then
		BRANCH=${TARGET_REF#refs/} TAG=
		git show-ref --verify --quiet "refs/checkout/heads/$BRANCH" &&
			echo "Error: $BRANCH is a branch on the remote, not a pull request" && exit 1
	else
		case "$TARGET_REF" in
			refs/heads/pull/* )
				BRANCH=${TARGET_REF#refs/heads/} TAG=
				git show-ref --verify --quiet "refs/checkout/heads/$BRANCH" || BRANCH= ;;
			refs/heads/* ) BRANCH=${TARGET_REF#refs/heads/} TAG= ;;
			refs/tags/* ) BRANCH= TAG=${TARGET_REF#refs/tags/} ;;
			refs/* ) BRANCH= TAG= ;;
		esac
	fi
	if [ "$BRANCH" ] && VALUE=`git show-ref --verify --hash "refs/remotes/origin/$BRANCH" 2>/dev/null`; then
		RESOLVED=refs/remotes/origin/$BRANCH
		return 0
	fi
	# git reads 'tags/v1' as v1 when no tag has that whole name.
	case "$TARGET_REF" in tags/* )
		git show-ref --verify --quiet "refs/tags/$TAG" || TAG=${TARGET_REF#tags/} ;;
	esac
	if [ "$TAG" ] && VALUE=`git show-ref --verify --hash "refs/tags/$TAG" 2>/dev/null`; then
		RESOLVED=refs/tags/$TAG
		# A tag can name a blob or a tree, and that is a wrong request. A tag
		# whose object cannot be read is damage, and goes to the repair.
		TYPE=`git cat-file -t "$RESOLVED^{}" 2>/dev/null` || return 1
		[ "$TYPE" = commit ] && return 0
		echo "Error: target ref is not a commit: $TARGET_REF" && exit 1
	fi
	# git reads 'origin/main' as the commit of that branch, with no branch here.
	case "$TARGET_REF" in origin/* )
		VALUE=`git show-ref --verify --hash "refs/remotes/$TARGET_REF" 2>/dev/null` &&
			RESOLVED=$VALUE && return 0 ;;
	esac
	# rev-parse resolves a ref before an object id, so an id is only looked up
	# for an all-hex name, and the name must begin the id it resolves to: a
	# local branch 'cafe' left by an earlier run resolves to an id that does not.
	case "$TARGET_REF" in
		"" | *[!0-9a-fA-F]* ) ;;
		* ) LOWER=`echo "$TARGET_REF" | tr A-F a-f`
			# As a commit first: that is how git tells a short commit id
			# from a blob's. As it stands next: the id of a tag object.
			for SPEC in "$TARGET_REF^{commit}" "$TARGET_REF"; do
				ID=`git rev-parse --verify --quiet "$SPEC"` || ID=
				case "$ID" in "$LOWER"* )
					VALUE=$ID
					RESOLVED=`git rev-parse --verify --quiet "$ID^{commit}"` &&
						[ "$RESOLVED" ] && return 0 ;;
				esac
			done
			# No commit to read. If origin leads to this id it is damage;
			# the walk lists the id, or names it as what stopped it.
			[ "$VALUE" ] && git rev-list --remotes --tags 2>&1 | grep -q "$VALUE" && return 1 ;;
	esac
	echo "Error: target ref does not exist: $TARGET_REF" && exit 1
}

# The ref in a store that has changed since. A repair works for the commit this
# run started with only.
resolve_again() {
	FIRST=$VALUE
	cd "$REF_DIR"
	resolve_ref || refuse "the object of $TARGET_REF cannot be read"
	cd - > /dev/null
	[ "$VALUE" = "$FIRST" ] || refuse "$TARGET_REF moved from $FIRST to $VALUE during this run"
}

# Can the store not hand out the wanted commit? A torn blob is an 'error:' line
# at exit 0. Only after a failure: 18 seconds on a Chromium tree.
store_damaged() {
	[ "$TARGET_REF" ] || return 1
	(
		LC_ALL=C
		export LC_ALL
		cd "$REF_DIR" || exit 1
		BAD=`git rev-list --objects --verify-objects --no-walk "$RESOLVED" 2>&1 >/dev/null` || exit 0
		printf '%s\n' "$BAD" | grep -q '^error:'
	)
}

# Always --force: a plain checkout can return 0 with tracked files still
# modified. -B from origin/X, not from the commit id: that sets
# branch.X.remote/merge, which is what makes a bare 'git push' later work.
checkout() {
	cd "$TARGET_DIR"
	# git 2.43 answers a root tree it cannot read with an empty index, an
	# empty work tree and exit 0; fixed upstream in February 2024.
	git cat-file -p "$RESOLVED^{tree}" >/dev/null
	case "$RESOLVED" in
		refs/remotes/origin/* )
			git checkout --force -B "${RESOLVED#refs/remotes/origin/}" "$RESOLVED" ;;
		* )
			git checkout --force "$RESOLVED" ;;
	esac
	# A ref left behind in the checkout ends in exit 0 on an older commit.
	# Peeled: an annotated tag is an object of its own.
	HAVE=`git rev-parse HEAD`
	WANT=`git rev-parse "$VALUE^{commit}"`
	[ "$HAVE" = "$WANT" ] || refuse "HEAD is $HAVE, expected $WANT"
	cd - > /dev/null
}

target_steps() {
	if [ -d "$TARGET_DIR/.git" ] && [ ! -L "$TARGET_DIR/.git" ]; then
		update_target_repo
	else
		clone_target_repo
	fi
	[ "$CLEAN" ] && clean
	[ -z "$TARGET_REF" ] || checkout
}

# The repairs, the cheapest first, each done once in a run and followed by the
# same steps.
repair_target() {
	# Nothing in a target's .git is worth saving - HEAD, branches and index come
	# back from origin and the store; the work tree is not touched.
	rm -rf "$TARGET_DIR/.git"
	attempt target_steps
	[ "$RESULT" = 0 ] && return 0
	if store_damaged; then
		reclone_ref_repo
		resolve_again
		attempt target_steps
		[ "$RESULT" = 0 ] && return 0
	fi
	# What is left sits in the work tree. Emptying it is for a commit that the
	# origin still has under this name, so it is asked once more, always.
	[ "$TARGET_REF" ] || exit 1
	attempt clone_ref_repo "$REF_DIR"
	[ "$RESULT" = 0 ] || refuse "$URL not answering; keeping $TARGET_DIR"
	resolve_again
	echo "SELF-HEAL: target reclone $TARGET_DIR"
	# The directory stays, it can be a mount point.
	find "$TARGET_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
	# Left are directories without write permission. Not chmod -R: a file can
	# be a hard link to somebody's.
	find "$TARGET_DIR" -mindepth 1 -type d -exec chmod u+rwx {} \; || true
	find "$TARGET_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf {} + || true
	target_steps
}

[ $# -eq 0 ] && usage

untraced take_token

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

# Only the tests turn these down; a run in CI gets the defaults.
FETCH_RETRIES=5
FETCH_DELAY=2
case "$GIT_FETCH_RETRIES" in '' | *[!0-9]* ) ;; * ) FETCH_RETRIES=$GIT_FETCH_RETRIES ;; esac
case "$GIT_FETCH_DELAY" in '' | *[!0-9]* ) ;; * ) FETCH_DELAY=$GIT_FETCH_DELAY ;; esac

[ -z "$URL" ] && echo Error: repo not defined && usage
[ -z "$REF_DIR" ] && echo Error: reference dir required && usage
[ "$TARGET_REF" ] && [ -z "$TARGET_DIR" ] && echo Error: --target-ref requires --target-dir && usage

prepare_dir "$REF_DIR"
REF_DIR=$DIR_ABS
if [ "$TARGET_DIR" ]; then
	prepare_dir "$TARGET_DIR"
	TARGET_DIR=$DIR_ABS
	check_disjoint
fi
# Before the first write to either.
check_url "$REF_DIR"
[ "$TARGET_DIR" ] && check_url "$TARGET_DIR/.git"

update_ref_repo

[ "$TARGET_DIR" ] || exit 0

# Before the checkout is touched: a typo in 'ref:' must not cost the caller
# their build dir.
if [ "$TARGET_REF" ]; then
	READS=1
	cd "$REF_DIR"
	resolve_ref || READS=
	cd - > /dev/null
	if [ -z "$READS" ]; then
		reclone_ref_repo
		resolve_again
	fi
fi

attempt target_steps
if [ "$RESULT" != 0 ]; then
	repair_target
fi

exit 0
