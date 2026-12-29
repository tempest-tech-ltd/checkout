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
	if [ "$URL" = "https://${URL#https://}" ] && [ "$GITHUB_TOKEN" ]; then
		CREDS=$(echo -n "x-access-token:$GITHUB_TOKEN" | base64 | tr -d '\n')
		git config http.extraHeader "Authorization: basic $CREDS"
	fi
	add_refspec '+refs/pull/*/head:refs/remotes/origin/pull/*/head'
	add_refspec '+refs/pull/*/merge:refs/remotes/origin/pull/*/merge'
}

# The remote and the refspecs are named here as well as in the config: a bare
# 'git fetch' follows branch.<current>.remote, and a refspec that an included
# config file adds survives set_git_cfg. Either one leaves origin/X behind and
# the checkout green on an older commit. Tags are a refspec too: git ignores
# --prune-tags once a refspec is on the command line.
fetch_origin() {
	gitm "$@" fetch --prune --force --recurse-submodules=no origin \
		'+refs/heads/*:refs/remotes/origin/*' \
		'+refs/tags/*:refs/tags/*' \
		'+refs/pull/*/head:refs/remotes/origin/pull/*/head' \
		'+refs/pull/*/merge:refs/remotes/origin/pull/*/merge'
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
	cd "$REF_DIR"
	git init --bare
	set_git_cfg
	fetch_origin -c gc.auto=0
	cd - > /dev/null
}

update_ref_repo() {
	[ -d "$REF_DIR/objects" ] || [ -d "$REF_DIR/refs" ] || [ -z "$(ls -A "$REF_DIR")" ] ||
		refuse "not a repository store: $REF_DIR"
	clone_ref_repo
}

clone_target_repo() {
	[ -z "$(ls -A "$TARGET_DIR")" ] || refuse "$TARGET_DIR has files and no .git directory"
	update_target_repo
}

update_target_repo() {
	cd "$TARGET_DIR"
	# git would write through a symlink.
	[ ! -d .git ] || [ -z "$(find .git -type l)" ] || refuse "a symlink in $TARGET_DIR/.git"
	git init
	set_git_cfg
	# Rewritten every run: the file goes with the .git that held it, and a
	# store the caller moved is the caller's decision, not a mismatch.
	echo "$REF_DIR"/objects > .git/objects/info/alternates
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

	[ "$(git status --porcelain --ignored)" ] && echo Clean failed && exit 1
	cd - > /dev/null
}

checkout() {
	cd "$TARGET_DIR"
	if [ "$(git branch --remotes --list origin/$TARGET_REF)" ]; then
		git checkout -B $TARGET_REF origin/$TARGET_REF
	else
		git checkout $TARGET_REF
	fi
	cd - > /dev/null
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

if [ -z "$TARGET_DIR" ]; then
	:
elif [ -d "$TARGET_DIR/.git" ]; then
	update_target_repo
	[ "$CLEAN" ] && clean
else
	clone_target_repo
fi

[ "$TARGET_REF" ] && checkout

exit 0
