#!/bin/sh

# Off inside 'if ! f' and 'f || x': ref_steps and target_steps guard every
# command with '|| return 1'; clean is judged by its final git status.
set -e

# Each of these sends git to another repository than the one it stands in.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
	GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_CONFIG GIT_SHALLOW_FILE \
	GIT_GRAFT_FILE

usage() {
	echo Usage: `basename $0` "[--repo REPO_URL] [--ref-dir DIR] [--target-dir DIR] [--target-ref GIT_REF] [--clean] [--debug]"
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
# defaults, so a healthy index stays valid.
git() {
	command git --no-replace-objects -c core.hooksPath=/dev/null \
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
fetch_origin() {
	gitm "$@" fetch --prune --force --recurse-submodules=no origin \
		'+refs/heads/*:refs/remotes/origin/*' \
		'+refs/tags/*:refs/tags/*' \
		'+refs/pull/*/head:refs/remotes/origin/pull/*/head' \
		'+refs/pull/*/merge:refs/remotes/origin/pull/*/merge' \
		'+refs/heads/pull/*:refs/checkout/heads/pull/*'
}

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

drop_token_env() {
	GIT_CONFIG_COUNT=0
	export GIT_CONFIG_COUNT
	unset GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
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

# From the file, not through git: the repository may not open at all, and a
# config git cannot parse still says in its text whose it is.
check_url() {
	GURL=`git config --file "$1/config" --get remote.origin.url 2>/dev/null` ||
		GURL=`awk '/^[ \t]*\[/ { on = /^[ \t]*\[remote "origin"\]/ }
			on && /^[ \t]*url[ \t]*=/ { sub(/^[^=]*=[ \t]*/, ""); sub(/[ \t\r]*$/, ""); url = $0 }
			END { print url }' "$1/config" 2>/dev/null` || GURL=
	[ -z "$GURL" ] || same_repo "$GURL" "$URL" || refuse "$1 belongs to $GURL, not $URL"
}

# git writes through these. Not HEAD, which it replaces, nor objects, which an
# admin may have moved to another disk.
check_links() {
	[ -z "`find "$1/config" "$1/index" "$1/packed-refs" "$1/refs" "$1/logs" -type l 2>/dev/null`" ] ||
		refuse "a symlink in $1 leads into another repository"
}

# Does git dir $1 have a ref that begins with $2, loose or packed.
has_refs() {
	[ "`find "$1/$2" -type f 2>/dev/null | head -n 1`" ] || grep -q " $2" "$1/packed-refs" 2>/dev/null
}

# Both checks only read, and run before the first write to either directory: a
# wrong path must cost its owner nothing. What passes may be rebuilt.
check_store() {
	if [ ! -d "$REF_DIR/refs" ] && [ "`find "$REF_DIR" -mindepth 1 -maxdepth 1`" ]; then
		[ -d "$REF_DIR/objects" ] && { [ -e "$REF_DIR/HEAD" ] || [ -e "$REF_DIR/config" ]; } ||
			refuse "not a repository store: $REF_DIR"
	fi
	check_url "$REF_DIR"
	check_links "$REF_DIR"
	[ "`git config --file "$REF_DIR/config" --bool --get core.bare 2>/dev/null`" = false ] &&
		refuse "$REF_DIR is the git dir of a checkout"
	[ -z "$GURL" ] && has_refs "$REF_DIR" refs/heads/ && refuse "$REF_DIR has branches of its own"
	return 0
}

check_target() {
	GDIR=$TARGET_DIR/.git
	if [ -L "$GDIR" ] || [ -f "$GDIR" ]; then
		# Only the link would go, unless the other end counts on it.
		if [ -f "$GDIR" ]; then
			GDIR=`awk 'sub(/^gitdir: /, "") { sub(/\r$/, ""); print }' "$GDIR"`
			[ "$GDIR" ] || return 0
			case "$GDIR" in /* | ?:* ) ;; * ) GDIR=$TARGET_DIR/$GDIR ;; esac
		fi
		check_url "$GDIR"
		[ -f "$GDIR/gitdir" ] || git config --file "$GDIR/config" --get core.worktree >/dev/null 2>&1 &&
			refuse "$TARGET_DIR is a work tree of $GDIR"
	elif [ -d "$GDIR" ]; then
		check_url "$GDIR"
		check_links "$GDIR"
		# This one file below objects is ours to write.
		[ -L "$GDIR/objects/info" ] || [ -L "$GDIR/objects/info/alternates" ] &&
			refuse "a symlink in $GDIR leads into another repository"
	elif [ -e "$TARGET_DIR/HEAD" ] && [ -d "$TARGET_DIR/objects" ] && [ -d "$TARGET_DIR/refs" ]; then
		refuse "$TARGET_DIR is a bare repository"
	else
		return 0
	fi
	[ "$GURL" ] && return 0
	# No url, but it borrows from our store: ours, with a damaged config.
	BORROWS=`head -n 1 "$GDIR/objects/info/alternates" 2>/dev/null` || BORROWS=
	[ "$BORROWS" ] && [ "`abs_path "${BORROWS%/objects}" 2>/dev/null`" = "$REF_DIR" ] && return 0
	has_refs "$GDIR" refs/ || [ "`find "$GDIR/objects" -name info -prune -o -type f -print 2>/dev/null | head -n 1`" ] &&
		refuse "$GDIR has a history of its own and no origin"
	return 0
}

# 'init --bare' over a live store rewrites the files a full disk leaves torn
# and touches no object, so it runs every time rather than after a diagnosis.
ref_steps() {
	clear_locks .
	git init --bare || return 1
	# With a HEAD git cannot read this is no repository to it, and the commands
	# below would work on the next one up the path.
	git rev-parse --resolve-git-dir . >/dev/null || return 1
	set_git_cfg || return 1
	# A token an older version of this script left in the store.
	git config --unset-all http.extraHeader 2>/dev/null || true
	fetch_origin -c gc.auto=0 || return 1
	return 0
}

# The new store is cloned beside the old one, which goes only when the new one
# is complete and in its place: an origin that is down, or that lists its refs
# and then sends no pack, costs no store. mktemp picks the name, so no
# directory is deleted for being called something.
reclone_store() {
	SWAP=`mktemp -d "$REF_DIR.XXXXXX"` || exit 1
	# mktemp closes its directory to other users; the store must not be.
	mkdir "$SWAP/new" || exit 1
	if ! ( cd "$SWAP/new" && untraced grant_token_env && ref_steps ); then
		rm -rf "$SWAP"
		refuse "$URL not answering with a clone; keeping $REF_DIR"
	fi
	if ! mv "$REF_DIR" "$SWAP/old"; then
		# Not 'old': a move to another disk that failed halfway left part there.
		rm -rf "$SWAP/new"
		rmdir "$SWAP"
		refuse "$REF_DIR cannot be moved"
	fi
	if ! mv "$SWAP/new" "$REF_DIR"; then
		[ ! -e "$REF_DIR" ] && mv "$SWAP/old" "$REF_DIR" && rm -rf "$SWAP"
		[ -d "$SWAP/old" ] && echo "The old store is in $SWAP/old"
		refuse "the new store cannot be moved to $REF_DIR"
	fi
	echo "SELF-HEAL: store reclone $REF_DIR"
	rm -rf "$SWAP" || true
	SWAPPED=1
}

ref_repo() {
	SAVED_PWD=$PWD
	REINIT=
	SWAPPED=
	if [ -d "$REF_DIR/objects" ] || [ -d "$REF_DIR/refs" ]; then
		[ "`git -C "$REF_DIR" rev-parse --is-bare-repository 2>/dev/null`" = true ] || REINIT=1
	fi
	untraced grant_token_env
	cd "$REF_DIR"
	if ! ref_steps; then
		drop_token_env
		cd "$SAVED_PWD"
		reclone_store
	elif [ "$REINIT" ]; then
		echo "SELF-HEAL: store reinit $REF_DIR"
	fi
	drop_token_env
	cd "$SAVED_PWD"
}

# The git dir is the .git of this directory and the work tree starts here: not
# a repository further up the path, nor a work tree the config names.
git_is_here() {
	[ "`git rev-parse --git-dir --show-cdup`" = .git ]
}

# The one place that deletes a .git. The branches and commits of a linked
# worktree live in it, and that directory is somebody's.
drop_git_dir() {
	for LINK in .git/worktrees/*/gitdir; do
		[ -f "$LINK" ] && ( cd "${LINK%/gitdir}" && [ -e "`cat gitdir`" ] ) &&
			refuse "$TARGET_DIR/.git needs a repair, but `cat "$LINK"` still uses it"
	done
	# The config goes last: the url in it is how the next run knows for ours
	# what a killed one left.
	[ ! -d .git ] || find .git -mindepth 1 -maxdepth 1 ! -name config -exec rm -rf {} +
	rm -rf .git
	REBUILT=1
}

# Nothing in a target's .git is worth saving - HEAD, branches and index come
# back from origin and the store; the work tree is never touched.
init_target_repo() {
	# A stale config.lock would stop init and the config writes below.
	clear_locks .git
	# clean and checkout would act on the directory it names, not on this one.
	git config --file .git/config --unset-all core.worktree 2>/dev/null || true
	if [ -d .git ] && git_is_here 2>/dev/null &&
		[ "`git config --get remote.origin.url 2>/dev/null`" ]; then
		:
	else
		# A dir with files but no .git is a repair, not a fresh clone.
		[ "`find . -mindepth 1 -maxdepth 1`" ] && echo "SELF-HEAL: target git-dir $TARGET_DIR"
		drop_git_dir
	fi
	git init
	git_is_here || { echo "Error: git does not work on $TARGET_DIR/.git" && exit 1; }
	set_git_cfg
	# Checked every run: the file goes with the .git that held it, and a store
	# the caller moved is the caller's decision, not a mismatch. Not written
	# when it is right: a power loss empties what was written last, and after a
	# lost config this file is what shows that the checkout is ours.
	echo "$REF_DIR"/objects | cmp -s - .git/objects/info/alternates ||
		echo "$REF_DIR"/objects > .git/objects/info/alternates
	git config --unset-all http.extraHeader 2>/dev/null || true
	untraced grant_token_config
}

clean() {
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

	LEFT=`git status --porcelain --ignored` || return 1
	[ "$LEFT" ] && echo Clean failed && return 1
	return 0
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
	if [ "$TAG" ] && VALUE=`git show-ref --verify --hash "refs/tags/$TAG" 2>/dev/null`; then
		RESOLVED=refs/tags/$TAG
		# A tag can name a blob or a tree, and that is a wrong request. A tag
		# whose object cannot be read is damage, and goes to the repair.
		TYPE=`git cat-file -t "$RESOLVED^{}" 2>/dev/null` || return 1
		[ "$TYPE" = commit ] && return 0
		echo "Error: target ref is not a commit: $TARGET_REF" && exit 1
	fi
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
			# No commit to read. It is damage if the object is there and does
			# not read, or if origin leads to this id: the walk lists the id,
			# or names it as what stopped it, unless another damaged commit
			# stops it earlier.
			[ "$VALUE" ] && git cat-file -e "$VALUE" 2>/dev/null &&
				! git cat-file -p "$VALUE" >/dev/null 2>&1 && return 1
			[ "$VALUE" ] && git rev-list --remotes --tags 2>&1 | grep -q "$VALUE" && return 1 ;;
	esac
	echo "Error: target ref does not exist: $TARGET_REF" && exit 1
}

# Always --force: a plain checkout can return 0 with tracked files still
# modified. -B from origin/X, not from the commit id: that sets
# branch.X.remote/merge, which is what makes a bare 'git push' later work.
checkout() {
	# git 2.43 answers a root tree it cannot read with an empty index, an
	# empty work tree and exit 0; fixed upstream in February 2024.
	git cat-file -p "$RESOLVED^{tree}" >/dev/null 2>&1 || return 1
	case "$RESOLVED" in
		refs/remotes/origin/* )
			git checkout --force -B "${RESOLVED#refs/remotes/origin/}" "$RESOLVED" || return 1 ;;
		* )
			git checkout --force "$RESOLVED" || return 1 ;;
	esac
	# A refspec lost along the way leaves the remote ref behind and the
	# checkout returns 0 on an older commit. Peeled: an annotated tag is an
	# object of its own.
	HAVE=`git rev-parse HEAD` || return 1
	WANT=`git rev-parse "$EXPECTED^{commit}"` || return 1
	[ "$HAVE" = "$WANT" ] && return 0
	echo "Error: HEAD is $HAVE, expected $WANT"
	return 1
}

# EXPECTED is what the ref was when this run first saw it, and a repair works
# for that commit only. LOCAL: this attempt fetched and found the same, so what
# fails after that is on this machine.
target_steps() {
	LOCAL=
	fetch_origin || return 1
	# Before clean: a typo in 'ref:' must not cost the caller their build dir.
	if [ "$TARGET_REF" ]; then
		READS=1
		resolve_ref || READS=
		EXPECTED=${EXPECTED:-$VALUE}
		[ "$VALUE" = "$EXPECTED" ] || refuse "$TARGET_REF moved from $EXPECTED to $VALUE during this run"
		LOCAL=1
		[ "$READS" ] || return 1
	fi
	# A sparse checkout leaves tracked files unwritten at exit 0; a new .git has
	# no patterns. The key alone, set for the whole machine, is harmless.
	[ "`git config --bool core.sparseCheckout`" = true ] && [ -e .git/info/sparse-checkout ] && return 1
	if [ "$CLEAN" ]; then
		clean || return 1
	fi
	[ "$TARGET_REF" ] && { checkout || return 1; }
	return 0
}

# Can the store not hand out the wanted commit? Read in the store itself, which
# was fetched in this run: the target may not have got as far as its refs. A
# torn blob is an 'error:' line at exit 0. Only after a failure: 18 seconds on a
# Chromium tree.
store_damaged() {
	(
		LC_ALL=C
		export LC_ALL
		cd "$REF_DIR" || exit 1
		resolve_ref || exit 0
		BAD=`git rev-list --objects --verify-objects --no-walk "$RESOLVED" 2>&1 >/dev/null` || exit 0
		printf '%s\n' "$BAD" | grep -q '^error:'
	) >/dev/null
}

# The repairs, the cheapest first, each done once in a run and followed by the
# same steps.
repair_target() {
	# A target's .git is references into the store's objects; after a store
	# reclone they can point at nothing, and fetch, clean and checkout fail
	# against a healthy store - on this run and on every next one.
	if [ -z "$REBUILT" ]; then
		drop_git_dir
		init_target_repo
		target_steps && return 0
	fi
	if store_damaged; then
		[ "$SWAPPED" ] && refuse "$REF_DIR is damaged again after a new clone"
		reclone_store
		target_steps && return 0
	fi
	# What is left sits in the work tree, unless the last attempt got no data.
	[ "$LOCAL" ] || exit 1
	echo "SELF-HEAL: target reclone $TARGET_DIR"
	# .git first: files without one are what the next run repairs if this one
	# is killed here. The directory stays, it can be a mount point.
	drop_git_dir
	find "$TARGET_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
	# Left are directories without write permission. Not chmod -R: a file can
	# be a hard link to somebody's.
	find "$TARGET_DIR" -mindepth 1 -type d -exec chmod u+rwx {} \; || true
	find "$TARGET_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf {} + || true
	init_target_repo
	target_steps || exit 1
}

target_repo() {
	SAVED_PWD=$PWD
	cd "$TARGET_DIR"
	# A .git symlink resolves into another checkout, whose HEAD and index the
	# commands below would move; -d follows it. Only the link goes.
	[ -L .git ] && rm -f .git
	REBUILT=
	EXPECTED=
	init_target_repo
	target_steps || repair_target
	cd "$SAVED_PWD"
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
[ -z "$REF_DIR" ] && echo Error: reference dir required to clone && usage
[ "$TARGET_REF" ] && [ -z "$TARGET_DIR" ] && echo Error: --target-ref requires --target-dir && usage

prepare_dir "$REF_DIR"
REF_DIR=$DIR_ABS
if [ "$TARGET_DIR" ]; then
	prepare_dir "$TARGET_DIR"
	TARGET_DIR=$DIR_ABS
	check_disjoint
fi
check_store
[ "$TARGET_DIR" ] && check_target

ref_repo

[ "$TARGET_DIR" ] && target_repo

exit 0
