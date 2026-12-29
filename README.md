# checkout@v3
Fast and simple GitHub action to checkout large Git repos using --reference

It also saves space significantly.

Note: requires git version >= 2.35

# Usage
```yaml
- uses: tempest-tech-ltd/checkout@v3
  with:
    # GitHub repository name (with owner) or direct Git repository URL
    # Examples: tempest-tech-ltd/checkout, https://git.example.com/repo.git
    # Default:
    repository: ${{ github.repository }}

    # A token to fetch the repository. Typically, you would use GITHUB_TOKEN explicitly
    # Default:
    token: null

    # Path of the common (reference) git repository, relative to
    # GITHUB_WORKSPACE or absolute
    # Default:
    common-path: ${repository}.git

    # Path to place the repository, relative to GITHUB_WORKSPACE or absolute
    # (an absolute path outside the workspace is supported)
    # Default:
    path: null

    # A branch, a tag or a commit id to checkout, or a full name such as
    # refs/heads/main (see "Which commit a ref means")
    # Default (if path is not null): the ref the workflow runs on
    ref: ${{ github.ref }}

    # Whether to clean working directory or not
    # Default:
    clean: true
```

# Which commit a ref means

A name is looked up on the remote only. A branch or a tag that was deleted
there fails the step, even if a local copy of it is left from an earlier run.

- A full name means that type and nothing else: `refs/heads/x` is a branch,
  `refs/tags/x` is a tag, `refs/pull/N/merge` and `refs/pull/N/head` are pull
  requests.
- `pull/N/merge` and `pull/N/head` are pull requests too.
- Any other short name is a branch. If there is no such branch it is a tag, and
  if there is no such tag it is a commit id, full or short.
- `origin/x` is the commit of the branch `x`, and `tags/x` is the tag `x`, if no
  branch or tag has that whole name. After `origin/x` no branch is checked out.
  `origin/pull/N/merge` is what the remote has under `pull/N/merge`, a pull
  request or a branch.
- `main~1` and similar names do not work. Give the commit id.

The default is the full name of the ref the workflow runs on, also when
`repository` is another repository. Set `ref` in that case.

# What the action guarantees

When the step succeeds:

- `HEAD` is the commit that `ref` means on the remote, and the tracked files
  are the files of that commit. Changes to tracked files are lost. For the
  exception see "What is not supported".
- If `ref` is a branch, the local branch of that name now stands at this commit.
  Commits that an earlier job made on it and did not push are no longer on it.
- With `clean: true` untracked and ignored files are removed, build output
  included. With `clean: false` they stay, with two exceptions: a file or a
  directory in the place of a tracked file is overwritten, and the last repair
  step below removes everything.
- If you pass a token, it is in the `.git/config` of the checkout, so that later
  steps can push. It stays there until the next run that gets as far as the
  checkout: a run with a wrong ref does not change it. It is not written into
  the common repository, which other jobs on the runner share.

Submodules are not checked out.

The log shows the commands of the run without the token. Do not set `GIT_TRACE`
for this step: git itself would then print the header with the token.

Git hooks, replacement objects (`git replace`) and the settings
`core.trustctime` and `core.checkStat` have no effect during the run. They could
put other files in the checkout or hide a changed one.

# What is repaired

A runner that lost power or ran out of disk can leave directories that git
cannot use. The action repairs them on its own. It takes these steps in this
order, only as far as it needs to, and each one at most once in a run:

1. **The common repository is repaired in place.** Its objects are kept. If a
   fetch into it still fails, or a symlink is found in it, it is replaced as in
   step 3. `objects` may be a symlink.
2. **The checkout gets a new `.git`.** The files in the directory are not part
   of this step, but every tracked file is written again afterwards, so a build
   may take longer. Local branches, commits that were not pushed and settings in
   the old `.git` are lost. With `clean: false`, files that only an older commit
   had can stay as untracked files. A sparse checkout becomes a full one. A
   linked worktree that was made from it with `git worktree add` stops working.
3. **The common repository is replaced**, if it cannot give all objects of the
   wanted commit. A new one is cloned beside the old one, and the old one is
   deleted when the new one is complete. This is a full download, and the disk
   needs room for both. If git cannot read the ref itself there, this step comes
   before step 2.
4. **The checkout directory is emptied and filled again**, also with
   `clean: false`. Build output in it is lost.

Right before step 4 the common repository is fetched once more. Step 4 runs only
if that worked and the ref still means the same commit. Then the failure is on
this machine. Its cause can also be a git filter
that fails, or a full disk: the script cannot tell these from a damaged
checkout. In such a case the run can still fail after step 4, and the build
output is gone.

# What is not deleted

In these cases the run fails before it writes to either directory:

- The config of `path` or `common-path` names another origin. A config that git
  cannot read does not count: such a directory is repaired.
- `common-path` has files in it, and neither a folder `objects` nor a folder
  `refs`.

If the ref does not exist, or does not lead to a commit, the run fails and
nothing in the checkout changes. The common repository is updated by then.

In these cases the run fails and does not empty the checkout directory. An
earlier repair step can have replaced `.git` or the common repository by then,
and `clean: true` can have done its normal work:

- The ref means another commit after a repair step than before it, or is gone.
  The next run takes the new commit.
- The server does not answer, or it answers and sends no data. The common
  repository is not replaced then. A fetch is tried five times, with a pause
  after each try. If all five fail, the next repair step fetches again and has
  five tries too: for the common repository that is a new clone, which is
  dropped when it fails. With the server away these pauses add up to about two
  minutes.

**Both directories belong to the action.** The origin in the config is all it
looks at. A repository without an origin, a linked worktree or a submodule given
as `path`, or a directory with files and no `.git`, is taken for the action's
own checkout: its `.git` is changed or replaced, its files are overwritten, and
with `clean: true` or in step 4 all of them are deleted. Do not pass a directory
with work of your own.

# What to know on your own runners

- Only one run at a time may use a common repository or a checkout. The action
  deletes the git lock files it finds there, because it takes them for those of
  a job that died. While the common repository is replaced, git commands in its
  other checkouts can fail. If the job is killed at that moment, they fail until
  the next run has cloned it again.
- Neither of the two directories may be inside the other.
- The directory that holds the common repository must be writable, and the
  common repository itself must not be a mount point. For a volume, use a
  directory inside it. Otherwise a damaged common repository cannot be replaced
  (step 3 above), and every run fails until you repair it by hand.
- A job that is killed while it replaces the common repository can leave one
  directory beside it, with a dot and six characters added to the name:
  `<common-path>.XXXXXX`. Later runs do not remove it. After a later run has
  succeeded, and when no job is running, you can delete it by hand.

# Running the script by hand

`git-checkout.sh` needs `--repo` and `--ref-dir`. It does not take them from the
directories any more. The action always passes both.

# What is not supported

- **Files marked with `git update-index --skip-worktree`, without a sparse
  checkout.** The step succeeds, and such a file can be missing or changed. Do
  not set this mark in a checkout that the action updates.
- **On Windows, a tracked file that was changed and kept its size and its
  modification time.** Git for Windows does not see such a change. The step
  succeeds and the file stays changed, also with `clean: true`.
- **A branch on the server named like a pull request**, for example
  `pull/7/merge`. While pull request 7 has a ref of that name, every run fails,
  for any `ref`, with

  ```
  fatal: Cannot fetch both refs/heads/pull/7/merge and refs/pull/7/merge
  ```

  Delete the branch on the server. A plain `git push` in a pull request job
  creates such a branch, see "Push commits from a later step".

# Scenarios

## Typical checkout
```yaml
- uses: tempest-tech-ltd/checkout@v3
  with:
    token: ${{ secrets.GITHUB_TOKEN }}
    path: ${{ github.ref_name }}/src
```

## Checkout another branch and keep the build output
Changes to tracked files are not kept.

```yaml
- uses: tempest-tech-ltd/checkout@v3
  with:
    token: ${{ secrets.GITHUB_TOKEN }}
    path: abranch-src
    ref: abranch
    clean: false
```

## Fetch or update reference (common) git directory only
```yaml
- uses: tempest-tech-ltd/checkout@v3
  with:
    token: ${{ secrets.GITHUB_TOKEN }}
```

## Fetch or update reference (common) git directory only of a public project
```yaml
- uses: tempest-tech-ltd/checkout@v3
  with:
    repository: chromium/chromium
```

## Checkout from a direct Git URL
```yaml
- uses: tempest-tech-ltd/checkout@v3
  with:
    repository: https://git.example.com/my-repo.git
    path: my-repo-src
    ref: main
```

## Push commits from a later step
After the checkout of a branch, a plain `git push` goes to that branch:

```yaml
- shell: bash
  run: |
    git -C src commit -am 'update'
    git -C src push
```

It uses the token you passed as `token:`, so that token needs write access.

In a pull request job, or after the checkout of a tag or a commit id, name the
branch you push to:

```yaml
- shell: bash
  run: git -C src push origin HEAD:refs/heads/my-branch
```

## Checkout multiple repos and push commits
Use the action once for each repository, with a `path` of its own. If you set
`common-path`, set a different one for each repository.

# Tests

Two suites run against real repositories in a temporary directory. They need no
network:

```
./test.sh
./test-scenarios-run.sh
```

Both run the script under bash. Set `SH=dash` to run it under dash. The second
one compares its result with `test-scenarios-known.txt`, the list of the cases
that fail by decision.
