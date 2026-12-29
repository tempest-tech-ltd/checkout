#!/bin/bash
# Integration tests for git-checkout.sh, against real repositories.
#
#   ./test.sh            run under bash
#   SH=dash ./test.sh    run the script under dash (the agents run it on
#                        git-bash and on macOS, where bash is still 3.2)
#
# A case makes a state on disk, runs the script, and looks at what is there
# afterwards: files, refs, config that a later step reads, exit 0 or not. It
# does not look at messages, at the number of an exit code, or at how the script
# got there, so it can judge any other implementation. The states that
# test-scenarios.sh covers are not repeated here.
set -u

SCRIPT=$(cd "$(dirname "$0")" && pwd)/git-checkout.sh
SH=${SH:-bash}
# git-bash hands git a windows spelling of a path, and git gives that one back.
physical() ( cd "$1" && { [ "${MSYSTEM:-}" ] && pwd -W || pwd -P; } )
T=$(mktemp -d) && T=$(physical "$T") && [ "$T" ] || exit 1
unset GITHUB_TOKEN CHECKOUT_TOKEN
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=$T/config GIT_FETCH_RETRIES=1 GIT_FETCH_DELAY=0
mkdir "$T/template" # empty: the sample hooks are most of the size of a repository
printf '[init]\n\tdefaultBranch = main\n\ttemplateDir = %s\n[user]\n\tname = t\n\temail = t@t\n' "$T/template" > "$T/config"

# --- how a case runs ------------------------------------------------------
# t <name> <function> [args]: one case in a new directory W, eight at a time.
N=0
t() {
	N=$((N + 1)); mkdir "$T/$N"
	one_case "$N" "$@" &
	[ $((N % 8)) != 0 ] || wait
}
one_case() {
	local n=$1 name=$2; shift 2
	cp "$T/config" "$T/$n"
	( set -e; cd "$T/$n"; W=$T/$n URL=$T/$n/origin.git
	  export W GIT_CONFIG_GLOBAL=$W/config; "$@" ) > "$T/$n/log" 2>&1
	if [ $? = 0 ]; then echo "ok   - $name"
	else echo "FAIL - $name"; tail -n 25 "$T/$n/log" | sed 's/^/    /'; fi > "$T/$n/result"
}
fail() { echo "WRONG: $1"; exit 1; }

# script <args>: RC is the exit code. bin/ is where a case puts programs, and
# the file 'pid' has the process of the script. VARS is for its environment.
script() {
	RC=0; env PATH="$PWD/bin:$PATH" ${VARS-} sh -c 'echo $$ > pid; exec "$@"' sh "$SH" "$SCRIPT" "$@" > out 2>&1 || RC=$?
	echo "+ git-checkout.sh $*"; cat out
}
# run <ref> [args]: on our store and our checkout.
run() { script --repo "$URL" --ref-dir "${STORE:-store.git}" --target-dir "${SRC:-src}" --target-ref "$@"; }

# --- what a run left ------------------------------------------------------
stopped() { [ "$RC" != 0 ] || fail "exit 0"; }
# right <ref>: exit 0, and the checkout is that commit of the origin.
right() {
	local src=${SRC:-src} id file
	[ "$RC" = 0 ] || fail "exit $RC"
	id=$(git -C origin.git rev-parse "$1^{commit}")
	[ "$(git -C "$src" rev-parse HEAD)" = "$id" ] || fail "HEAD is not $1"
	for file in $(git -C origin.git ls-tree -r --name-only "$id"); do
		git -C origin.git show "$id:$file" | cmp - "$src/$file" || fail "$file is not that of $1"
	done
	[ -z "$(git -C "$src" status --porcelain --untracked-files=no)" ] || fail "git sees changes"
}
right_or_stopped() { [ "$RC" != 0 ] || right "$1"; }
kept() { [ "$(cat src/untracked)" = KEEP ] || fail "the untracked file is gone"; }
# Every file and link in these directories, with its content.
shot() { find "$@" -type f -exec cksum {} + | sort; find "$@" -type l -exec ls -l {} + | sort; }
# untouched "<directories>" <command>: it changes nothing there.
untouched() {
	local dirs=$1; shift
	shot $dirs > shot; "$@"; shot $dirs | diff shot - || fail "files in $dirs changed"
}
# The checkout as its user knows it: HEAD, branches, files.
work() {
	cat src/.git/HEAD; git -C src for-each-ref refs/heads
	find src -name .git -prune -o -type f -exec cksum {} + | sort
}
# refused <command>: it fails, and the checkout is as it was.
refused() { local before; before=$(work); "$@"; stopped; [ "$before" = "$(work)" ] || fail "the checkout changed"; }

# --- what a case starts from ----------------------------------------------
# On the origin: c1 (also branch 'old'), c2 and c3 on 'main', and one commit
# that only the annotated tag 'side' leads to. In our store: all of it, as loose
# objects. In our checkout: 'old', an untracked file and a local branch.
mkdir "$T/made" && cd "$T/made" || exit 1
( set -e
  git init -q --bare origin.git; git init -q "$T/seed"; cd "$T/seed"
  mkdir sub; echo one > a; echo steady > sub/b; git add .; git commit -qm c1; git branch old
  echo two > a; git commit -qam c2; echo three > a; git commit -qam c3
  git checkout -q --detach; echo side > a; git commit -qam side; git tag -a -m side side
  git push -q "$T/made/origin.git" old main side; cd "$T/made"
  git init -q --bare store.git; git -C store.git remote add origin "$T/made/origin.git"
  git -C store.git fetch -q --tags origin '+refs/heads/*:refs/remotes/origin/*'
  git init -q src; git -C src remote add origin "$T/made/origin.git"
  echo "$T/made/store.git/objects" > src/.git/objects/info/alternates
  git -C src fetch -q --tags origin '+refs/heads/*:refs/remotes/origin/*'
  git -C src checkout -q -B old origin/old; git -C src branch mine; echo KEEP > src/untracked
)
[ $? = 0 ] || { echo "FAIL - the repositories to test with, in $T"; exit 1; }

ours() {
	cp -R "$T/made/." .; ours_is "$URL"
	echo "$W/store.git/objects" > src/.git/objects/info/alternates
	git -C src update-index -q --refresh
}
ours_is() { git config --file store.git/config remote.origin.url "$1"; git config --file src/.git/config remote.origin.url "$1"; }
# publish <content> <ref>...: refs on the origin to a new commit on top of main,
# with this content in 'a'.
publish() {
	local id ref
	id=$(export GIT_DIR=origin.git GIT_INDEX_FILE=$W/index; git read-tree refs/heads/main
	     git update-index --cacheinfo "100644,$(echo "$1" | git hash-object -w --stdin),a"
	     git commit-tree -p refs/heads/main -m "$1" "$(git write-tree)")
	shift; for ref in "$@"; do git -C origin.git update-ref "$ref" "$id"; done
}
advance() { publish new refs/heads/main; }
# unpublish <ref>...
unpublish() { local ref; for ref in "$@"; do git -C origin.git update-ref -d "$ref"; done; }
# hurt <missing|torn> <object>: in our store.
hurt() {
	local id; id=$(git -C origin.git rev-parse "$2"); id=store.git/objects/${id:0:2}/${id:2}
	chmod u+w "$id"; if [ "$1" = missing ]; then rm "$id"; else : > "$id"; fi
}
# another: a second checkout on our store, on a commit the origin has no more.
another() {
	publish gone refs/heads/gone; git -C store.git fetch -q origin gone
	git clone -qsn store.git another; git -C another checkout -q --detach "$(git -C origin.git rev-parse gone)"
	unpublish refs/heads/gone
}
another_works() { [ "$(git -C another show HEAD:a)" = gone ] || fail "the other checkout lost its objects"; }

# program <name> <shell text>: a program in bin/. N counts its calls.
program() {
	mkdir -p bin; rm -f "bin/$1.n"
	printf '#!/bin/sh\nN=$(($(cat "$W/bin/%s.n" 2>/dev/null || echo 0) + 1)); echo $N > "$W/bin/%s.n"\n%s\n' "$1" "$1" "$2" > "bin/$1"
	chmod +x "bin/$1"
}
# fault <command> <n> <shell text>: happens in the n-th call of that command.
fault() { program "$1" "[ \$N != $2 ] || { $3; }; exec '$(command -v "$1")' \"\$@\""; }
# filter <shell text>: git starts it to write 'a'. It prints the content, or fails.
filter() {
	program smudge "$1"; echo 'a filter=t' > attributes
	git config --global core.attributesFile "$W/attributes"; git config --global filter.t.smudge "'$W/bin/smudge'"
	git config --global filter.t.clean cat; git config --global filter.t.required true
}
# connect <shell text>: happens on every connection to the origin. 'exit 1' is an
# origin that hangs up.
connect() {
	program git-remote-test "$1
exec git remote-ext \"\$1\" \"git %s $W/origin.git\""
	URL=test::origin.git; ours_is "$URL"
}

# Without real symlinks (git-bash), or where a directory without write
# permission does not stop a delete (git-bash, root), some states cannot be made.
if ln -s . "$T/link" 2>/dev/null && [ -L "$T/link" ]; then HAVE_SYMLINK=1; else HAVE_SYMLINK=; fi
mkdir "$T/locked"; : > "$T/locked/file"; chmod a-w "$T/locked"
if rm "$T/locked/file" 2>/dev/null; then HAVE_PERM=; else HAVE_PERM=1; fi
chmod u+w "$T/locked"

# --- what a ref means -----------------------------------------------------
ids() {
	local main side; main=$(git -C "$T/made/origin.git" rev-parse main); side=$(git -C "$T/made/origin.git" rev-parse side)
	ours
	run "$(echo "$main" | tr a-f A-F)"; right main
	run "$side"; right side
	run main; run "${side:0:12}"; right side
}
t "an id in capitals, the id of a tag object, a short one" ids

wrong_ids() {
	local id; ours
	for id in 1234567890123456789012345678901234567890 "$(git -C origin.git rev-parse main:a)" "$(git -C origin.git rev-parse main^{tree})"; do
		refused run "$id" --clean
	done
}
t "an id that is no commit of the origin is refused" wrong_ids

# Every name here is two things on the origin.
names() {
	ours; publish tag refs/tags/main; publish topic refs/heads/topic; publish tag-topic refs/tags/topic
	publish pull refs/pull/42/merge; publish pull-head refs/pull/42/head
	publish tag-pull refs/tags/pull/42/merge refs/tags/pull/42/head refs/tags/pull/next/merge
}
# The shell block of action.yml, run the way the runner runs it.
# event <GITHUB_REF> <github.ref_name> [the ref input]
awk 'on { sub(/^        /, ""); print } /^ *run: [|]/ { on = 1 }' "$(dirname "$SCRIPT")/action.yml" > "$T/action.sh"
event() {
	git config --global "url.$W/origin.git.insteadOf" https://github.com/owner/repo.git
	ours_is https://github.com/owner/repo.git; RC=0
	INPUT_REPOSITORY='' INPUT_COMMON_PATH=store.git INPUT_PATH=src INPUT_REF=${3:-} INPUT_CLEAN=true GITHUB_TOKEN='' \
		DEFAULT_REF=$2 GITHUB_REF=$1 GITHUB_REPOSITORY=owner/repo ACTION_PATH=$(dirname "$SCRIPT") \
		bash --noprofile --norc -eo pipefail "$T/action.sh" || RC=$?
}
events() {
	names
	event refs/tags/main main;          right refs/tags/main
	event refs/pull/42/merge 42/merge;  right refs/pull/42/merge
	event refs/other/x main;            right refs/heads/main
	event refs/tags/topic topic main;   right refs/heads/main
	event refs/heads/main main;         right refs/heads/main
	echo pushed > src/a; git -C src commit -qam pushed; git -C src push -q origin HEAD
	[ "$(git -C origin.git show refs/heads/main:a)" = pushed ] || fail "a push from the checkout does not reach the branch"
	unpublish refs/heads/topic refs/pull/42/merge
	refused event refs/heads/topic topic
	refused event refs/pull/42/merge 42/merge
}
t "the action checks out the ref of the event, by its type" events

plain_names() {
	names
	run refs/tags/main;     right refs/tags/main
	run refs/heads/main;    right refs/heads/main
	run topic;              right refs/heads/topic
	run refs/pull/42/head;  right refs/pull/42/head
	run pull/42/merge;      right refs/pull/42/merge
	run pull/next/merge;    right refs/tags/pull/next/merge
}
t "a full ref is that ref, a plain name a branch, then a tag" plain_names

that_or_nothing() {
	local name; names; unpublish refs/pull/42/merge refs/heads/topic
	for name in refs/heads/topic refs/heads/side "refs/tags/$(git -C origin.git rev-parse main)" refs/tags/old refs/main \
		refs/remotes/origin/main refs/pull/7/merge refs/pull/42/merge pull/42/merge; do
		refused run "$name"
	done
}
t "a full ref that is not there is refused" that_or_nothing

pull_branch() {
	ours; publish branch refs/heads/pull/42/merge
	refused run pull/42/merge; refused run refs/pull/42/merge
	run refs/heads/pull/42/merge; right refs/heads/pull/42/merge
	unpublish refs/heads/pull/42/merge; publish pull refs/pull/42/merge
	refused run refs/heads/pull/42/merge
	run pull/42/merge; right refs/pull/42/merge
}
t "a branch named like a pull request is not one" pull_branch

# --- a healthy checkout ---------------------------------------------------
# quiet <what the checkout has been through> [args of the run]
quiet() {
	ours; run main; right main
	case $1 in
		sparse) git -C src sparse-checkout set --no-cone /a; git -C src sparse-checkout disable ;;
		machine) git config --global core.sparseCheckout true ;;
	esac
	shift
	touch -t 200101010101 src/sub/b; git -C src update-index -q --refresh; touch -r src/sub/b mtime
	advance; run main "$@"; right main
	[ ! src/sub/b -nt mtime ] && [ ! src/sub/b -ot mtime ] || fail "a file that did not change was written"
}
t "an update writes only the files that changed" quiet nothing
t "  with --clean too" quiet nothing --clean
t "  after a sparse checkout that was switched off" quiet sparse
t "  with core.sparseCheckout set for the whole machine" quiet machine

left_refspec() {
	ours; git -C src config --add remote.origin.fetch '^refs/heads/main'
	run main; right main; advance; git -C src fetch -q
	[ "$(git -C src show refs/remotes/origin/main:a)" = new ] || fail "a plain fetch does not bring main"
}
t "a refspec left in the checkout does not hold back a later 'git fetch'" left_refspec

borrows() {
	ours; mv src/.git/objects/info/alternates .
	case $1 in new) mv src src.old ;; torn) printf '%s\0%s\n' "$W/store" ".git/objects" > src/.git/objects/info/alternates ;; esac
	run main; right main
	[ -z "$(find src/.git/objects -type f ! -path '*/info/*')" ] || fail "the checkout has objects of its own"
}
t "a new checkout copies no objects" borrows new
t "a checkout that lost its link to the store copies none either" borrows lost
t "  nor one with a zero byte in that link" borrows torn

# A power loss can empty the files that a run wrote last. A checkout without its
# config is known by its link to the store, so an update leaves that file alone.
link_stays() {
	ours; run main; right main; touch -t 200101010101 src/.git/objects/info/alternates mtime
	advance; run main; right main
	[ ! src/.git/objects/info/alternates -nt mtime ] || fail "the link to the store was written again"
	: > src/.git/config; run main; right main; kept
}
t "an update leaves the link to the store, and with it a lost config is repaired" link_stays

env_vars() {
	ours; git clone -q origin.git theirs; : > theirs/.git/grafts; echo x > theirs/.git/shallow; advance
	local d=$W/theirs/.git
	VARS="GIT_DIR=$d GIT_WORK_TREE=$W/theirs GIT_INDEX_FILE=$d/index GIT_COMMON_DIR=$d GIT_OBJECT_DIRECTORY=$d/objects
		GIT_ALTERNATE_OBJECT_DIRECTORIES=$d/objects GIT_NAMESPACE=x GIT_CONFIG=$d/config GIT_SHALLOW_FILE=$d/shallow GIT_GRAFT_FILE=$d/grafts"
	untouched theirs run main --clean; right main
}
t "git variables of the caller change nothing" env_vars

# --- damage ---------------------------------------------------------------
# damaged <missing|torn> <object> <ref to check out, or 'id' or 'short-id' of the object> [graph] [pack] [fresh]
damaged() {
	ours
	case "$*" in *graph*) git -C store.git commit-graph write --reachable ;; esac
	case "$*" in *pack*) git config --global fetch.unpackLimit 1 ;; esac
	case "$*" in *fresh*) mv src src.old ;; esac
	local ref=$3; case $3 in *id) ref=$(git -C origin.git rev-parse "$2") ;; esac; [ "$3" != short-id ] || ref=${ref:0:10}
	hurt "$1" "$2"; run "$ref"; right "$ref"
	case "$*" in *fresh*) ;; *) kept ;; esac
	[ "$1" = missing ] || git -C store.git fsck || fail "the store is still damaged"
}
while read -r HOW OBJECT REF WITH; do
	t "$HOW in the store: $OBJECT, for $REF${WITH:+ ($WITH)}" damaged $HOW "$OBJECT" $REF $WITH
done <<-END
	torn main:a main pack
	torn main^{tree} main fresh
	missing main main
	torn main main
	torn main main graph
	torn side side
	torn side^{commit} side
	missing main~1 id
	torn main~1 id
	torn main~1 short-id graph
END

# A bad block in a pack hits neighbours: the only way to one torn commit is the
# other. They lie deeper than a fetch looks. A wrong id is not the damage.
bad_block() {
	local id pack; ours; for id in 1 2 3 4 5 6 7 8 9; do publish $id refs/heads/main; done
	run main; right main; git -C store.git repack -qadf --window=0
	pack=$(echo store.git/objects/pack/*.pack); git verify-pack -v "$pack" > list; chmod u+w "$pack"
	for id in $(git -C origin.git rev-parse main~6 main~7); do
		printf '%024d' 0 | dd of="$pack" bs=1 conv=notrunc seek=$(awk "/^$id/ { print \$5 + 5 }" list)
	done
	untouched store.git/objects refused run 1234567890123456789012345678901234567890 --clean
	run "$id"; right main~7; kept
}
t "an id behind another commit that is torn too, and a wrong id beside them" bad_block

torn_tag() {
	ours; run main; local id; id=$(git -C origin.git rev-parse side); id=src/.git/objects/${id:0:2}/${id:2}
	mkdir -p "$(dirname "$id")"; echo torn > "$id"
	run side; right side; kept
}
t "a tag that is torn in the checkout only" torn_tag

lost_head() {
	ours; publish gone refs/heads/gone; run gone; right gone; unpublish refs/heads/gone
	mv store.git/objects lost; mkdir store.git/objects
	run main; right main; kept
}
t "a checkout on a commit that nobody has any more" lost_head

stores() { find . -type d -name objects | sort; }
new_store() {
	ours; printf '[' > store.git/config; mkdir plain; stores > before
	STORE=store.git/ run main; right main; kept; git -C store.git fsck
	stores | cmp - before || fail "a copy of the store stays"
	[ "$(ls -ld store.git | cut -c1-10)" = "$(ls -ld plain | cut -c1-10)" ] || fail "other users cannot read the new store"
}
t "a store that is replaced leaves no copy, and is open to other users" new_store

no_head() { ours; another; mv store.git/HEAD lost; run main; right main; kept; another_works; }
t "a store without a HEAD keeps its objects" no_head

bare_objects() { ours; mkdir lost; mv store.git/refs store.git/config src lost; run main; right main; }
t "a store that lost its refs and its config" bare_objects

moved_objects() {
	ours; mv store.git/objects elsewhere; ln -s "$W/elsewhere" store.git/objects; advance
	run main; right main; [ -L store.git/objects ] || fail "the objects are back on the first disk"
}

# git goes up to the next repository from a directory it cannot read.
inside() {
	git clone -q "$T/made/origin.git" outer; mkdir outer/in; cd outer/in; W=$W/outer/in; URL=$W/origin.git; ours
	: > "$1/HEAD"; git config --file ../.git/config remote.origin.url "$URL"; echo edited > ../a
	advance; untouched "../.git ../a ../sub" run main; right main
}
t "a store with an empty HEAD inside another repository of the same url" inside store.git
t "a checkout with an empty HEAD inside another repository of the same url" inside src/.git

elsewhere() {
	ours; mkdir theirs; echo theirs > theirs/a; advance
	git -C src config extensions.worktreeConfig true; git -C src config --worktree core.worktree "$W/theirs"
	untouched theirs run main --clean; right main
}
t "a config.worktree that names another directory" elsewhere

worktree_gone() {
	ours; git -C src worktree add -q -b linked "$W/linked"; mv linked lost; echo broken > src/.git/index
	run main; right main; kept
}
t "a linked worktree that is gone does not stop a repair" worktree_gone

# --- a run that fails half way --------------------------------------------
no_pack() {
	ours; advance; printf '[' > store.git/config; stores > before
	local blob; blob=$(git -C origin.git rev-parse main:a); blob=origin.git/objects/${blob:0:2}/${blob:2}; mv "$blob" blob
	untouched store.git/objects run main; stopped; kept
	stores | cmp - before || fail "a part of a new store stays"
	mv blob "$blob"; run main; right main
}
t "an origin that lists its refs and sends no data costs no store" no_pack

store_only() { ours; mv origin.git away; script --repo "$URL" --ref-dir store.git; stopped; }
t "a store that cannot be updated is a failure" store_only

flaky() { ours; another; connect '[ $N != 1 ] || exit 1'; VARS=GIT_FETCH_RETRIES=2; run main; right main; another_works; }
t "a connection that fails once costs no store" flaky

second_connection() { ours; advance; connect '[ $N != 2 ] || exit 1'; run main; right_or_stopped main; kept; }
t "a connection that fails later in the run" second_connection

not_a_number() { ours; VARS=GIT_FETCH_RETRIES=lots; run main; right main; }
t "a retry count that is no number" not_a_number

# The checkout of 'a' fails each time, and what happens before that is the case.
midway() { ours; filter "$1; exit 1"; run main; stopped; kept; }
ORIGIN='git --git-dir="$W/origin.git"'
t "the origin goes away during the run" midway '[ ! -d "$W/origin.git" ] || mv "$W/origin.git" "$W/away"'
t "the ref moves during the run" midway "$ORIGIN update-ref refs/heads/main refs/heads/old"
t "the ref is deleted during the run" midway "$ORIGIN update-ref -d refs/heads/main"
t "the ref gives way to a tag of its name during the run" midway \
	"$ORIGIN update-ref -d refs/heads/main; $ORIGIN update-ref refs/tags/main refs/heads/old"

away_with_damage() {
	# 'a' is up to date, so the filter runs only once the checkout is made anew.
	ours; another; run main; right main; hurt torn main:sub/b; mv src/sub/b lost
	filter '[ ! -d "$W/origin.git" ] || mv "$W/origin.git" "$W/away"; cat'
	run main; stopped; kept; another_works
	git config --global --unset core.attributesFile; mv away origin.git; run main; right main; kept
}
t "the origin goes away before a damaged store is replaced" away_with_damage

torn_again() {
	ours; printf '[' > store.git/config; local id; id=$(git -C origin.git rev-parse main:a); id=store.git/objects/${id:0:2}/${id:2}
	filter "chmod u+w '$W/$id'; : > '$W/$id'; exit 1"; run main; stopped; kept
	git config --global --unset core.attributesFile; run main; right main; kept
}
t "a new store that is damaged again" torn_again

late() {
	ours; another; connect "[ \$N != 2 ] || $ORIGIN update-ref refs/heads/late refs/heads/main"
	filter '[ $N -gt 2 ] || exit 1; cat'
	run late; right_or_stopped main; another_works
}
t "a failure on this machine, and a ref the store does not have yet: the store stays" late

# A run that is killed in its n-th call of git, for every eighth n. Only that
# call kills: the parent of a later one may be a process that is not ours. What
# is left running gets no git any more.
killed() {
	local n=$2; while [ ! -e done ]; do
		mkdir "$n"
		( cd "$n"; W=$W/$n; URL=$W/origin.git; ours; mkdir store.git.new store.git.old; echo theirs | tee store.git.new/x > store.git.old/x
		  case $1 in
			store) printf '[' > store.git/config ;;
			checkout) echo broken > src/.git/index; echo own | git -C src hash-object -w --stdin ;;
		  esac
		  program git "[ \$N -lt $n ] || { [ \$N != $n ] || kill -9 \$(cat '$W/pid') \$PPID; exit 1; }; exec '$(command -v git)' \"\$@\""
		  run main
		  [ "$(cat bin/git.n)" -ge "$n" ] || touch ../done
		  mv bin bin.old; untouched "store.git.new store.git.old" run main; right main; kept )
		n=$((n + 8))
	done
}
for FROM in 1 4; do
	t "a job killed while it repairs a store (from call $FROM)" killed store $FROM
	t "a job killed while it repairs a checkout (from call $FROM)" killed checkout $FROM
done

failing_mv() {
	ours; another; git -C another checkout -q --detach "$(git -C origin.git rev-parse old)"
	printf '[' > store.git/config; fault mv "$1" 'exit 1'
	run main; right_or_stopped main; kept; [ "$(git -C another show HEAD:a)" = one ] || fail "the other checkout lost its objects"
	mv bin bin.old; run main; right main; kept
}
for I in 1 2 3; do t "move number $I of the run fails" failing_mv $I; done

undeletable() {
	ours; echo broken > src/.git/index; local id; id=$(echo own | git -C src hash-object -w --stdin); id=src/.git/objects/${id:0:2}
	chmod a-w "$id"; run main; right_or_stopped main; kept
	[ ! -d "$id" ] || chmod u+w "$id"; run main; right main; kept
}
# 'a' is a directory that cannot be emptied, with a hard link to a file of others.
blocked() {
	ours; echo theirs > theirs; chmod 400 theirs
	mv src/a lost; mkdir -p src/a/sub; ln theirs src/a/sub/link; chmod a-w src/a/sub
	run main; right main; [ "$(ls -l theirs | cut -c1-10)" = -r-------- ] || fail "the mode of a file elsewhere changed"
}
if [ "$HAVE_PERM" ]; then
	t "a .git with a part that cannot be deleted" undeletable
	t "a tracked path that is blocked" blocked
fi

# --- whose directory is it ------------------------------------------------
# theirs <store|checkout> <directory> <commands that make it>: a run on it
# fails, and changes no file there nor in our own checkout.
theirs() {
	local STORE=store.git SRC=src as=$1 dir=theirs/$2; shift 2
	ours; mkdir theirs; git clone -q origin.git theirs/tree; git clone -q --bare origin.git theirs/bare
	echo edited > theirs/tree/a; cd theirs; eval "$1"; cd ..; advance
	if [ $as = store ]; then STORE=$dir; else SRC=$dir; fi
	untouched "theirs src" run main --clean; stopped
}
URL2=https://example.invalid/theirs.git
t "a checkout of another url with a torn config" theirs checkout tree "printf '[remote \"origin\"]\n\turl = $URL2\n[\n' > tree/.git/config"
refused_first() {
	ours; git -C src config remote.origin.url "$URL2"; STORE=none.git refused run main
	[ -z "$(ls -A none.git 2>/dev/null)" ] || fail "a store was made"
}
t "no store is made for a checkout of another url" refused_first
t "a .git file that leads to another url" theirs checkout apart \
	"git clone -q --separate-git-dir gitdir tree apart; git -C apart config remote.origin.url $URL2"
t "a linked worktree of our url" theirs checkout linked \
	'git -C tree config remote.origin.url "$URL"; git -C tree worktree add -q -b linked ../linked; echo edited > linked/a'
t "  with a .git file that ends in CR LF" theirs checkout linked 'git -C tree config remote.origin.url "$URL"
	git -C tree worktree add -q -b linked ../linked; echo edited > linked/a; printf "%s\r\n" "$(cat linked/.git)" > crlf; cat crlf > linked/.git'
t "a submodule of our url" theirs checkout tree/module '
	mkdir tree/.git/modules; git clone -q --separate-git-dir tree/.git/modules/m bare tree/module; echo edited > tree/module/a
	git -C tree/module config remote.origin.url "$URL"; git -C tree/module config core.worktree ../../../module'
t "a bare repository as the checkout" theirs checkout bare :
t "a checkout with staged work and no origin" theirs checkout own 'git init -q own; echo own > own/a; git -C own add a'
t "  with its .git below a folder called info" theirs checkout own 'mkdir info; git init -q --separate-git-dir info/meta own; echo own > own/a; git -C own add a'
t "a checkout with its own commit and no origin" theirs checkout own 'git clone -q bare own; git -C own remote remove origin'
t "  with its .git in another place" theirs checkout own 'git clone -q --separate-git-dir gitdir bare own; git -C own remote remove origin; echo edited > own/a'
t "a checkout with its own branches, on the objects of another" theirs checkout own 'git clone -qs tree own; git -C own remote remove origin'
t "a directory with nothing but a folder called objects, as the store" theirs store data 'mkdir -p data/objects; echo x > data/objects/x'
t "a store with branches and no url" theirs store bare \
	'git -C bare config --unset remote.origin.url; mv bare/packed-refs .; git -C bare update-ref refs/heads/own "$(git -C tree rev-parse HEAD)"'
t "  with packed ones" theirs store bare 'git -C bare config --unset remote.origin.url; git -C bare pack-refs --all'
t "the .git of a checkout as the store" theirs store tree/.git 'git -C tree config remote.origin.url "$URL"'

# Metadata that is a link into another repository: git would write through it.
link() {
	ours; git clone -q origin.git theirs; git -C theirs pack-refs --all; git -C theirs tag mine; git -C theirs branch mine; advance
	[ ! -e "$1" ] || mv "$1" aside; mkdir -p "$(dirname "$1")"; ln -s "$W/theirs/.git/${1#*.git/}" "$1"
	untouched theirs run main; right_or_stopped main
}
if [ "$HAVE_SYMLINK" ]; then
	t "a store whose objects were moved to another disk" moved_objects
	t "a .git symlink that leads to another url" theirs checkout tree2 "git -C tree config remote.origin.url $URL2; mkdir tree2; ln -s ../tree/.git tree2/.git"
	for LINK in store.git/config store.git/refs store.git/refs/remotes \
		src/.git/config src/.git/index src/.git/logs src/.git/refs src/.git/refs/heads \
		src/.git/objects/info src/.git/objects/info/alternates; do
		t "$LINK is a symlink into another repository" link $LINK
	done
fi

nowhere() { ours; mv src/.git lost; echo "gitdir: $W/nowhere" > src/.git; run main; right main; kept; }
t "a .git file that leads nowhere is ours to repair" nowhere

# --- a wrong command line -------------------------------------------------
usage() { ours; local args; for args; do eval "refused script $args"; done; }
t "a wrong command line" usage '' '--ref-dir none.git --target-dir src --target-ref main' '--repo "$URL" --ref-dir store.git --target-ref main' \
	'--repo "$URL" --ref-dir store.git --target-dir src --target-ref' '--repo "$URL" --ref-dir store.git --target-dir src --target-ref main --wrong'
t "a checkout without a store" usage '--repo "$URL" --target-dir src --target-ref main'
same_dir() { ours; STORE=both SRC=both run main; stopped; }
t "one new directory for both" same_dir
root() { ours; local dir; for dir in / // //srv/share; do STORE=$dir refused run main; SRC=$dir run main; stopped; done; }
t "the root of a file system" root

# --- the token ------------------------------------------------------------
# private: the origin has an https url, and answers only to the token.
HTTPS=https://example.invalid/origin.git
private() {
	b64=$(printf x-access-token:ghs_SECRET | base64)
	connect "[ \"\$(git config --get-urlmatch http.extraHeader $HTTPS)\" = 'Authorization: basic $b64' ] || exit 1"
	git config --global url.test::origin.git.insteadOf "$HTTPS"; URL=$HTTPS; ours_is "$URL"
}
private_store() {
	ours; another; private; git config --file store.git/config http.extraHeader "Authorization: basic OLD"
	VARS=GITHUB_TOKEN=ghs_SECRET; run main; right main; another_works
	! grep -r "basic OLD" store.git || fail "a token that was left in the store is still there"
}
t "a private origin costs no store" private_store
# 'main' needs a new store and a second checkout; the action always passes
# --debug; a filter is a program that git starts.
token() {
	local b64; ours; private; hurt torn main:a
	filter "env | grep -e SECRET -e $b64 >> '$W/leaked'; cat"
	VARS="GITHUB_TOKEN=ghs_SECRET CHECKOUT_TOKEN=ghs_SECRET_OF_THE_CALLER"; run main --debug; right main; kept
	[ ! -s leaked ] || fail "a filter finds the token in its environment"
	! grep -e SECRET -e "$b64" out || fail "the token is in the output"
	! grep -r -e SECRET -e "$b64" store.git || fail "the token is in the store, which other jobs share"
	echo pushed > src/a; git -C src commit -qam pushed; PATH=$PWD/bin:$PATH git -C src push -q || fail "a later step cannot push"
	VARS=; program git-remote-test "exec git remote-ext \"\$1\" \"git %s $W/origin.git\""; run main; right main
	! grep -r -e SECRET -e "$b64" src/.git || fail "the token outlives the next run"
}
t "a private origin: the token is where the next step needs it, and nowhere else" token

# --- the end --------------------------------------------------------------
wait
I=0; while [ $I -lt $N ]; do I=$((I + 1)); cat "$T/$I/result" || echo "FAIL - case $I has no result"; done | tee "$T/results"
FAILED=$(grep -c '^FAIL' "$T/results")
echo
[ "$HAVE_SYMLINK" ] || echo "no real symlinks here: their cases did not run"
[ "$HAVE_PERM" ] || echo "a directory without write permission does not stop a delete here: those cases did not run"
[ "$FAILED" = 0 ] && cd / && rm -rf "${T:?}" || echo "The files of every case are in $T"
echo "$((N - FAILED)) passed, $FAILED failed (cases)"
[ "$FAILED" = 0 ]
