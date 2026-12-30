# checkout@v2
Fast and simple GitHub action to checkout large Git repos using --reference

It also saves space significantly.

Note: requires git version >= 2.35

# Usage
```yaml
- uses: tempest-tech-ltd/checkout@v2
  with:
    # GitHub repository name (with owner) or direct Git repository URL
    # Examples: tempest-tech-ltd/checkout, https://git.example.com/repo.git
    # Default:
    repository: ${{ github.repository }}

    # A token to fetch the repository. Typically, you would use GITHUB_TOKEN explicitly
    # Default:
    token: null

    # Common (reference) git repository path under GITHUB_WORKSPACE
    # Default:
    common-path: ${repository}.git

    # Relative path under GITHUB_WORKSPACE to place the repository
    # Default:
    path: null

    # A branch, tag or SHA to checkout, or a full ref such as refs/heads/main
    # Default (if path is not null): the ref of the event
    ref: ${{ github.ref }}

    # Whether to clean working directory or not
    # Default:
    clean: true
```

# Which commit a ref means

The ref is looked up on the remote. If it is not there, the step fails and the
files in `path` stay as they were, also when an earlier run left a local copy.

- A plain name is a branch. If there is no such branch it is a tag, and then a
  commit id, full or short.
- `refs/heads/x` is a branch and `refs/tags/x` is a tag, and nothing else.
- `pull/N/merge`, `pull/N/head` and the same with `refs/` are a pull request.
- `origin/x`, `tags/x` and `main~1` do not work.

After a success `HEAD` is that commit, and the tracked files are the files of
that commit. A branch is checked out under its name, so a later step can push.
The token is in `.git/config` of the checkout for that push. It is not in the
common repository and not in the log.

# What is repaired

A job that was killed or a full disk can leave a repository that git cannot use.
The step then repairs it. Each repair is done once in a run.

- **The checkout fails:** it gets a new `.git`. Local branches and commits that
  were not pushed are lost. All tracked files are written again, so the next
  build can take longer.
- **The common repository cannot be updated, or an object of the wanted commit
  does not read:** a new one is cloned beside it and takes its place when it is
  complete. This is a full download, and the disk needs room for both. If the
  clone fails, the old one stays and the step fails. A job that is killed at that
  moment can leave a directory `<common-path>.XXXXXX`, with six other characters
  at the end. No later run deletes it. Do it by hand when no job is running.
- **The checkout still fails, and the remote answers:** everything in `path` is
  deleted, also with `clean: false`, and checked out again. Build output is lost.
  The cause can be outside the checkout, a full disk or a git filter that fails.
  Then the step still fails, and the files are gone.

A fetch is tried 5 times, with a pause of 2 seconds that doubles after each try.
`GIT_FETCH_RETRIES` and `GIT_FETCH_DELAY` in the environment change that.

# What the action needs

- Both directories belong to the action. It checks the url in their git config
  and stops at another one. A directory with files and without a url is taken
  for its own, and its files can be overwritten or deleted.
- One run at a time uses a common repository or a checkout. Lock files of git
  that are there at the start are deleted.
- The step fails if one directory is inside the other, if a path has `..` in it,
  if a repository has a symlink in it (other than a single hook), and if `.git` is a
  file, as in a submodule.

# Known limits

- A file marked with `git update-index --skip-worktree` can be missing after a
  success. A sparse checkout becomes a full one.
- A new `.git` breaks the worktrees that were made with `git worktree add`.
- If `common-path` is by mistake a repository of another project, and its config
  is torn, it is replaced. Its url cannot be read.
- A `GIT_FETCH_RETRIES` that is no number makes the step fail.
- If a commit id does not read, the step fails and repairs nothing: it can be a
  typing error. If the id is right, delete the common repository by hand.
- While the remote has a branch with the name of a pull request, such as
  `pull/7/merge`, and that pull request too, every fetch fails. Delete the
  branch.
- Git for Windows does not see a change that keeps the size and the time of a
  file.

# Scenarios

## Typical checkout
```yaml
- uses: tempest-tech-ltd/checkout@v2
  with:
    token: ${{ secrets.GITHUB_TOKEN }}
    path: ${{ github.ref_name }}/src
```

## Checkout another branch keeping changes
```yaml
- uses: tempest-tech-ltd/checkout@v2
  with:
    token: ${{ secrets.GITHUB_TOKEN }}
    path: abranch-src
    ref: abranch
    clean: false
```

## Fetch or update reference (common) git directory only
```yaml
- uses: tempest-tech-ltd/checkout@v2
  with:
    token: ${{ secrets.GITHUB_TOKEN }}
```

## Fetch or update reference (common) git directory only of a public project
```yaml
- uses: tempest-tech-ltd/checkout@v2
  with:
    repository: chromium/chromium
```

## Checkout from a direct Git URL
```yaml
- uses: tempest-tech-ltd/checkout@v2
  with:
    repository: https://git.example.com/my-repo.git
    path: my-repo-src
```

## Checkout multiple repos and Push commits
Should just work as expected.
