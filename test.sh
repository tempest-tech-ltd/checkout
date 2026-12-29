#!/bin/bash
# Integration tests for git-checkout.sh, against real repositories.
#
#   ./test.sh            run under bash
#   SH=dash ./test.sh    run the script under dash (the agents run it on
#                        git-bash and on macOS, where bash is still 3.2)
set -u

SCRIPT=$(cd "$(dirname "$0")" && pwd)/git-checkout.sh
SH=${SH:-bash}
T=$(mktemp -d)
# Several cases here wait out the fetch retries. The defaults are what runs on
# an agent, not what a suite can afford.
: "${GIT_FETCH_RETRIES:=2}"
: "${GIT_FETCH_DELAY:=1}"
export GIT_FETCH_RETRIES GIT_FETCH_DELAY

PASS=0; FAIL=0; SKIP=0
ok()    { PASS=$((PASS+1)); echo "ok   - $1"; }
bad()   { FAIL=$((FAIL+1)); echo "FAIL - $1"; }
is()    { [ "$2" = "$3" ] && ok "$1" || bad "$1 (want '$2', got '$3')"; }
rc_is() { [ "$2" = "$RC" ] && ok "$1 (rc=$RC)" || bad "$1 (want rc=$2, got rc=$RC)"; }
has()   { echo "$OUT" | grep -q "$2" && ok "$1" || bad "$1 (output lacks '$2')"; }
hasnt() { echo "$OUT" | grep -q "$2" && bad "$1 (output has '$2')" || ok "$1"; }
skip()  { SKIP=$((SKIP+1)); echo "skip - $1"; }
# git-bash hands git a windows spelling of a posix path and gives it back that
# way, so two strings can name one directory. Compare as directories.
abspath() { ( cd "$1" 2>/dev/null && { [ "${MSYSTEM:-}" ] && pwd -W || pwd -P; } ); }
is_path() {
	[ "$2" = "$3" ] && { ok "$1"; return; }
	A=$(abspath "$2"); B=$(abspath "$3")
	[ -n "$A" ] && [ "$A" = "$B" ] && ok "$1" || bad "$1 (want '$2', got '$3')"
}
objects() { find "$1" -type f 2>/dev/null | wc -l | tr -d ' '; }
# What a target holds itself, leaving out objects/info - where alternates live.
own_objects() { find "$1" -type f 2>/dev/null | grep -v '/info/' | wc -l | tr -d ' '; }

# Every file of commit $2 of origin (or of the repository $3) is in directory $1
# with its content.
holds() {
	local files f from=${3:-$T/origin.git}
	files=$(git -C "$from" ls-tree -r --name-only "$2") && [ "$files" ] || return 1
	for f in $files; do
		[ "$(git -C "$from" show "$2:$f")" = "$(cat "$1/$f" 2>/dev/null)" ] || return 1
	done
}
# Refused or repaired, either will do; exit 0 over other files will not.
never_wrong() {
	[ "$RC" != 0 ] || holds "$2" "$3" && ok "$1 (rc=$RC)" || bad "$1 (rc=0 and the files are not those of $3)"
}

# All of a checkout a refusal must not touch: HEAD, branches, every file.
state() {
	( cd "$1" && cat .git/HEAD && git for-each-ref refs/heads &&
	  find . -path ./.git -prune -o -type f -exec cksum {} + | sort )
}
refused() {
	[ "$RC" != 0 ] && [ "$3" = "$(state "$2")" ] && ok "$1 (rc=$RC)" || bad "$1 (rc=$RC, or the checkout changed)"
}

# Every file and link under $1, .git included, for a directory that is not ours
# to touch. $2 is a path inside it to leave out.
snapshot() {
	( cd "$1" || exit 1
	  find . -path "./${2:-no-such-path}" -prune -o -type f -exec cksum {} + | sort -k3
	  find . -path "./${2:-no-such-path}" -prune -o -type l -print | sort | while read -r L; do echo "$L -> $(readlink "$L")"; done )
}
untouched() { [ "$3" = "$(snapshot "$2" "${4:-}")" ] && ok "$1" || bad "$1"; }

RUN() { local wd=$1; shift; OUT=$(cd "$wd" && "$SH" "$SCRIPT" "$@" 2>&1); RC=$?; }

# --- an origin with a couple of commits, and a work area ------------------
git -c init.defaultBranch=main init -q --bare "$T/origin.git"
git -c init.defaultBranch=main init -q "$T/seed"
cd "$T/seed"; git config user.email t@t; git config user.name t
echo one > a; mkdir sub; echo steady > sub/b
git add .; git commit -qm c1
echo two > a; git commit -qam c2
git push -q "$T/origin.git" main
cd /

# Moves origin/main on: the content of 'a' is the name of the commit.
advance() { ( cd "$T/seed" && echo "$1" > a && git commit -qam "$1" && git push -q "$T/origin.git" main ); }

W=$T/ws; mkdir -p "$W"
ARGS=(--repo "$T/origin.git" --ref-dir ref.git --target-dir src --target-ref main)
HEAL="SELF-HEAL"
TARGET_HEAL="SELF-HEAL: target git-dir"

# Where ln -s only copies - git-bash without winsymlinks:nativestrict - the
# symlink cases would pass without testing anything.
if ln -s . "$T/symprobe" 2>/dev/null && [ -L "$T/symprobe" ]; then HAVE_SYMLINK=1; else HAVE_SYMLINK=; fi
rm -rf "$T/symprobe"
# Where an unwritable directory does not stop a delete - running as root, or
# git-bash, whose chmod does not bite - clean cannot be made to fail.
mkdir -p "$T/wprobe/d"; echo x > "$T/wprobe/d/f"; chmod a-w "$T/wprobe/d"
if rm "$T/wprobe/d/f" 2>/dev/null; then HAVE_PERM=; else HAVE_PERM=1; fi
chmod u+w "$T/wprobe/d"; rm -rf "$T/wprobe"

echo "# checkout under $SH ($("$SH" -c 'echo $0') / git $(git --version | awk '{print $3}'))"

# --- the happy paths ------------------------------------------------------
RUN "$W" "${ARGS[@]}";                        rc_is "fresh clone" 0
is  "  checks out the ref" two "$(cat "$W/src/a")"
[ -s "$W/src/.git/objects/info/alternates" ] && ok "  borrows from the reference store" || bad "  borrows from the reference store"
hasnt "  and heals nothing" "$HEAL"

RUN "$W" "${ARGS[@]}";                        rc_is "update of a healthy checkout" 0
hasnt "  heals nothing either" "$HEAL"

RUN "$W" --repo "$T/origin.git" --ref-dir ref.git
rc_is "the reference store on its own" 0
hasnt "  and still nothing to heal" "$HEAL"

# --- the contract: tracked content always ends up at the ref --------------
echo LOCAL-EDIT > "$W/src/a"
RUN "$W" "${ARGS[@]}";                        rc_is "a modified tracked file" 0
is  "  is reset to the ref" two "$(cat "$W/src/a")"

advance three
echo DIRTY > "$W/src/sub/b"
RUN "$W" "${ARGS[@]}";                        rc_is "a tracked file the new commit does not touch" 0
is  "  is restored all the same" steady "$(cat "$W/src/sub/b")"
is  "  and the ref is checked out" three "$(cat "$W/src/a")"
is  "  leaving the tree clean" "" "$(git -C "$W/src" status --porcelain --untracked-files=no)"

mkdir -p "$W/src/out/devel"; echo CACHE > "$W/src/out/devel/artifact.o"
RUN "$W" "${ARGS[@]}";                        rc_is "an unrelated untracked file" 0
is  "  survives without --clean" CACHE "$(cat "$W/src/out/devel/artifact.o")"

RUN "$W" "${ARGS[@]}" --clean;                rc_is "the same file with --clean" 0
[ -e "$W/src/out/devel/artifact.o" ] && bad "  is removed" || ok "  is removed"

# In info/exclude, not a .gitignore: a tracked file would have to be added to
# the repository, and an untracked one is not ignored - it is just untracked.
printf 'out/\n' > "$W/src/.git/info/exclude"; mkdir -p "$W/src/out"; echo IGNORED > "$W/src/out/ignored.o"
git -C "$W/src" status --porcelain --ignored | grep -q '^!! out/' \
    && ok "prep: git does ignore it" || bad "prep: git does ignore it"
RUN "$W" "${ARGS[@]}";                        rc_is "an ignored file" 0
is  "  survives without --clean" IGNORED "$(cat "$W/src/out/ignored.o")"
RUN "$W" "${ARGS[@]}" --clean;                rc_is "and with --clean" 0
[ -e "$W/src/out/ignored.o" ] && bad "  it is removed" || ok "  it is removed"
hasnt "  by cleaning it, not by rebuilding the git dir" "$TARGET_HEAL"
: > "$W/src/.git/info/exclude"

is  "the branch is set up to push" origin "$(git -C "$W/src" config branch.main.remote)"
is  "  at the ref it was checked out from" refs/heads/main "$(git -C "$W/src" config branch.main.merge)"

# --- a checkout with nothing to check out from ---------------------------
rm -rf "$W/src2"; mkdir -p "$W/src2"
echo STALE > "$W/src2/a"; echo KEEPME > "$W/src2/marker"
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir src2 --target-ref main
rc_is "a work tree that was never a repository" 0
is  "  overwrites an untracked file on a tracked path" three "$(cat "$W/src2/a")"
is  "  and keeps one that is in nobody's way" KEEPME "$(cat "$W/src2/marker")"
is  "  and says so once" 1 "$(echo "$OUT" | grep -c "$TARGET_HEAL")"

rm -rf "$W/src6"
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir src6 --target-ref main
rc_is "a target directory that did not exist" 0
hasnt "  is a clone, not a repair" "$HEAL"

rm -rf "$W/src7"; mkdir -p "$W/src7"
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir src7 --target-ref main
rc_is "an empty target directory" 0
hasnt "  is a clone too" "$HEAL"

# --- damage the action is expected to heal on its own --------------------
mkdir -p "$W/src/out"; echo CACHE > "$W/src/out/artifact.o"
git -C "$W/src" config --unset remote.origin.url
RUN "$W" "${ARGS[@]}";                        rc_is "a target whose remote url is gone" 0
has "  is rebuilt" "$TARGET_HEAL"
is  "  keeping the build cache" CACHE "$(cat "$W/src/out/artifact.o")"
is  "  and the ref is checked out" three "$(cat "$W/src/a")"

rm "$W/src/.git/config"
RUN "$W" "${ARGS[@]}";                        rc_is "a target with no config at all" 0
has "  is rebuilt too" "$TARGET_HEAL"

rm -rf "$W/src/.git"
RUN "$W" "${ARGS[@]}";                        rc_is "a work tree whose .git is gone" 0
is  "  is checked out again" three "$(cat "$W/src/a")"
is  "  the build cache outlives that as well" CACHE "$(cat "$W/src/out/artifact.o")"

head -c 300 /dev/urandom > "$W/src/.git/index"
RUN "$W" "${ARGS[@]}";                        rc_is "a corrupt index" 0
has "  is rebuilt" "$TARGET_HEAL"
is  "  leaving the tree clean" "" "$(git -C "$W/src" status --porcelain --untracked-files=no)"

head -c 300 /dev/urandom > "$W/src/.git/index"
RUN "$W" "${ARGS[@]}" --clean;                rc_is "a corrupt index with --clean" 0
is  "  still honours clean" "" "$(git -C "$W/src" status --porcelain --ignored)"

rm -rf "$W/src3"; git -c init.defaultBranch=main init -q "$W/src3"
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir src3 --target-ref main
rc_is "a target that was init'd but never fetched" 0
is  "  is checked out" three "$(cat "$W/src3/a")"

rm -rf "$W/src4"; mkdir -p "$W/src4"; echo "gitdir: $W/src/.git" > "$W/src4/.git"
S_HEAD=$(git -C "$W/src" rev-parse HEAD); S_TREE=$(git -C "$W/src" status --porcelain)
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir src4 --target-ref main
rc_is "a target whose .git names another checkout" 0
[ -d "$W/src4/.git" ] && ok "  gets a git dir of its own" || bad "  gets a git dir of its own"
is  "  and the ref's content" three "$(cat "$W/src4/a")"
is  "  the other checkout keeps its HEAD" "$S_HEAD" "$(git -C "$W/src" rev-parse HEAD)"
is  "  and its work tree" "$S_TREE" "$(git -C "$W/src" status --porcelain)"
[ -d "$W/src/.git" ] && ok "  along with its git dir" || bad "  along with its git dir"

if [ "$HAVE_SYMLINK" ]; then
	rm -rf "$W/src5"; mkdir -p "$W/src5"; ln -s "$W/src/.git" "$W/src5/.git"
	S_HEAD=$(git -C "$W/src" rev-parse HEAD); S_TREE=$(git -C "$W/src" status --porcelain)
	RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir src5 --target-ref main
	rc_is "a target whose .git is a symlink into another checkout" 0
	[ -L "$W/src5/.git" ] && bad "  gets a git dir of its own" || ok "  gets a git dir of its own"
	is  "  and the ref's content" three "$(cat "$W/src5/a")"
	is  "  the other checkout keeps its HEAD" "$S_HEAD" "$(git -C "$W/src" rev-parse HEAD)"
	is  "  and its work tree" "$S_TREE" "$(git -C "$W/src" status --porcelain)"
	[ -d "$W/src/.git" ] && ok "  along with its git dir" || bad "  along with its git dir"
else
	skip "a target whose .git is a symlink into another checkout (no symlinks here)"
fi

touch "$W/src/.git/index.lock" "$W/src/.git/config.lock" "$W/src/.git/refs/remotes/origin/main.lock"
advance four
RUN "$W" "${ARGS[@]}";                        rc_is "a stale lock in the target" 0
is  "  does not stop the update" four "$(cat "$W/src/a")"
hasnt "  nor costs a rebuild" "$TARGET_HEAL"

touch "$W/ref.git/config.lock" "$W/ref.git/refs/remotes/origin/main.lock"
advance five
RUN "$W" "${ARGS[@]}";                        rc_is "a stale lock in the store" 0
is  "  does not stop the update either" five "$(cat "$W/src/a")"
hasnt "  and heals nothing" "$HEAL"

# --- the reference store is repaired in place before it is replaced ------
OBJ_BEFORE=$(objects "$W/ref.git/objects")
rm "$W/ref.git/HEAD"
RUN "$W" "${ARGS[@]}";                        rc_is "a store with no HEAD" 0
has "  says it was reinitialized" "$HEAL: store reinit"
hasnt "  and was not recloned" "$HEAL: store reclone"
is  "  saying it once" 1 "$(echo "$OUT" | grep -c "$HEAL")"
OBJ_AFTER=$(objects "$W/ref.git/objects")
[ "$OBJ_AFTER" -ge "$OBJ_BEFORE" ] && ok "  keeping its objects ($OBJ_BEFORE -> $OBJ_AFTER)" \
    || bad "  keeping its objects ($OBJ_BEFORE -> $OBJ_AFTER)"
is  "  and targets still read through it" five "$(git -C "$W/src" show HEAD:a)"

git -C "$W/ref.git" config --unset remote.origin.url
git -C "$W/ref.git" config --unset-all remote.origin.fetch
RUN "$W" "${ARGS[@]}";                        rc_is "a store stripped of its url and refspecs" 0
is_path "  gets the url back" "$T/origin.git" "$(git -C "$W/ref.git" config --get remote.origin.url)"
git -C "$W/ref.git" config --get-all remote.origin.fetch | grep -q 'refs/heads' \
    && ok "  and the heads refspec" || bad "  and the heads refspec"
hasnt "  with nothing deleted" "$HEAL"

rm -rf "$W/refF.git"
RUN "$W" --repo "$T/origin.git" --ref-dir refF.git
rc_is "a store that did not exist" 0
hasnt "  is a clone, not a repair" "$HEAL"

rm -rf "$W/refC.git"
RUN "$W" --repo "$T/origin.git" --ref-dir refC.git;  rc_is "prep: a store to break" 0
rm -rf "$W/refC.git/objects"; echo junk > "$W/refC.git/objects"
RUN "$W" --repo "$T/origin.git" --ref-dir refC.git
rc_is "a store whose object store is not a directory" 0
has "  is recloned" "$HEAL: store reclone"
[ -d "$W/refC.git/objects" ] && ok "  and comes back whole" || bad "  and comes back whole"
is_path "  with our origin" "$T/origin.git" "$(git -C "$W/refC.git" config --get remote.origin.url)"

rm -rf "$W/refB.git"
RUN "$W" --repo "$T/origin.git" --ref-dir refB.git;  rc_is "prep: a store to tear" 0
printf '[' > "$W/refB.git/config"
RUN "$W" --repo "$T/origin.git" --ref-dir refB.git
rc_is "a store whose config git cannot parse" 0
is  "  reports one repair, not two" 1 "$(echo "$OUT" | grep -c "$HEAL")"
has "  and it is the reclone" "$HEAL: store reclone"
is_path "  with our origin" "$T/origin.git" "$(git -C "$W/refB.git" config --get remote.origin.url)"

# --- an origin that does not answer deletes nothing ----------------------
OBJ_BEFORE=$(objects "$W/ref.git/objects")
mv "$T/origin.git" "$T/origin-away.git"
RUN "$W" "${ARGS[@]}"
rc_is "an origin that does not answer" 1
has "  says so" "not answering"
hasnt "  and heals nothing" "$HEAL"
is  "  the store keeps its objects" "$OBJ_BEFORE" "$(objects "$W/ref.git/objects")"
is  "  the checkout is left as it was" five "$(cat "$W/src/a")"
[ -d "$W/src/.git" ] && ok "  with its git dir" || bad "  with its git dir"
mv "$T/origin-away.git" "$T/origin.git"
RUN "$W" "${ARGS[@]}";                        rc_is "  and the next run works again" 0

# --- a store is replaced only by a complete one --------------------------
# shim <command>: what stdin holds runs first in every call of that command.
mkdir "$T/shim"
shim() { { echo "#!/bin/bash"; cat; echo "exec '$(command -v "$1")' \"\$@\""; } > "$T/shim/$1"; chmod +x "$T/shim/$1"; }
unshim() { rm -f "$T/shim"/*; }
# RUN with the shims in PATH. $T/pid is the script's own process, for a shim
# that plays a cancelled job.
SHIMMED() {
	local wd=$1; shift
	OUT=$(cd "$wd" && PATH=$T/shim:$PATH sh -c 'echo $$ > "$0"; exec "$@"' "$T/pid" "$SH" "$SCRIPT" "$@" 2>&1); RC=$?
}
beside() { find "$W" -mindepth 1 -maxdepth 1 -name 'refW.git?*' | wc -l | tr -d ' '; }
whole() { [ "$RC" = 0 ] && holds "$W/srcW" main && git -C "$W/refW.git" fsck >/dev/null 2>&1 && ok "$1" || bad "$1 (rc=$RC, or files or store are not whole)"; }
WARGS=(--repo "$T/origin.git" --ref-dir refW.git --target-dir srcW --target-ref main)
RUN "$W" "${WARGS[@]}";                       whole "prep: a store to replace"
tear() { printf '[' > "$W/refW.git/config"; BEFORE=$(snapshot "$W/refW.git"); }

for DIR in new old; do mkdir "$W/refW.git.$DIR"; echo PRECIOUS > "$W/refW.git.$DIR/x"; done
tear
RUN "$W" --repo "$T/origin.git" --ref-dir refW.git/ --target-dir srcW --target-ref main
whole "a torn store given with a trailing slash is replaced"
is  "  its neighbours keep their files" "PRECIOUS PRECIOUS" "$(echo $(cat "$W/refW.git.new/x" "$W/refW.git.old/x"))"
rm -rf "$W/refW.git.new" "$W/refW.git.old"
is  "  nothing else is left beside it" 0 "$(beside)"
mkdir "$T/plain"
is  "  it is as open to others as any directory" "$(ls -ld "$T/plain" | cut -c1-10)" "$(ls -ld "$W/refW.git" | cut -c1-10)"

# kept <name>: the run failed, and the store has every file it had.
kept() {
	[ "$RC" != 0 ] && [ "$BEFORE" = "$(snapshot "$W/refW.git")" ] && ok "$1 costs no store" || bad "$1 costs no store (rc=$RC, or the store changed)"
	is "  and leaves nothing beside it" 0 "$(beside)"
}
tear
BLOB=$(git -C "$T/origin.git" rev-parse main:sub/b | sed 's|^..|&/|')
mv "$T/origin.git/objects/$BLOB" "$T/blob"
RUN "$W" "${WARGS[@]}";                       kept "an origin that lists its refs and sends no pack"
mv "$T/blob" "$T/origin.git/objects/$BLOB"
tear
mv "$T/origin.git" "$T/origin-away.git"
RUN "$W" "${WARGS[@]}";                       kept "an origin that is down"
mv "$T/origin-away.git" "$T/origin.git"
tear
shim mv <<-'EOF'
	case "$1" in */refW.git) exit 1 ;; esac
EOF
SHIMMED "$W" "${WARGS[@]}";                   kept "a store that cannot be moved"
tear
shim mv <<-'EOF'
	case "$1" in */new) exit 1 ;; esac
EOF
SHIMMED "$W" "${WARGS[@]}";                   kept "a new store that cannot be moved into place"
RUN "$W" "${WARGS[@]}";                       whole "  the next run replaces it"

tear; unshim
shim git <<-EOF
	case "\$PWD \$*" in */refW.git*" fetch "* ) [ -f objects/keepme ] || { kill -9 \$(cat "$T/pid") \$PPID; exit 1; } ;; esac
EOF
touch "$W/refW.git/objects/keepme"; BEFORE=$(snapshot "$W/refW.git")
SHIMMED "$W" "${WARGS[@]}"
[ "$RC" != 0 ] && [ "$BEFORE" = "$(snapshot "$W/refW.git")" ] && ok "a job killed while it clones the new store still has the old one" || bad "a job killed while it clones the new store still has the old one (rc=$RC)"
RUN "$W" "${WARGS[@]}";                       whole "  the next run replaces it"
[ "$(beside)" -le 1 ] && ok "  at most one directory stays" || bad "  at most one directory stays"
rm -rf "$W"/refW.git?*

tear; unshim
shim mv <<-EOF
	case "\$1" in */new) kill -9 \$(cat "$T/pid"); exit 1 ;; esac
EOF
SHIMMED "$W" "${WARGS[@]}"
[ "$RC" != 0 ] && ok "a job killed between the two moves" || bad "a job killed between the two moves"
RUN "$W" "${WARGS[@]}";                       whole "  has a store again on the next run"
[ "$(beside)" -le 1 ] && ok "  at most one directory stays" || bad "  at most one directory stays"
rm -rf "$W"/refW.git?*; unshim

# --- a target the store can no longer answer for -------------------------
# What a store that was recloned leaves behind: the target still names the
# commit it was left on, the store no longer has it, and fetch, clean and
# checkout all fail in a target whose store is healthy.
rm -rf "$W/refD.git" "$W/srcD"
( cd "$T/seed" && git checkout -qb vanish && echo v > a && git commit -qam v &&
  git push -q "$T/origin.git" vanish && git checkout -q main )
RUN "$W" --repo "$T/origin.git" --ref-dir refD.git --target-dir srcD --target-ref vanish
rc_is "prep: a target sitting on a branch" 0
echo KEEPME > "$W/srcD/untracked-probe"
git -C "$T/seed" push -q "$T/origin.git" --delete vanish
find "$W/refD.git/objects" -type f -delete
RUN "$W" --repo "$T/origin.git" --ref-dir refD.git --target-dir srcD --target-ref main
rc_is "a target whose commit the store cannot supply any more" 0
has "  fails on the object it cannot read" "bad object"
has "  and rebuilds the target git dir in the same run" "$TARGET_HEAL"
is  "  the ref is checked out" five "$(cat "$W/srcD/a")"
is  "  and the work tree is kept" KEEPME "$(cat "$W/srcD/untracked-probe" 2>/dev/null)"

# --- a store that lost the root tree of the wanted commit ----------------
( cd "$T/seed" && git checkout -qb torn && echo t1 > a && git commit -qam t1 &&
  git push -q "$T/origin.git" torn && git checkout -q main )
RUN "$W" --repo "$T/origin.git" --ref-dir refE.git --target-dir srcE --target-ref torn
rc_is "prep: a target on the commit before" 0
( cd "$T/seed" && git checkout -q torn && echo t2 > a && git commit -qam t2 &&
  git push -q "$T/origin.git" torn && git checkout -q main )
RUN "$W" --repo "$T/origin.git" --ref-dir refE.git;  rc_is "prep: the store has the next one" 0
TREE=$(git -C "$W/refE.git" rev-parse 'refs/remotes/origin/torn^{tree}')
rm -f "$W/refE.git/objects/$(echo "$TREE" | sed 's|^..|&/|')"
git -C "$W/refE.git" cat-file -e "$TREE" 2>/dev/null && bad "prep: its root tree is gone" || ok "prep: its root tree is gone"
cp -R "$W/refE.git" "$W/refE2.git"
RUN "$W" --repo "$T/origin.git" --ref-dir refE.git --target-dir srcE --target-ref torn
never_wrong "a store without the root tree never empties a target at exit 0" "$W/srcE" torn
RUN "$W" --repo "$T/origin.git" --ref-dir refE2.git --target-dir srcE2 --target-ref torn
never_wrong "  nor passes an empty new target off as the commit" "$W/srcE2" torn

# --- objects the store cannot hand out ------------------------------------
# An origin of its own, small enough for a store with loose objects. 'side' is
# on a tag only.
S=$T/small.git; git -c init.defaultBranch=main init -q --bare "$S"
git -c init.defaultBranch=main init -q "$T/smallseed"
( cd "$T/smallseed"; git config user.email t@t; git config user.name t
  mkdir sub; echo one > a; echo steady > sub/b; git add .; git commit -qm c1; git branch old
  echo two > a; git commit -qam c2; echo three > a; git commit -qam c3
  git checkout -q --detach; echo side > a; git commit -qam side; git tag -a -m side side; git checkout -q main
  git push -q "$S" old main side )
id() { git -C "$S" rev-parse "$1"; }
SRUN() { GIT_FETCH_RETRIES=1 GIT_FETCH_DELAY=0 RUN "$W" --repo "$S" --ref-dir refX.git --target-dir srcX --target-ref "$@"; }
rm -rf "$W/refX.git" "$W/srcX"; SRUN old;      rc_is "prep: a store with loose objects" 0
is  "prep: all of them" 0 "$(find "$W/refX.git/objects" -name '*.pack' | wc -l | tr -d ' ')"
echo KEEPME > "$W/srcX/untracked"
mkdir "$T/pair"; cp -R "$W/refX.git" "$W/srcX" "$T/pair/"
# pair <graph|-> <existing|fresh>: the two as they were, on 'old'
pair() {
	rm -rf "$W/refX.git" "$W/srcX"; cp -R "$T/pair/refX.git" "$W/"
	[ "$1" = graph ] && git -C "$W/refX.git" commit-graph write --reachable 2>/dev/null
	[ "$2" = fresh ] || cp -R "$T/pair/srcX" "$W/"
}
# hurt <missing|torn> <object id>
hurt() {
	local f; f=$W/refX.git/objects/$(echo "$2" | sed 's|^..|&/|'); chmod u+w "$f"
	if [ "$1" = missing ]; then rm "$f"; else : > "$f"; fi
}
# healed <name> <commit>
healed() {
	[ "$RC" = 0 ] && [ "$(git -C "$W/srcX" rev-parse HEAD)" = "$(id "$2^{commit}")" ] && holds "$W/srcX" "$2" "$S" \
	    && ok "$1" || bad "$1 (rc=$RC, or not the files of $2)"
	[ "$WHO" = fresh ] || is "  the untracked file is still there" KEEPME "$(cat "$W/srcX/untracked" 2>/dev/null)"
}
sound() { git -C "$W/refX.git" fsck >/dev/null 2>&1 && ok "  the store is whole again" || bad "  the store is whole again"; }
for WHO in existing fresh; do for GRAPH in - graph; do for HOW in missing torn; do
	for WHAT in main:a main:sub/b 'main^{tree}' main; do
		pair $GRAPH $WHO; hurt $HOW "$(id "$WHAT")"
		SRUN main; healed "$HOW in the store: $WHAT ($WHO target, graph: $GRAPH)" main
		[ "$HOW" = torn ] && [ "$WHO$WHAT" != existingmain:sub/b ] && sound
	done
	# A tag, and the commit only that tag leads to.
	for WHAT in side 'side^{commit}'; do
		pair $GRAPH $WHO; hurt $HOW "$(id "$WHAT")"
		SRUN side; healed "$HOW in the store: $WHAT ($WHO target, graph: $GRAPH)" side
		[ "$HOW" = torn ] && sound
	done
	# By id, a commit no ref names: the fetch does not miss it.
	pair $GRAPH $WHO; hurt $HOW "$(id main~1)"
	SRUN "$(id main~1)"; healed "$HOW in the store: the commit of a full id ($WHO target, graph: $GRAPH)" main~1
	sound
done; done; done
# A fetch of some size keeps its pack, and dies on the torn object in its way.
printf '[fetch]\n\tunpackLimit = 1\n' > "$T/packconfig"
for WHO in existing fresh; do for GRAPH in - graph; do for WHAT in main:a 'main^{tree}' main side 'side^{commit}'; do
	case $WHAT in side* ) NAME=side ;; * ) NAME=main ;; esac
	pair $GRAPH $WHO; hurt torn "$(id "$WHAT")"
	GIT_CONFIG_GLOBAL=$T/packconfig SRUN $NAME
	healed "torn in the store, fetched as a pack: $WHAT ($WHO target, graph: $GRAPH)" $NAME; sound
done; done; done
WHO=existing
pair graph $WHO; hurt torn "$(id main~1)"
SRUN "$(id main~1 | cut -c1-10)";             healed "torn in the store: the commit of a short id" main~1

# A git that gives up on the torn object while it fetches into the checkout,
# which then has no ref to ask the store about.
pair - $WHO; hurt torn "$(id main:a)"
shim git <<-EOF
	case "\$PWD \$*" in */srcX" "*" fetch "* ) [ -z "\$(find '$W/refX.git/objects' -type f -empty)" ] || exit 128 ;; esac
EOF
GIT_FETCH_RETRIES=1 SHIMMED "$W" --repo "$S" --ref-dir refX.git --target-dir srcX --target-ref main
healed "a fetch into the checkout that dies on the store's object" main; sound; unshim

# An id that nothing on origin leads to is a wrong request.
pair - $WHO; touch "$W/srcX/.git/marker"
for ID in 1234567890123456789012345678901234567890 "$(id main:a)" "$(id 'main^{tree}')"; do
	BEFORE=$(state "$W/srcX"); STORE=$(ls -di "$W/refX.git")
	SRUN "$ID" --clean
	refused "an id that is no commit of origin's costs no file" "$W/srcX" "$BEFORE"
	[ -e "$W/srcX/.git/marker" ] && [ "$STORE" = "$(ls -di "$W/refX.git")" ] && ok "  no .git and no store" || bad "  no .git and no store"
done

# One new store in a run, whatever happens to it.
pair - $WHO; printf '[' > "$W/refX.git/config"; rm -f "$T/swaps"
F=objects/$(id main:a | sed 's|^..|&/|')
shim mv <<-EOF
	case "\$1" in */new) '$(command -v mv)' "\$@" && echo x >> "$T/swaps"
		cd "\$2" && for P in objects/pack/*.pack; do [ -f "\$P" ] && mv "\$P" . && git unpack-objects -q < "\${P##*/}"; done
		chmod u+w $F; : > $F; exit 0 ;; esac
EOF
GIT_FETCH_RETRIES=1 SHIMMED "$W" --repo "$S" --ref-dir refX.git --target-dir srcX --target-ref main
[ "$RC" != 0 ] && ok "a store damaged again after a new clone stops the run" || bad "a store damaged again after a new clone stops the run"
is  "  after one clone" 1 "$(wc -l < "$T/swaps" | tr -d ' ')"
is  "  and the checkout is not emptied" KEEPME "$(cat "$W/srcX/untracked" 2>/dev/null)"
unshim; SRUN main;                            healed "  the next run repairs both" main

# --- a repair works on data it has, for the commit it began with ----------
# The filter fails every checkout, and does something to the origin first. It
# stands for any failure on this machine between two fetches.
printf 'a filter=jam\n' > "$T/attributes"
printf '[core]\n\tattributesFile = %s\n[filter "jam"]\n\trequired = true\n\tsmudge = "%s"\n' "$T/attributes" "$T/jam" > "$T/jamconfig"
JAMMED() { printf '#!/bin/sh\n%s\nexit 1\n' "$1" > "$T/jam"; chmod +x "$T/jam"; shift; GIT_CONFIG_GLOBAL=$T/jamconfig SRUN main "$@"; }
kept_files() {
	[ "$RC" != 0 ] && ok "$1 stops the run" || bad "$1 stops the run (rc=$RC)"
	is  "  and the untracked file is still there" KEEPME "$(cat "$W/srcX/untracked" 2>/dev/null)"
}
MAIN=$(id main)
pair - existing; JAMMED "[ ! -d '$S' ] || mv '$S' '$S.away'"
kept_files "an origin that goes away between the attempts"; mv "$S.away" "$S"
pair - existing; JAMMED "git --git-dir='$S' update-ref refs/heads/main refs/heads/old"
kept_files "a ref that moves between the attempts"; git -C "$S" update-ref refs/heads/main "$MAIN"
pair - existing; JAMMED "git --git-dir='$S' update-ref -d refs/heads/main"
kept_files "a ref that is deleted between the attempts"; git -C "$S" update-ref refs/heads/main "$MAIN"
pair - existing; JAMMED "git --git-dir='$S' update-ref -d refs/heads/main; git --git-dir='$S' update-ref refs/tags/main refs/heads/old"
kept_files "a branch that gives way to a tag of its name"; git -C "$S" update-ref refs/heads/main "$MAIN"; git -C "$S" update-ref -d refs/tags/main
# The third attempt, after the swap: the ref moves while the store is cloned.
pair - existing; hurt torn "$(id main:a)"
shim mv <<-EOF
	case "\$1" in */new) git --git-dir="$S" update-ref refs/heads/main refs/heads/old ;; esac
EOF
GIT_FETCH_RETRIES=1 SHIMMED "$W" --repo "$S" --ref-dir refX.git --target-dir srcX --target-ref main
kept_files "a ref that moves during the swap"; git -C "$S" update-ref refs/heads/main "$MAIN"
# The same for a commit that did not read before the swap.
pair graph existing; hurt torn "$(id 'side^{commit}')"; SIDE=$(id side)
shim mv <<-EOF
	case "\$1" in */new) git --git-dir="$S" update-ref refs/tags/side refs/heads/old ;; esac
EOF
GIT_FETCH_RETRIES=1 SHIMMED "$W" --repo "$S" --ref-dir refX.git --target-dir srcX --target-ref side
kept_files "a tag that moves during the swap"; git -C "$S" update-ref refs/tags/side "$SIDE"
unshim
pair - existing; hurt torn "$(id main:a)"; BEFORE=$(snapshot "$W/refX.git")
shim mktemp <<-EOF
	'$(command -v mv)' "$S" "$S.away"
EOF
GIT_FETCH_RETRIES=1 SHIMMED "$W" --repo "$S" --ref-dir refX.git --target-dir srcX --target-ref main
kept_files "an origin that goes away before the swap"; mv "$S.away" "$S"
untouched "  the store is as it was" "$W/refX.git" "$BEFORE"
unshim
# With the origin in place the same failure costs the directory, and is cured.
pair - existing; rm -f "$T/count"
printf '#!/bin/sh\necho x >> "%s"\n[ "$(wc -l < "%s")" -gt 2 ] && exec cat\nexit 1\n' "$T/count" "$T/count" > "$T/jam"
GIT_CONFIG_GLOBAL=$T/jamconfig SRUN main;     WHO=fresh; healed "a failure on this machine that a new .git does not cure" main
[ -e "$W/srcX/untracked" ] && bad "  empties the directory" || ok "  empties the directory"
# A ref younger than the store's fetch: that the store lacks it is no damage.
pair - existing; rm -f "$T/count"; STORE=$(ls -di "$W/refX.git")
shim git <<-EOF
	case "\$PWD \$*" in */srcX" "*" fetch "* ) '$(command -v git)' --git-dir="$S" update-ref refs/heads/late refs/heads/main ;; esac
EOF
GIT_CONFIG_GLOBAL=$T/jamconfig GIT_FETCH_RETRIES=1 SHIMMED "$W" --repo "$S" --ref-dir refX.git --target-dir srcX --target-ref late
healed "a ref the store does not have yet" late
is  "  costs no store" "$STORE" "$(ls -di "$W/refX.git")"
unshim; git -C "$S" update-ref -d refs/heads/late

# Killed inside the removal of a .git: what is left must still be known as ours.
pair - existing; WHO=existing; echo broken > "$W/srcX/.git/index"
( cd "$W/srcX" && echo own | git hash-object -w --stdin >/dev/null )
# Whatever this call removes, the refs are what it does not get to.
shim rm <<-EOF
	for A in "\$@"; do
		case "\$A" in
			.git ) [ -e .git/HEAD ] || continue; '$(command -v rm)' -rf .git/config .git/objects ;;
			.git/refs ) ;;
			.git/* ) '$(command -v rm)' -rf "\$A" ;;
			* ) continue ;;
		esac
		DONE=1
	done
	[ "\$DONE" ] && kill -9 \$(cat "$T/pid") \$PPID && exit 1
EOF
SHIMMED "$W" --repo "$S" --ref-dir refX.git --target-dir srcX --target-ref main
[ "$RC" != 0 ] && ok "prep: a job killed while it removes a .git" || bad "prep: a job killed while it removes a .git"
unshim; SRUN main;                            healed "  the next run finishes the repair" main

# --- a sparse checkout ----------------------------------------------------
for CLEANARG in "" --clean; do
	pair - existing; git -C "$W/srcX" update-index -q --refresh; git -C "$W/srcX" sparse-checkout set --no-cone /a
	[ -e "$W/srcX/sub/b" ] && bad "prep: a tracked file is left out" || ok "prep: a tracked file is left out"
	[ "$CLEANARG" ] && WHO=fresh || WHO=existing
	SRUN main $CLEANARG;                  healed "a sparse checkout${CLEANARG:+ with $CLEANARG}" main
done
WHO=existing
pair - existing; git -C "$W/srcX" sparse-checkout set --no-cone /a; git -C "$W/srcX" sparse-checkout disable
[ -e "$W/srcX/.git/info/sparse-checkout" ] && ok "prep: the patterns stay" || bad "prep: the patterns stay"
touch "$W/srcX/.git/marker"
SRUN main;                                    healed "a sparse checkout that was switched off" main
[ -e "$W/srcX/.git/marker" ] && ok "  is not rebuilt" || bad "  is not rebuilt"
printf '[core]\n\tsparseCheckout = true\n' > "$T/sparseconfig"
for WHO in existing fresh; do
	pair - $WHO; [ $WHO = fresh ] || touch "$W/srcX/.git/marker"
	GIT_CONFIG_GLOBAL=$T/sparseconfig SRUN main; healed "sparseCheckout set for the whole machine, no patterns ($WHO target)" main
	[ $WHO = fresh ] || [ -e "$W/srcX/.git/marker" ] && ok "  rebuilds nothing" || bad "  rebuilds nothing"
	hasnt "  heals nothing" "$HEAL"
done

# --- caller mistakes are not damage --------------------------------------
git -C "$W/src" checkout -q -b local-work 2>/dev/null
echo wip > "$W/src/wip"; git -C "$W/src" add wip
git -C "$W/src" -c user.email=t@t -c user.name=t commit -qm wip
git -C "$W/src" checkout -q main
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir src --target-ref no-such-ref
rc_is "an unknown ref fails" 1
has "  and says why" "target ref does not exist"
hasnt "  without rebuilding anything" "$HEAL"
git -C "$W/src" show-ref --verify --quiet refs/heads/local-work \
    && ok "  leaving local branches alone" || bad "  leaving local branches alone"

echo KEEPME > "$W/src/untracked-probe"
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir src --target-ref no-such-ref --clean
rc_is "an unknown ref is refused before --clean runs" 1
is  "  so untracked content outruns it" KEEPME "$(cat "$W/src/untracked-probe" 2>/dev/null)"
rm -f "$W/src/untracked-probe"

RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-ref main
rc_is "--target-ref without --target-dir fails" 1
has "  before touching anything" "requires --target-dir"

# --- a branch deleted upstream must not fall back to the local one -------
( cd "$T/seed" && git checkout -qb gone && echo g > a && git commit -qam g &&
  git push -q "$T/origin.git" gone && git checkout -q main )
rm -rf "$W/srcG"
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcG --target-ref gone
rc_is "a branch that exists on the remote" 0
git -C "$T/seed" push -q "$T/origin.git" --delete gone
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcG --target-ref main
rc_is "prep: the deletion reaches the target" 0
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcG --target-ref gone
rc_is "a branch deleted from the remote fails" 1
has "  saying it does not exist" "target ref does not exist"
is  "  rather than building the stale local one" five "$(cat "$W/srcG/a")"
hasnt "  and heals nothing" "$HEAL"

# --- tags and commit ids -------------------------------------------------
( cd "$T/seed" && git tag -a -m annotated v1 && git push -q "$T/origin.git" refs/tags/v1 )
rm -rf "$W/srcT"
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcT --target-ref v1
rc_is "an annotated tag" 0
is  "  lands on the commit it points at" "$(git -C "$T/seed" rev-parse v1^{commit})" "$(git -C "$W/srcT" rev-parse HEAD)"

SHA_MAIN=$(git -C "$T/seed" rev-parse main)
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcT --target-ref "$SHA_MAIN"
rc_is "a commit id" 0
is  "  lands on that commit" "$SHA_MAIN" "$(git -C "$W/srcT" rev-parse HEAD)"

TAG_ID=$(git -C "$T/seed" rev-parse v1)
UPPER=$(echo "$SHA_MAIN" | tr a-f A-F)
for ID in "$(echo "$SHA_MAIN" | cut -c1-12)" "$UPPER" "$(echo "$UPPER" | cut -c1-12)" "$TAG_ID" "$(echo "$TAG_ID" | cut -c1-12)"; do
	rm -rf "$W/srcT"
	RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcT --target-ref "$ID"
	rc_is "the id $ID" 0
	is  "  lands on that commit" "$SHA_MAIN" "$(git -C "$W/srcT" rev-parse HEAD)"
done

# --- names that lead to no commit ----------------------------------------
( cd "$T/seed" && git tag blobtag main:a && git tag treetag 'main^{tree}' && git tag -a -m annotated blobtag2 main:a &&
  git push -q "$T/origin.git" refs/tags/blobtag refs/tags/treetag refs/tags/blobtag2 )
echo KEEPME > "$W/srcT/untracked-probe"; git -C "$W/srcT" branch local-work
BEFORE=$(state "$W/srcT")
for NAME in blobtag treetag blobtag2; do
	RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcT --target-ref "$NAME" --clean
	refused "a tag on something that is no commit ($NAME) is refused, and nothing is touched" "$W/srcT" "$BEFORE"
done

# The store has the tag and the checkout holds a torn copy: damage, not a
# wrong request.
OBJ=$W/srcT/.git/objects/$(echo "$TAG_ID" | sed 's|^..|&/|')
mkdir -p "$(dirname "$OBJ")"; echo torn > "$OBJ"
git -C "$W/srcT" cat-file -t "$TAG_ID" >/dev/null 2>&1 && bad "prep: the tag does not read" || ok "prep: the tag does not read"
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcT --target-ref v1
rc_is "a tag whose object is torn in the checkout" 0
holds "$W/srcT" v1 && ok "  is repaired" || bad "  is repaired"

# An all-hex name reads as a short id, and a local branch of that name
# answers for it.
( cd "$T/seed" && git checkout -qb cafe && echo c > a && git commit -qam c &&
  git push -q "$T/origin.git" cafe && git checkout -q main )
rm -rf "$W/srcH"
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcH --target-ref cafe
rc_is "a branch with an all-hex name" 0
is  "  is that branch" c "$(cat "$W/srcH/a")"
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcH --target-ref main
rc_is "prep: and back to main" 0
git -C "$T/seed" push -q "$T/origin.git" --delete cafe
BEFORE=$(state "$W/srcH")
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcH --target-ref cafe
refused "the same branch deleted from the remote is refused" "$W/srcH" "$BEFORE"

# --- a tag deleted upstream ----------------------------------------------
( cd "$T/seed" && git tag doomed && git push -q "$T/origin.git" refs/tags/doomed )
rm -rf "$W/srcTD"
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcTD --target-ref doomed
rc_is "a tag that exists on the remote" 0
git -C "$T/seed" push -q "$T/origin.git" --delete refs/tags/doomed
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcTD --target-ref main
rc_is "prep: the deletion reaches the target" 0
git -C "$W/srcTD" show-ref --verify --quiet refs/tags/doomed \
    && bad "  the stale tag is pruned" || ok "  the stale tag is pruned"
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcTD --target-ref doomed
rc_is "a tag deleted from the remote fails" 1
has "  saying it does not exist" "target ref does not exist"
hasnt "  and heals nothing" "$HEAL"
is  "  the checkout is left as it was" five "$(cat "$W/srcTD/a")"

# --- refs by type: what the action passes for the event ------------------
# The shell block is cut out of action.yml and run the way the runner runs it.
awk 'on { sub(/^        /, ""); print } /^ *run: [|]/ { on = 1 }' "$(dirname "$SCRIPT")/action.yml" > "$T/action.sh"
git clone -q --bare "$T/origin.git" "$T/events.git"
printf '[url "%s"]\n\tinsteadOf = https://github.com/owner/events.git\n' "$(abspath "$T/events.git")" > "$T/eventconfig"
# EVENT <GITHUB_REF> <github.ref_name> [the ref input]
EVENT() {
	OUT=$(cd "$W" && INPUT_REPOSITORY='' INPUT_COMMON_PATH=refV.git INPUT_PATH=srcV INPUT_REF="${3:-}" INPUT_CLEAN=true \
		DEFAULT_REF="$2" GITHUB_REF="$1" GITHUB_REPOSITORY=owner/events GITHUB_TOKEN='' \
		ACTION_PATH="$(dirname "$SCRIPT")" GIT_CONFIG_GLOBAL="$T/eventconfig" \
		bash --noprofile --norc -eo pipefail "$T/action.sh" 2>&1); RC=$?
}
NAMED() { RUN "$W" --repo "$T/events.git" --ref-dir refV2.git --target-dir srcV2 --target-ref "$1"; }
# publish <content of 'a'> <ref>...: a commit of its own on the server
publish() {
	( cd "$T/seed" && git checkout -q --detach main && echo "$1" > a && git commit -qam "$1"
	  shift; for R in "$@"; do git push -qf "$T/events.git" "HEAD:$R"; done; git checkout -q main )
}
unpublish() { git -C "$T/seed" push -q "$T/events.git" --delete "$@"; }
publish main refs/heads/main
publish tag-main refs/tags/main
publish topic refs/heads/topic
publish tag-topic refs/tags/topic
publish pull refs/pull/42/merge
publish pull-head refs/pull/42/head
publish tag-pull refs/tags/pull/42/merge refs/tags/pull/42/head refs/tags/pull/next/merge

EVENT refs/heads/main main;                   rc_is "a branch event" 0
is  "  gives the branch, not the tag of its name" main "$(cat "$W/srcV/a")"
is  "  under its short name" refs/heads/main "$(git -C "$W/srcV" symbolic-ref HEAD)"
is  "  set up to push" "origin refs/heads/main" \
    "$(git -C "$W/srcV" config branch.main.remote) $(git -C "$W/srcV" config branch.main.merge)"
EVENT refs/pull/42/merge 42/merge;            rc_is "a pull request event" 0
is  "  gives the merge commit, not the tag of its name" pull "$(cat "$W/srcV/a")"
is  "  under its short name" refs/heads/pull/42/merge "$(git -C "$W/srcV" symbolic-ref HEAD)"
EVENT refs/other/x main;                      rc_is "an event whose ref has no known type" 0
is  "  gives the default ref" main "$(cat "$W/srcV/a")"
EVENT refs/heads/topic topic main;            rc_is "a ref input" 0
is  "  goes before the event, and a plain name is a branch first" main "$(cat "$W/srcV/a")"
EVENT refs/tags/main main;                    rc_is "a tag event with a branch of the same name" 0
is  "  gives the tag" tag-main "$(cat "$W/srcV/a")"

EVENT refs/heads/topic topic;                 rc_is "prep: a branch event" 0
unpublish refs/heads/topic
BEFORE=$(state "$W/srcV")
EVENT refs/heads/topic topic
refused "a branch event after the branch is gone does not take the tag" "$W/srcV" "$BEFORE"

NAMED refs/heads/main;                        rc_is "a full branch ref by name" 0
is  "  gives the branch" main "$(cat "$W/srcV2/a")"
is  "  under its short name" refs/heads/main "$(git -C "$W/srcV2" symbolic-ref HEAD)"
NAMED refs/tags/main;                         rc_is "a full tag ref by name" 0
is  "  gives the tag" tag-main "$(cat "$W/srcV2/a")"
NAMED refs/pull/42/head;                      rc_is "a full pull ref by name" 0
is  "  gives the pull request" pull-head "$(cat "$W/srcV2/a")"
NAMED pull/42/merge;                          rc_is "a plain pull ref" 0
is  "  gives the pull request too" pull "$(cat "$W/srcV2/a")"
NAMED pull/next/merge;                        rc_is "a tag that only resembles a pull ref" 0
is  "  is a plain name" tag-pull "$(cat "$W/srcV2/a")"
BEFORE=$(state "$W/srcV2")
for NAME in refs/heads/v1 "refs/heads/$SHA_MAIN" "refs/tags/$SHA_MAIN" refs/pull/7/merge refs/pull/42/other refs/remotes/origin/main refs/main; do
	NAMED "$NAME"
	refused "$NAME is that ref or nothing" "$W/srcV2" "$BEFORE"
done

unpublish refs/pull/42/merge refs/pull/42/head
for NAME in pull/42/merge pull/42/head; do
	NAMED "$NAME"
	refused "$NAME without its pull ref does not take the tag" "$W/srcV2" "$BEFORE"
done
BEFORE=$(state "$W/srcV")
EVENT refs/pull/42/merge 42/merge
refused "nor does the event of that pull request" "$W/srcV" "$BEFORE"

# --- a branch on the server named like a pull ref ------------------------
# Both are fetched to origin/pull/42/merge, so that name alone does not say
# which of the two is there.
publish branch-pull refs/heads/pull/42/merge
BEFORE=$(state "$W/srcV")
EVENT refs/pull/42/merge 42/merge
refused "a pull request event does not take a branch of its name" "$W/srcV" "$BEFORE"
BEFORE=$(state "$W/srcV2")
NAMED pull/42/merge
refused "nor does the plain name" "$W/srcV2" "$BEFORE"
NAMED refs/heads/pull/42/merge;               rc_is "the branch by its full ref" 0
is  "  is that branch" branch-pull "$(cat "$W/srcV2/a")"
NAMED main;                                   rc_is "another branch beside it" 0
is  "  is not affected" main "$(cat "$W/srcV2/a")"

unpublish refs/heads/pull/42/merge
publish pull-back refs/pull/42/merge
BEFORE=$(state "$W/srcV2")
NAMED refs/heads/pull/42/merge
refused "the full branch ref does not take the pull request" "$W/srcV2" "$BEFORE"
NAMED pull/42/merge;                          rc_is "the pull request once the branch is gone" 0
is  "  is the pull request" pull-back "$(cat "$W/srcV2/a")"
EVENT refs/pull/42/merge 42/merge;            rc_is "  and so is its event" 0
is  "  with the same files" pull-back "$(cat "$W/srcV/a")"

# --- a wrong repository is a caller mistake, never repaired -------------
git -c init.defaultBranch=main init -q --bare "$T/other.git"
( cd "$T/seed" && git push -q "$T/other.git" main )
RUN "$W" --repo "$T/other.git" --ref-dir ref.git
rc_is "a store belonging to another repository is refused" 1
has "  and says so" "belongs to"
is_path "  keeping its origin" "$T/origin.git" "$(git -C "$W/ref.git" config --get remote.origin.url)"

rm -rf "$W/refO.git"
RUN "$W" --repo "$T/other.git" --ref-dir refO.git --target-dir src --target-ref main
rc_is "a target belonging to another repository is refused" 1
has "  and says so" "belongs to"
is_path "  keeping its origin" "$T/origin.git" "$(git -C "$W/src" config --get remote.origin.url)"
is  "  and its content" five "$(cat "$W/src/a")"

# --- a directory that was never a store ---------------------------------
mkdir -p "$W/data"; echo PRECIOUS > "$W/data/artifact.bin"
RUN "$W" --repo "$T/origin.git" --ref-dir data
rc_is "a data directory passed as the store" 1
has "  and says what it is not" "not a repository store"
is  "  its content survives" PRECIOUS "$(cat "$W/data/artifact.bin" 2>/dev/null)"

rm -rf "$W/wt"; git -c init.defaultBranch=main init -q "$W/wt"
RUN "$W" --repo "$T/origin.git" --ref-dir wt
rc_is "a work tree passed as the store is refused too" 1

rm -rf "$W/refR"; mkdir -p "$W/refR/refs"
RUN "$W" --repo "$T/origin.git" --ref-dir refR
rc_is "half a store is repaired rather than refused" 0
[ -d "$W/refR/objects" ] && ok "  and gets its objects" || bad "  and gets its objects"

# --- paths this script refuses to work on -------------------------------
for ROOT in / // //srv/share; do
    RUN "$W" --repo "$T/origin.git" --ref-dir "$ROOT"
    rc_is "the store may not be '$ROOT'" 1
    has "  and says why" "unsafe repository directory"
    RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir "$ROOT" --target-ref main
    rc_is "the target may not be '$ROOT'" 1
done

mkdir -p "$T/base/keep"; echo PRECIOUS > "$T/base/keep/artifact.bin"
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir "$T/base/keep/new/.." --target-ref main --clean
rc_is "a new path with '..' is refused" 1
is  "  the dir it would have landed on is untouched" PRECIOUS "$(cat "$T/base/keep/artifact.bin" 2>/dev/null)"
[ -d "$T/base/keep/.git" ] && bad "  and was not initialized" || ok "  and was not initialized"

mkdir -p "$T/base2/keep"; echo PRECIOUS > "$T/base2/keep/artifact.bin"
RUN "$W" --repo "$T/origin.git" --ref-dir "$T/base2/keep/new/.."
rc_is "the same for the store" 1
is  "  its neighbour is untouched too" PRECIOUS "$(cat "$T/base2/keep/artifact.bin" 2>/dev/null)"

RUN "$W" --repo "$T/origin.git" --ref-dir same --target-dir same --target-ref main
rc_is "one dir for both is refused" 1
RUN "$W" --repo "$T/origin.git" --ref-dir nest --target-dir nest/inside --target-ref main
rc_is "a target inside the store is refused" 1
RUN "$W" --repo "$T/origin.git" --ref-dir nest2/ref.git --target-dir nest2 --target-ref main
rc_is "a store inside the target is refused" 1

if [ "$HAVE_SYMLINK" ]; then
	ln -s "$W/ref.git" "$W/alias"
	BEFORE=$(snapshot "$W/ref.git")
	RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir alias/inside --target-ref main --clean
	[ "$RC" != 0 ] && ok "a target inside the store by way of a symlink is refused" || bad "a target inside the store by way of a symlink is refused"
	untouched "  and the store is as it was" "$W/ref.git" "$BEFORE"
	rm -rf "$W/alias" "$W/ref.git/inside"
else
	skip "a target inside the store by way of a symlink (no symlinks here)"
fi

# --- a checkout whose config names another work tree ---------------------
mkdir -p "$W/elsewhere"; echo PRECIOUS > "$W/elsewhere/a"
BEFORE=$(snapshot "$W/elsewhere")
for CLEANARG in "" --clean; do
	git -C "$W/src" config core.worktree "$(abspath "$W/elsewhere")"
	echo LOCAL-EDIT > "$W/src/a"
	RUN "$W" "${ARGS[@]}" $CLEANARG;      rc_is "a core.worktree that names another directory${CLEANARG:+, with $CLEANARG}" 0
	untouched "  leaves that directory alone" "$W/elsewhere" "$BEFORE"
	holds "$W/src" main && ok "  and checks out here" || bad "  and checks out here"
	git -C "$W/src" config --unset-all core.worktree
done

# The same by way of a config of its own for this work tree.
git -C "$W/src" config extensions.worktreeConfig true
git -C "$W/src" config --worktree core.worktree "$(abspath "$W/elsewhere")"
echo LOCAL-EDIT > "$W/src/a"
RUN "$W" "${ARGS[@]}" --clean;                rc_is "a core.worktree in config.worktree" 0
untouched "  leaves that directory alone" "$W/elsewhere" "$BEFORE"
holds "$W/src" main && ok "  and checks out here" || bad "  and checks out here"
rm -f "$W/src/.git/config.worktree"; git -C "$W/src" config --unset extensions.worktreeConfig

# --- paths with spaces, twice -------------------------------------------
SP="$T/ws two"; mkdir -p "$SP"
SARGS=(--repo "$T/origin.git" --ref-dir "ref cache.git" --target-dir "src dir" --target-ref main)
RUN "$SP" "${SARGS[@]}";                      rc_is "a path with a space, first run" 0
RUN "$SP" "${SARGS[@]}";                      rc_is "a path with a space, second run" 0
is  "  checks out the ref" five "$(cat "$SP/src dir/a")"

# --- a repository around ours -------------------------------------------
# Where git cannot read a HEAD it takes the directory for no repository, and
# goes up to the next one.
for OUTER in other same; do
	git clone -q "$T/origin.git" "$W/$OUTER"
	[ "$OUTER" = other ] && git -C "$W/other" config remote.origin.url https://example.invalid/outer.git
	git -C "$W/$OUTER" tag mytag; echo EDITED > "$W/$OUTER/a"
	OARGS=(--repo "$T/origin.git" --ref-dir "$OUTER/in/ref.git")
	BEFORE=$(snapshot "$W/$OUTER" in)
	RUN "$W" "${OARGS[@]}" --target-dir "$OUTER/in/src" --target-ref main
	rc_is "prep: a store and a checkout inside a repository of the $OUTER url" 0
	untouched "  leave it alone" "$W/$OUTER" "$BEFORE" in
	: > "$W/$OUTER/in/ref.git/HEAD"
	advance "outer-$OUTER"
	RUN "$W" "${OARGS[@]}";               rc_is "the store with an empty HEAD" 0
	untouched "  leaves the one above alone" "$W/$OUTER" "$BEFORE" in
	is  "  and is updated itself" "$(git -C "$T/origin.git" rev-parse main)" \
	    "$(git --git-dir="$W/$OUTER/in/ref.git" rev-parse refs/remotes/origin/main 2>&1)"
	BEFORE=$(snapshot "$W/$OUTER" in)
	for CLEANARG in "" --clean; do
		: > "$W/$OUTER/in/src/.git/HEAD"
		advance "outer-$OUTER$CLEANARG"
		RUN "$W" "${OARGS[@]}" --target-dir "$OUTER/in/src" --target-ref main $CLEANARG
		rc_is "the checkout with an empty HEAD${CLEANARG:+, with $CLEANARG}" 0
		untouched "  leaves the one above alone" "$W/$OUTER" "$BEFORE" in
		holds "$W/$OUTER/in/src" main && ok "  and is updated itself" || bad "  and is updated itself"
	done
done

# --- whose directory is it: asked before the first write ----------------
FOREIGN=https://example.invalid/theirs.git
Y=$W/yard; mkdir -p "$Y"
ours() { snapshot "$W/ref.git"; snapshot "$W/src"; }
# turned_away <name> <args>...: the run fails, and neither the yard, where the
# directories of others are, nor our own store and checkout have changed.
turned_away() {
	local name=$1 theirs mine; shift
	advance "$name"
	theirs=$(snapshot "$Y"); mine=$(ours)
	RUN "$W" --repo "$T/origin.git" "$@"
	[ "$RC" != 0 ] && [ "$theirs" = "$(snapshot "$Y")" ] && [ "$mine" = "$(ours)" ] \
	    && ok "$name is refused, and nothing is written" || bad "$name is refused, and nothing is written (rc=$RC)"
}
AS_STORE=(--target-dir src --target-ref main --clean --ref-dir)
AS_TARGET=(--ref-dir ref.git --target-ref main --clean --target-dir)
updated() { [ "$RC" = 0 ] && holds "$2" main && ok "$1" || bad "$1 (rc=$RC, or not the files of main)"; }

# By url, also where git cannot parse the config.
git clone -q --bare "$T/origin.git" "$Y/bare"; git -C "$Y/bare" config remote.origin.url "$FOREIGN"
git clone -q "$T/origin.git" "$Y/tree"; git -C "$Y/tree" config remote.origin.url "$FOREIGN"
echo EDITED > "$Y/tree/a"
turned_away "a store of another url" "${AS_STORE[@]}" yard/bare
turned_away "a checkout of another url" "${AS_TARGET[@]}" yard/tree
printf '[remote "origin"]\n\turl = %s\n[\n' "$FOREIGN" | tee "$Y/bare/config" > "$Y/tree/.git/config"
turned_away "a store of another url with a torn config" "${AS_STORE[@]}" yard/bare
turned_away "a checkout of another url with a torn config" "${AS_TARGET[@]}" yard/tree
RUN "$W" --repo "$T/origin.git" --ref-dir refQ.git --target-dir yard/tree --target-ref main
is  "  and no store is made for it" "" "$(ls -A "$W/refQ.git" 2>/dev/null)"
rm -rf "$Y"/*

# A config that names nobody, or us, is damage.
RUN "$W" --repo "$T/origin.git" --ref-dir refQ.git --target-dir srcQ --target-ref main
rc_is "prep: a pair of ours" 0
for TEXT in "" "[" "[remote \"origin\"]\n\turl = $T/origin.git\n["; do
	advance "torn-$(printf '%s' "$TEXT" | wc -c | tr -d ' ')"
	printf "$TEXT" > "$W/refQ.git/config"; printf "$TEXT" > "$W/srcQ/.git/config"
	RUN "$W" --repo "$T/origin.git" --ref-dir refQ.git --target-dir srcQ --target-ref main
	updated "our own pair with $(printf '%s' "$TEXT" | wc -c | tr -d ' ') bytes of config is repaired" "$W/srcQ"
done

# Metadata that is a symlink: git writes through it.
if [ "$HAVE_SYMLINK" ]; then
	git clone -q "$T/origin.git" "$Y/donor"; git -C "$Y/donor" pack-refs --all
	git -C "$Y/donor" tag mytag; git -C "$Y/donor" branch mine
	cp -R "$W/refQ.git" "$Y/ref.git"; cp -R "$W/srcQ" "$Y/src"
	for F in config index packed-refs refs logs refs/heads refs/remotes logs/refs; do
		for DIR in ref.git src/.git; do
			[ -e "$Y/$DIR/$F" ] && mv "$Y/$DIR/$F" "$Y/aside"
			mkdir -p "$(dirname "$Y/$DIR/$F")"; ln -s "$Y/donor/.git/$F" "$Y/$DIR/$F"
			case $DIR in
				ref.git) turned_away "a store whose $F is a symlink" "${AS_STORE[@]}" yard/ref.git ;;
				*) turned_away "a checkout whose $F is a symlink" "${AS_TARGET[@]}" yard/src ;;
			esac
			rm "$Y/$DIR/$F"; [ -e "$Y/aside" ] && mv "$Y/aside" "$Y/$DIR/$F"
		done
	done
	mv "$W/refQ.git/objects" "$W/objectsQ"; ln -s "$W/objectsQ" "$W/refQ.git/objects"
	advance objects-moved
	RUN "$W" --repo "$T/origin.git" --ref-dir refQ.git --target-dir srcQ --target-ref main
	updated "a store whose objects were moved to another disk works" "$W/srcQ"
	[ -L "$W/refQ.git/objects" ] && ok "  and keeps them there" || bad "  and keeps them there"
	rm -rf "$Y"/*
else
	skip "metadata that is a symlink (no symlinks here)"
fi

# What was never our store.
mkdir -p "$Y/data/objects"; echo PRECIOUS > "$Y/data/objects/x"; echo PRECIOUS > "$Y/data/y"
turned_away "a data directory with a folder called objects" "${AS_STORE[@]}" yard/data
rm "$Y/data/y"
turned_away "a directory with nothing but a folder called objects" "${AS_STORE[@]}" yard/data
mkdir -p "$W/refS.git/objects"; echo 'ref: refs/heads/main' > "$W/refS.git/HEAD"
RUN "$W" --repo "$T/origin.git" --ref-dir refS.git --target-dir srcS --target-ref main
updated "a store that lost its refs and its config is repaired" "$W/srcS"
git clone -q --bare "$T/origin.git" "$Y/bare"; git -C "$Y/bare" config --remove-section remote.origin
git -C "$Y/bare" pack-refs --all
turned_away "a store with packed branches and no url" "${AS_STORE[@]}" yard/bare
git -C "$Y/bare" pack-refs --all; rm "$Y/bare/packed-refs"
git -C "$Y/bare" update-ref refs/heads/own "$SHA_MAIN"
turned_away "a store with loose branches and no url" "${AS_STORE[@]}" yard/bare
git clone -q "$T/origin.git" "$Y/tree"
turned_away "the git dir of a checkout as the store" "${AS_STORE[@]}" yard/tree/.git

# What was never our checkout.
turned_away "a bare repository as the checkout" "${AS_TARGET[@]}" yard/bare
git -C "$Y/tree" worktree add -q -b linked "$Y/linked"; echo EDITED > "$Y/linked/a"
turned_away "a linked worktree, even of our url" "${AS_TARGET[@]}" yard/linked
mkdir -p "$Y/tree/.git/modules"
git clone -q --separate-git-dir "$Y/tree/.git/modules/module" "$T/origin.git" "$Y/tree/module"
git config --file "$Y/tree/.git/modules/module/config" core.worktree ../../../module
echo 'gitdir: ../.git/modules/module' > "$Y/tree/module/.git"; echo EDITED > "$Y/tree/module/a"
turned_away "a submodule" "${AS_TARGET[@]}" yard/tree/module
git clone -q --separate-git-dir "$Y/apart" "$T/origin.git" "$Y/apart-src"; git -C "$Y/apart-src" config remote.origin.url "$FOREIGN"
turned_away "a .git file that leads to another url" "${AS_TARGET[@]}" yard/apart-src
if [ "$HAVE_SYMLINK" ]; then
	rm "$Y/apart-src/.git"; ln -s "$Y/apart" "$Y/apart-src/.git"
	turned_away "a .git symlink that leads to another url" "${AS_TARGET[@]}" yard/apart-src
fi
git init -q "$Y/own"; echo own > "$Y/own/work"; git -C "$Y/own" add work
turned_away "a checkout with staged work and no origin" "${AS_TARGET[@]}" yard/own
git -C "$Y/own" -c user.email=t@t -c user.name=t commit -qm own; git -C "$Y/own" remote add upstream "$FOREIGN"
turned_away "a checkout with its own commit and no origin" "${AS_TARGET[@]}" yard/own

git clone -q -s "$Y/tree" "$Y/borrower"; git -C "$Y/borrower" config --remove-section remote.origin
turned_away "a checkout with branches of its own, on the objects of another" "${AS_TARGET[@]}" yard/borrower

mkdir -p "$W/srcS2"; echo "gitdir: $W/nowhere" > "$W/srcS2/.git"
RUN "$W" --repo "$T/origin.git" --ref-dir refS.git --target-dir srcS2 --target-ref main
updated "a .git file that leads nowhere is repaired" "$W/srcS2"
git -C "$W/srcS2" config --remove-section remote.origin
echo "$W/../$(basename "$W")/refS.git/objects" > "$W/srcS2/.git/objects/info/alternates"
RUN "$W" --repo "$T/origin.git" --ref-dir refS.git --target-dir srcS2 --target-ref main
updated "a checkout without a url that borrows from our store is repaired" "$W/srcS2"
rm -rf "$W/srcS2/.git"; echo x > "$W/srcS2/untracked"
RUN "$W" --repo "$T/origin.git" --ref-dir refS.git --target-dir srcS2 --target-ref main --clean
updated "files without a .git are repaired with --clean as well" "$W/srcS2"
[ -e "$W/srcS2/untracked" ] && bad "  and cleaned" || ok "  and cleaned"

# Our checkout, and somebody's linked worktree on it.
git -C "$W/srcS2" worktree add -q -b linked "$Y/onours"; echo EDITED > "$Y/onours/a"
BEFORE=$(snapshot "$Y")
advance worktree
RUN "$W" --repo "$T/origin.git" --ref-dir refS.git --target-dir srcS2 --target-ref main
updated "a checkout with a linked worktree is updated" "$W/srcS2"
echo broken > "$W/srcS2/.git/index"
RUN "$W" --repo "$T/origin.git" --ref-dir refS.git --target-dir srcS2 --target-ref main
never_wrong "  and with a broken index as well it is never wrong" "$W/srcS2" main
untouched "  the worktree keeps its files" "$Y" "$BEFORE"
is  "  and its branch" "$(git -C "$W/srcS2" rev-parse linked 2>&1)" "$(git -C "$Y/onours" rev-parse HEAD 2>&1)"
rm -rf "$Y/onours"
RUN "$W" --repo "$T/origin.git" --ref-dir refS.git --target-dir srcS2 --target-ref main
updated "  once the worktree is gone the checkout is repaired" "$W/srcS2"

# --- a refspec left behind by hand must not steer the fetch -------------
# A negative refspec survives an --add and quietly stops the branch from being
# updated: origin/main stays where it was, HEAD matches it, and the run reports
# success over an older commit.
git -C "$W/src" config --add remote.origin.fetch '^refs/heads/main'
advance six
RUN "$W" "${ARGS[@]}";                        rc_is "a negative refspec in the target" 0
is  "  does not keep the checkout behind" six "$(cat "$W/src/a")"
is  "  and the refspecs are ours again" 3 "$(git -C "$W/src" config --get-all remote.origin.fetch | wc -l | tr -d ' ')"

git -C "$W/ref.git" config --add remote.origin.fetch '^refs/heads/main'
advance seven
RUN "$W" "${ARGS[@]}";                        rc_is "a negative refspec in the store" 0
is  "  does not hold the store back either" seven "$(cat "$W/src/a")"
is  "  with our refspecs restored there too" 3 "$(git -C "$W/ref.git" config --get-all remote.origin.fetch | wc -l | tr -d ' ')"

# --- the fetch itself says where from and what --------------------------
# A bare 'git fetch' asks the remote of the current branch, and an included
# file adds refspecs that no rewrite of the config takes out.
git clone -q --bare "$T/origin.git" "$T/backup.git"
printf '[remote "origin"]\n\tfetch = ^refs/heads/main\n' > "$T/include"
for REPO in src ref.git; do
	git -C "$W/$REPO" remote add backup "$T/backup.git"
	git -C "$W/$REPO" config "branch.$(git -C "$W/$REPO" symbolic-ref --short HEAD).remote" backup
	advance "backup-$REPO"
	RUN "$W" "${ARGS[@]}";                rc_is "a current branch that follows another remote, in $REPO" 0
	is  "  does not keep the checkout behind" "backup-$REPO" "$(cat "$W/src/a")"
	is  "  nor the store" "$(git -C "$T/origin.git" rev-parse main)" "$(git -C "$W/ref.git" rev-parse refs/remotes/origin/main)"
	git -C "$W/$REPO" remote remove backup

	git -C "$W/$REPO" config include.path "$T/include"
	advance "include-$REPO"
	RUN "$W" "${ARGS[@]}";                rc_is "a refspec from an included file, in $REPO" 0
	is  "  does not keep the checkout behind" "include-$REPO" "$(cat "$W/src/a")"
	is  "  nor the store" "$(git -C "$T/origin.git" rev-parse main)" "$(git -C "$W/ref.git" rev-parse refs/remotes/origin/main)"
	git -C "$W/$REPO" config --unset include.path
done

# --- the alternates file is this script's to write -----------------------
rm -rf "$W/srcA"
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcA --target-ref main
rc_is "prep: a target borrowing from the store" 0
rm "$W/srcA/.git/objects/info/alternates"
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcA --target-ref main
rc_is "a target that lost its alternates" 0
is_path "  borrows from the store again" "$W/ref.git/objects" "$(cat "$W/srcA/.git/objects/info/alternates" 2>/dev/null)"
is  "  without copying the objects into itself" 0 "$(own_objects "$W/srcA/.git/objects")"

printf '%s\n' "$W/refC.git/objects" > "$W/srcA/.git/objects/info/alternates"
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcA --target-ref main
rc_is "an alternates naming another store" 0
is_path "  is rewritten to the store that was asked for" "$W/ref.git/objects" "$(cat "$W/srcA/.git/objects/info/alternates" 2>/dev/null)"

# --- git runs in a known environment ------------------------------------
git clone -q "$T/origin.git" "$T/decoy"
echo '#' > "$T/decoy/.git/grafts"
BEFORE=$(snapshot "$T/decoy")
D=$T/decoy/.git
for VARS in "GIT_DIR=$D GIT_WORK_TREE=$T/decoy GIT_INDEX_FILE=$D/index" "GIT_INDEX_FILE=$D/index" "GIT_COMMON_DIR=$D" \
	"GIT_OBJECT_DIRECTORY=$D/objects" "GIT_ALTERNATE_OBJECT_DIRECTORIES=$D/objects" "GIT_NAMESPACE=x" "GIT_CONFIG=$D/config" \
	"GIT_SHALLOW_FILE=$D/shallow" "GIT_GRAFT_FILE=$D/grafts"; do
	NAME=${VARS%%=*}
	advance "$NAME"
	# shellcheck disable=SC2086 # one word for each variable
	OUT=$(cd "$W" && env $VARS "$SH" "$SCRIPT" "${ARGS[@]}" --clean 2>&1); RC=$?
	rc_is "an inherited $NAME" 0
	holds "$W/src" main && ok "  does not change the files" || bad "  does not change the files"
	is  "  nor what git reads there afterwards" "" "$(git -C "$W/src" status --porcelain 2>&1)"
	untouched "  nor the repository it names" "$T/decoy" "$BEFORE"
done

mkdir -p "$T/hooks"
for DIR in "$W/src/.git/hooks" "$T/hooks"; do
	printf '#!/bin/sh\necho WRONG > "%s/a"\n' "$W/src" > "$DIR/post-checkout"; chmod +x "$DIR/post-checkout"
	[ "$DIR" = "$T/hooks" ] && git -C "$W/src" config core.hooksPath "$DIR"
	advance "hook-$(basename "$(dirname "$DIR")")"
	RUN "$W" "${ARGS[@]}" --clean;        rc_is "a post-checkout hook in $(basename "$(dirname "$DIR")")" 0
	holds "$W/src" main && ok "  does not run" || bad "  does not run"
	rm "$DIR/post-checkout"
done
git -C "$W/src" config --unset core.hooksPath

git -C "$W/src" replace HEAD HEAD~1
RUN "$W" "${ARGS[@]}" --clean;                rc_is "a replacement for the wanted commit" 0
holds "$W/src" main && ok "  is not what gets checked out" || bad "  is not what gets checked out"
git -C "$W/src" replace -d "$(git -C "$W/src" rev-parse HEAD)" >/dev/null

# Same size, same mtime: only the ctime shows the edit, and windows has none.
if [ -z "${MSYSTEM:-}" ]; then
	git -C "$W/src" config core.trustctime false; git -C "$W/src" config core.checkStat minimal
	touch -t 200101010101 "$W/src/sub/b"; git -C "$W/src" update-index --refresh >/dev/null
	touch -r "$W/src/sub/b" "$T/mtime"; sleep 1
	echo STEADY > "$W/src/sub/b"; touch -r "$T/mtime" "$W/src/sub/b"
	RUN "$W" "${ARGS[@]}";                rc_is "an edit that relaxed stat settings hide" 0
	is  "  is undone" steady "$(cat "$W/src/sub/b")"
	git -C "$W/src" config --unset core.trustctime; git -C "$W/src" config --unset core.checkStat
else
	skip "an edit that relaxed stat settings hide (no ctime here)"
fi

# The other side of it: a build tool goes by mtime.
for CLEANARG in "" --clean; do
	touch -t 200101010101 "$W/src/sub/b"; git -C "$W/src" update-index --refresh >/dev/null
	touch -r "$W/src/sub/b" "$T/mtime"; touch -t 200201010101 "$W/src/.git/index"
	advance "mtime$CLEANARG"
	RUN "$W" "${ARGS[@]}" $CLEANARG;      rc_is "an update${CLEANARG:+ with $CLEANARG}" 0
	is  "  brings the changed file" "mtime$CLEANARG" "$(cat "$W/src/a")"
	[ "$W/src/sub/b" -nt "$T/mtime" ] || [ "$W/src/sub/b" -ot "$T/mtime" ] \
	    && bad "  and does not rewrite an unchanged one" || ok "  and does not rewrite an unchanged one"
done

# --- the token: kept where the next step needs it, nowhere else ---------
# The store and the target are fetched over https so the token applies, and
# the machine's own config sends that url at the local origin. Nothing here
# reaches the network.
printf '[url "%s"]\n\tinsteadOf = https://example.invalid/repo.git\n' "$T/origin.git" > "$T/gitconfig"
rm -rf "$W/refK.git" "$W/srcK"
git init -q --bare "$W/refK.git"
git config --file "$W/refK.git/config" http.extraHeader "Authorization: basic LEFTBEHIND"
OUT=$(cd "$W" && GIT_CONFIG_GLOBAL="$T/gitconfig" GITHUB_TOKEN=ghs_TOKENVALUE "$SH" "$SCRIPT" \
    --repo https://example.invalid/repo.git --ref-dir refK.git --target-dir srcK --target-ref main 2>&1); RC=$?
rc_is "a run with a token" 0
WANT_HDR="Authorization: basic $(printf '%s' 'x-access-token:ghs_TOKENVALUE' | base64 | tr -d '\n')"
is  "  leaves it in the target config, for the steps that push" "$WANT_HDR" \
    "$(git config --file "$W/srcK/.git/config" --get http.extraHeader)"
is  "  and nothing in the store, which every job shares" "" \
    "$(git config --file "$W/refK.git/config" --get http.extraHeader || true)"
hasnt "  with the token itself kept out of the output" TOKENVALUE

OUT=$(cd "$W" && GIT_CONFIG_GLOBAL="$T/gitconfig" "$SH" "$SCRIPT" \
    --repo https://example.invalid/repo.git --ref-dir refK.git --target-dir srcK --target-ref main 2>&1); RC=$?
rc_is "the next run, with no token at all" 0
is  "  takes the last one out of the target config" "" \
    "$(git config --file "$W/srcK/.git/config" --get http.extraHeader || true)"

# The store a repair clones needs the token too, and nothing around it does. The
# action always passes --debug, and a filter is a program git starts: neither
# may show the token. 'main' goes through every repair, the last one because
# checkout fails for as long as 'untracked' is there.
printf '[url "%s"]\n\tinsteadOf = https://example.invalid/small.git\n' "$S" > "$T/gitconfig"
printf '[core]\n\tattributesFile = %s/attributes\n[filter "see"]\n\tclean = cat\n\tsmudge = %s/see\n\trequired\n' \
    "$(abspath "$T")" "$T" >> "$T/gitconfig"
echo 'a filter=see' > "$T/attributes"
printf '#!/bin/sh\necho "[${GITHUB_TOKEN-}|${CHECKOUT_TOKEN-}]" >> "%s/seen"\ncat\n' "$T" > "$T/see"; chmod +x "$T/see"
# traced <times> <command>: how often the trace has it, at least.
traced() { [ "$(echo "$OUT" | grep -c "^+* $2")" -ge "$1" ] && ok "  the trace still has '$2'" || bad "  the trace still has '$2' (not $1 times)"; }
rm -rf "$W/refX.git" "$W/srcX" "$T/sent"
for REF in old main; do
	[ $REF = old ] || { hurt torn "$(id main:a)"; touch "$W/srcX/untracked"
		shim git <<-EOF
			case "\$PWD \$*" in
				*/new" "*" fetch "* ) echo "\${GIT_CONFIG_VALUE_0:-}" >> "$T/sent" ;;
				*/srcX" "*" checkout "* ) [ ! -e untracked ] || exit 1 ;;
			esac
		EOF
		shim mv <<-EOF
			echo "moved with \${GIT_CONFIG_VALUE_0:-nothing}" >> "$T/sent"
		EOF
	}
	GIT_CONFIG_GLOBAL=$T/gitconfig GITHUB_TOKEN=ghs_TOKENVALUE CHECKOUT_TOKEN=ghs_THEIRS GIT_FETCH_RETRIES=1 SHIMMED "$W" \
	    --repo https://example.invalid/small.git --ref-dir refX.git --target-dir srcX --target-ref $REF --debug
	WHO=fresh; healed "a run with a token for $REF" $REF
	hasnt "  its trace does not show the token" TOKENVALUE
	hasnt "  nor the header made from it" "${WANT_HDR##* }"
	if [ $REF = old ]; then STORES=1 TRIES=1; else STORES=2 TRIES=4; fi
	traced $STORES "git init --bare"
	traced $TRIES "git checkout --force"
	is "  a filter finds no token in its environment" "[|]" "$(sort -u "$T/seen" 2>/dev/null)"
done
unshim
[ -e "$W/srcX/untracked" ] && bad "prep: the last repair ran" || ok "prep: the last repair ran"
is  "  the new store is fetched with the token, and moved without" "$WANT_HDR|moved with nothing|moved with nothing" "$(paste -sd'|' "$T/sent")"
is  "  which is not in its config" "" "$(git config --file "$W/refX.git/config" --get http.extraHeader || true)"

# --- a checkout the next steps can push from ----------------------------
( cd "$T/seed" && git checkout -qb pushable && echo p > a && git commit -qam p &&
  git push -q "$T/origin.git" pushable && git checkout -q main )
rm -rf "$W/srcP"
RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcP --target-ref pushable
rc_is "a branch checkout" 0
is  "  sets the branch's remote" origin "$(git -C "$W/srcP" config branch.pushable.remote)"
is  "  and what it merges with" refs/heads/pushable "$(git -C "$W/srcP" config branch.pushable.merge)"
echo pushed > "$W/srcP/pushed-file"
git -C "$W/srcP" add pushed-file
git -C "$W/srcP" -c user.email=t@t -c user.name=t commit -qm pushed
if git -C "$W/srcP" push -q 2>/dev/null; then ok "  and a bare 'git push' reaches origin"; else bad "  and a bare 'git push' reaches origin"; fi
is  "  which now has the commit" "$(git -C "$W/srcP" rev-parse HEAD)" "$(git -C "$T/origin.git" rev-parse pushable)"

# --- nonsense in the retry knobs -----------------------------------------
OUT=$(cd "$W" && GIT_FETCH_RETRIES=lots "$SH" "$SCRIPT" "${ARGS[@]}" 2>&1); RC=$?
rc_is "a retry count that is not a number" 0
is  "  and the ref is checked out" "$(git -C "$T/origin.git" show main:a)" "$(cat "$W/src/a")"
rm -rf "$W/refN.git"
OUT=$(cd "$W" && GIT_FETCH_DELAY=soon "$SH" "$SCRIPT" --repo "$T/nope.git" --ref-dir refN.git 2>&1); RC=$?
rc_is "a retry delay that is not a number, on a fetch that fails" 1
has "  waits the default instead" "Retrying in 2s"
has "  and reaches the refusal it should" "not answering"

# --- a failure a rebuild cannot fix --------------------------------------
if [ "$HAVE_PERM" ]; then
	rm -rf "$W/srcJ"
	RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcJ --target-ref main
	rc_is "prep: a target to jam" 0
	mkdir -p "$W/srcJ/junk/sub"; echo x > "$W/srcJ/junk/sub/f"; chmod a-w "$W/srcJ/junk/sub"
	RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcJ --target-ref main --clean
	rc_is "untracked debris that clean cannot remove" 0
	is  "  rebuilds the git dir once, and no more" 1 "$(echo "$OUT" | grep -c "$TARGET_HEAL")"
	[ -e "$W/srcJ/junk" ] && bad "  goes with all else in the directory" || ok "  goes with all else in the directory"
	updated "  and the ref is checked out" "$W/srcJ"
	mkdir -p "$W/srcJ/junk/sub"; echo x > "$W/srcJ/junk/sub/f"; chmod a-w "$W/srcJ/junk/sub"
	echo dirty > "$W/srcJ/a"
	RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcJ --target-ref main
	updated "without --clean the same debris is in nobody's way" "$W/srcJ"
	is  "  and stays" x "$(cat "$W/srcJ/junk/sub/f" 2>/dev/null)"
	rm -rf "$W/srcJ/.git" "$W/srcJ/a"
	RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcJ --target-ref main --clean
	updated "the same debris in a slot that lost its .git" "$W/srcJ"
	is  "  rebuilds the git dir once, and no more" 1 "$(echo "$OUT" | grep -c "$TARGET_HEAL")"
	[ -e "$W/srcJ/junk" ] && bad "  goes too" || ok "  goes too"

	# Something in the place of a tracked file that checkout cannot remove.
	jam() { rm -rf "$W/srcJ/a"; mkdir -p "$W/srcJ/a/sub"; echo x > "$W/srcJ/a/sub/f"; chmod a-w "$W/srcJ/a/sub"; echo KEEPME > "$W/srcJ/untracked"; }
	jam; echo linked > "$T/outside"; chmod 400 "$T/outside"
	chmod u+w "$W/srcJ/a/sub"; ln "$T/outside" "$W/srcJ/a/sub/hardlink"; chmod a-w "$W/srcJ/a/sub"
	RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcJ --target-ref main
	updated "a tracked path that is blocked costs the directory, without --clean as well" "$W/srcJ"
	is  "  a file that is linked from elsewhere keeps its mode" "-r--------" "$(ls -l "$T/outside" | cut -c1-10)"

	jam; git -C "$W/srcJ" worktree add -q -b linkedJ "$W/linkedJ"; echo EDITED > "$W/linkedJ/a"
	BEFORE=$(snapshot "$W/linkedJ")
	RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcJ --target-ref main
	[ "$RC" != 0 ] && ok "the same with a linked worktree stops" || bad "the same with a linked worktree stops"
	is  "  and empties nothing" "x KEEPME" "$(echo $(cat "$W/srcJ/a/sub/f" "$W/srcJ/untracked"))"
	untouched "  the worktree keeps its files" "$W/linkedJ" "$BEFORE"
	is  "  and its branch" "$(git -C "$W/srcJ" rev-parse linkedJ 2>&1)" "$(git -C "$W/linkedJ" rev-parse HEAD 2>&1)"
	rm -rf "$W/linkedJ"

	# Killed while it empties the directory.
	shim rm <<-EOF
		case "\$*" in *srcJ/untracked*) kill -9 \$(cat "$T/pid") \$PPID; exit 1 ;; esac
	EOF
	SHIMMED "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcJ --target-ref main
	[ "$RC" != 0 ] && [ ! -e "$W/srcJ/.git" ] && ok "prep: a job killed while it empties the directory" || bad "prep: a job killed while it empties the directory"
	unshim
	RUN "$W" --repo "$T/origin.git" --ref-dir ref.git --target-dir srcJ --target-ref main
	updated "  the next run finishes the repair" "$W/srcJ"
else
	skip "untracked debris that clean cannot remove (deletes are not blocked here)"
fi

# --- usage ---------------------------------------------------------------
RUN "$W";                                     rc_is "no arguments at all" 1
has "  prints the usage" "Usage:"
RUN "$W" --ref-dir ref.git;                   rc_is "no repository" 1
has "  says which one is missing" "repo not defined"
RUN "$W" --repo "$T/origin.git" --target-dir src --target-ref main
rc_is "a target with no store" 1
has "  says that too" "reference dir required"

echo
if [ "$SKIP" -gt 0 ]; then
    echo "$PASS passed, $FAIL failed, $SKIP skipped"
else
    echo "$PASS passed, $FAIL failed"
fi
chmod -R u+rwX "$T" 2>/dev/null; rm -rf "$T"
# Not $FAIL itself: exit codes wrap at 256, so 256 failures would read as 0.
exit $((FAIL > 0))
