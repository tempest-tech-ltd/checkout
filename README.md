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
  steps can push. It stays there until the next run. It is not written into the
  common repository, which other jobs on the runner share.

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
   fetch into it still fails, it is replaced as in step 3.
2. **The checkout gets a new `.git`.** The files in the directory are not part
   of this step, but every tracked file is written again afterwards, so a build
   may take longer. Local branches, commits that were not pushed and settings in
   the old `.git` are lost. With `clean: false`, files that only an older commit
   had can stay as untracked files. A sparse checkout becomes a full one.
3. **The common repository is replaced**, if it cannot give all objects of the
   wanted commit. A new one is cloned beside the old one, and the old one is
   deleted when the new one is complete. This is a full download, and the disk
   needs room for both.
4. **The checkout directory is emptied and filled again**, also with
   `clean: false`. Build output in it is lost.

Step 4 runs only if the last fetch worked and the ref still means the same
commit. Then the failure is on this machine. Its cause can also be a git filter
that fails, or a full disk: the script cannot tell these from a damaged
checkout. In such a case the run can still fail after step 4, and the build
output is gone.

# What is not deleted

In these cases the run fails, and it does not delete the common repository or
the files in the checkout. Two things can have happened before it stops: a
repair step from the list above, and the normal work of `clean: true`.

- The ref does not exist, or it does not lead to a commit.
- The server does not answer, or it answers and sends no data. A fetch is tried
  five times, with a pause after each try. If all five fail, the next repair
  step fetches again and has five tries too: for the common repository that is
  a new clone, which is dropped when it fails. With the server away these pauses
  add up to about two minutes.
- The branch or tag moves or disappears while a repair is running. The next run
  takes the new commit.
- `path` belongs to another repository: it has another origin, or no origin and
  commits or staged files of its own. It does not matter whether `.git` is a
  directory or a link to another place. A bare repository, a linked worktree and
  a submodule are refused too.
- `common-path` belongs to another repository: it has another origin, or no
  origin and branches of its own, or it is the `.git` of a checkout. A directory
  with other files is refused too, but only if it has no folder `refs`. **With a
  folder of that name it is taken for a common repository**: the action writes
  git files into it, and deletes all of it if step 3 above replaces it.
- In the git files of one of the two directories, `config`, `index`,
  `packed-refs`, or something in `refs` or `logs` is a symlink. In the checkout
  the same goes for `objects/info` and `objects/info/alternates`. `objects` may
  be one.
- The checkout has lost both `.git/config` and `.git/objects/info/alternates`,
  for example in a power loss. Then nothing shows that it is not somebody's own
  repository, and every run fails. Delete the checkout directory by hand.
- The checkout needs a new `.git`, and a linked worktree (`git worktree add`)
  still uses the old one.

**You are responsible for the `path` you pass.** A directory with files and
without a `.git` is taken for a checkout that lost it. With `clean: true` all
files in it are deleted.

# What to know on your own runners

- Only one run at a time may use a common repository or a checkout. The action
  deletes the git lock files it finds there, because it takes them for those of
  a job that died. While the common repository is replaced, git commands in its
  other checkouts can fail.
- Neither of the two directories may be inside the other.
- The directory that holds the common repository must be writable, and the
  common repository itself must not be a mount point. For a volume, use a
  directory inside it. Otherwise a damaged common repository cannot be replaced
  (step 3 above), and every run fails until you repair it by hand.
- A job that is killed while it replaces the common repository can leave one
  directory beside it, with a dot and six characters added to the name:
  `<common-path>.XXXXXX`. Later runs do not remove it. After a later run has
  succeeded, and when no job is running, you can delete it by hand.

# What is not supported

- **Files marked with `git update-index --skip-worktree`, without a sparse
  checkout.** The step succeeds, and such a file can be missing or changed. Do
  not set this mark in a checkout that the action updates.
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
