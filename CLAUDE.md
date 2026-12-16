# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repository is

A Docker container GitHub Action (`templateflow/actions-template`) that each TemplateFlow template repository (`templateflow/tpl-<Name>`) runs on every push to its default branch. Its job is to keep both distribution channels of the TemplateFlow Archive consistent with the template's new state:

1. **DataLad**: the superdataset `templateflow/templateflow` (one git submodule per template) must point at the new template commit, and the annexed content must be retrievable from GIN (`gin.g-node.org/templateflow/<tpl>`).
2. **Direct S3 download**: the template tree must be exported to the `templateflow` bucket so that `https://templateflow.s3.amazonaws.com/<tpl>/<path>` resolves. The Python client (`templateflow/python-client`) falls back to these URLs when DataLad fails, or uses them exclusively when DataLad is disabled.

Background: Ciric et al. 2022, *Nature Methods*, https://doi.org/10.1038/s41592-022-01681-2. The paper describes OSF + S3 as the storage backends; this action uses GIN (not OSF) as the git-annex content host.

## Layout and commands

All logic is in `entrypoint.sh` (plain git and git-annex; DataLad is in the image but unused). `action.yml` passes the `name`/`email` inputs as positional args `$1`/`$2` (git identity). The `Dockerfile` adds the AWS CLI and copies the script onto `ghcr.io/templateflow/datalad:main`. That image was last built 2021-09-01 (Ubuntu 20.04, git 2.33, git-annex 8.20210803, datalad 0.14.7); the current `templateflow/datalad-docker` Dockerfile (Alpine) has never been published under that tag. Check versions with `docker run --rm --entrypoint git ghcr.io/templateflow/datalad:main annex version`.

`tests/e2e/run.sh [WORKDIR]` (CI: `.github/workflows/test.yml`) runs the whole action offline against local GitHub and GIN repositories and a moto S3 server, in seventeen steps (exports, renames, deletions, purges, restores, files changed in place, stale remotes named `s3`, invalid tables, a remote with another template's prefix, a new template and its second run, a missing GIN repository), checking S3 objects by ETag and the superdataset. Use it before every change to `entrypoint.sh`. `E2E_IMAGE` names the image it builds (default `actions-template:e2e`), so that runs from two checkouts do not use each other's. moto quirks: anonymous HEAD needs `s3:HeadObject` in the bucket policy, unsigned writes are accepted, timestamps have whole seconds, and deleting a missing key adds no delete marker (AWS adds one). Other local checks:

- `bash -n entrypoint.sh` and `docker run --rm -v "$PWD:/mnt:ro" koalaman/shellcheck:stable /mnt/entrypoint.sh`
- `docker build -t actions-template .`

**There is no dry-run mode.** Running the container with real credentials pushes to production GitHub, GIN, and S3. Callers pin `templateflow/actions-template@main`, so every push to `main` here is deployed to all template repos on their next push. Test pieces by hand in the base image against HTTPS clones, without credentials. To run the whole script offline:
- Point `git@github.com:templateflow/` at local mirrors with an `insteadOf` in a file passed as `GIT_CONFIG_SYSTEM`.
- Stub `ssh` to run the `git@gin.g-node.org` commands on a local GIN mirror. git-annex does not pick git's longest `insteadOf` match, so it follows the script's own GIN rule.
- Stub `ssh-agent`, `ssh-add`, `ssh-keyscan` and `aws`.
- Put a `git-annex` wrapper that unsets the AWS variables first in `PATH`.
- For a new template, pass the test server's `host=`, `port=`, `protocol=` and `requeststyle=` in `S3_REMOTE_PARAMS`: the script adds them to its `initremote s3`.

## Runtime contract

The action reads everything from the environment of the calling workflow and exits early if a secret is missing:

- `GITHUB_REPOSITORY`, `GITHUB_REF_NAME`, `GITHUB_SHA`: template name, branch (`master` for most, `main` for `tpl-dhcpVol`/`tpl-dhcpSym`), and pushed commit. The template name must match the superdataset submodule path, the GitHub repo, and the GIN repo.
- `SECRET_KEY`: one SSH private key for both github.com (push to `templateflow/templateflow` and to the template repo's `git-annex` branch) and gin.g-node.org. The intended secret is the org-level `TEMPLATEFLOW_SSH_KEY` (2026-10), registered on GIN for user `nipreps-admin`. Older workflows pass `secrets.NIPREPS_BOT`, and a repo-level secret of that name (from 2020) shadows the org one in several template repos; GIN rejects that key.
- `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`: org secrets, but a Docker action only sees env vars the caller passes explicitly.

The canonical caller workflow is `update.yml` in `templateflow/gha-workflow-superdataset`, hand-copied into each template repo as `.github/workflows/update-superdataset.yml`. Copies drift; audit them with `gh api repos/templateflow/<tpl>/contents/.github/workflows/update-superdataset.yml`.

## Remote conventions (set by the 2025-11 cleanup, templateflow/templateflow#186)

Each template's `git-annex` branch should hold exactly one live S3 remote named `s3` (`type=S3 bucket=templateflow exporttree=yes versioning=yes partsize=1GiB fileprefix=<tpl>/`, no `public=` since the bucket policy is public; `partsize` because S3 takes at most 5 GB in one upload, and multipart objects have no MD5 ETag, so they are compared by size) and a `type=git` special remote `gin-src` pointing at `https://gin.g-node.org/templateflow/<tpl>`. Older S3 remotes were marked dead and renamed `bad-<uuid>`; some are still live and `autoenable=true`, so `git annex init` enables them too. Export only ever with `--to s3`.

A **new template** is one with no submodule in the superdataset and no `remote.log` line naming a remote `s3`, live or dead. The intake (templateflow/actions-intake) creates its GitHub and GIN repositories with `gin-src`, and leaves the S3 remote to this action, so that there is one export implementation. On its first run the script creates the remote with exactly:

```
git annex initremote s3 type=S3 encryption=none bucket=templateflow exporttree=yes versioning=yes partsize=1GiB fileprefix=<tpl>/ publicurl=https://templateflow.s3.amazonaws.com/ autoenable=true
```

With `versioning=yes`, git-annex 8 also calls `PutBucketVersioning` on the bucket, and it writes the remote's UUID to `<tpl>/annex-uuid` even for an export remote (later versions do not); the script deletes that object. A template that is in the superdataset, or whose `remote.log` names a remote `s3`, never gets a new one: it goes through the checks below. A run that fails after `initremote` but before pushing the `git-annex` branch leaves no record of the remote, and the next run creates it again.

Merging GIN's `git-annex` branch can bring back a `remote.log` line that the cleanup forgot. On 2026-12-08 tpl-MNIColin27 got back a 2022 remote named `s3` with `public=yes`, dead since the cleanup, and `git annex enableremote s3` chose it (git-annex 8.20210803 picks among remotes of the same name, dead ones included): it removed the changed files from S3, then every upload failed with `AccessControlListNotSupported` ("The bucket does not allow ACLs"). So the script picks the remote itself: of the live remotes named `s3` (newest `remote.log` line per UUID, without the UUIDs `trust.log` marks dead), exactly one must lack `public=yes`; it is enabled by UUID, with a warning when others are live, and the run stops before touching GIN or S3 otherwise. To retire such a remote, `git annex renameremote <uuid> <name>` and `git annex dead <uuid>`, pushed to the template's `git-annex` branch on GitHub.

The chosen remote's `fileprefix` (from its newest `remote.log` line, as git-annex reads it) must be `<tpl>/`, or the run stops before enabling it: git-annex exports under that prefix while the script checks and deletes objects under `<tpl>/`. tpl-MNI152NLin2009bAsym and tpl-onavg share one remote UUID, each with its own prefix, and tpl-onavg once exported into `tpl-MNI152NLin2009bAsym/` (templateflow/templateflow#186). Without the check, a `remote.log` line merged from the other template exports the whole tree into the other folder and pushes the records of that export, failing only at the final ETag check. `git annex enableremote <uuid> fileprefix=<tpl>/`, pushed to the `git-annex` branch on GitHub and GIN, restores the prefix.

GIN answers 403 to HTTPS requests from GitHub runners (it works from elsewhere), so the script sets a global `url."git@gin.g-node.org:/".insteadOf "https://gin.g-node.org/"`. git-annex honors it for content transfers too, so `gin-src` keeps its public HTTPS location in `remote.log` while the runner talks SSH.

## Pipeline in `entrypoint.sh` (order matters)

1. Clone the template from GitHub and check out `GITHUB_SHA` on `GITHUB_REF_NAME`. `git annex init` auto-enables `gin-src` and `s3`; `gin-src` is registered if a template lacks it. If `gin-src` cannot be registered or fetched, the run stops with "No GIN repo" before writing anything. After the merge with GIN (step 2), a shallow clone of the superdataset tells whether the template is new, and a new template gets its S3 remote (see Remote conventions). The S3 remote is then enabled by UUID.
2. Fetch and merge GIN's `git-annex` branch (it diverges from GitHub's when people push to GIN directly). Read and validate `.renames.tsv` and build the **export tree**: the commit's tree plus every old path it records (a rename points at the new path's current blob, `n/a` at the path's last blob in the history, `purge` is left out). `git annex get --branch <export tree>` (export needs all content locally), copy missing content to GIN, push the branch to GIN.
3. Read what `export.log` records as exported to the live `s3` remote. Fail if a path of an exported tree is missing from the export tree and is not recorded as `purge` (released clients list every exported path).  If git-annex could not update that export (several recorded trees, an incompletely exported tree, or a changed or removed file whose key has no S3 version ID; see below), commit to the `git-annex` branch a newer record for every exporting repository saying that the empty tree is exported, so that git-annex exports as if for the first time. Then delete the objects at paths the template no longer has, and mark their keys absent from `s3` when they have no version ID.
4. Check every path of the export tree: its S3 ETag must equal the MD5 of its key (from the MD5E key, or the git blob) (size for multipart objects, which have no MD5 ETag) and its export key must have an S3 version ID for the live `s3` remote in its `*.log.rmet`. Otherwise mark the key absent from `s3` (`git annex setpresentkey --batch`, lines of `<key> <s3-uuid> 0`) and delete the object (`aws s3api delete-objects`, up to 1000 paths per request, read from a file), so that `git annex export <export tree> --to s3` uploads it and logs a version ID. A path with no object (a new file) is not deleted: in the versioned bucket that would only add a delete marker. The AWS CLI is pip-installed by the `Dockerfile` (the image's curl 7.78 cannot sign S3 requests because it leaves `x-amz-content-sha256` unsigned); one call per path took about 0.6 s, ten minutes for the 949 paths of tpl-NMT31Sym's migration, hence the batches. After one such run every exported key has a version ID, so later runs skip step 3.
   A path whose content changed since the recorded export is checked against its old key first: when S3 holds that content and the key has a version ID, the path keeps it, and the export runs twice. The first export is of a staging tree (the export tree with those paths at their old content), which uploads the new files; the second, of the export tree, only replaces the changed files, whose objects the script deletes in one `delete-objects` request just before it (see the next section). With one export, this check removed every changed file before the export started, and the file stayed missing until its upload: on tpl-NMT31Sym (2026-12-10), CHANGES, LICENSE and README.md were missing for ten minutes. The e2e step `9-changed-files` reads the removal and upload times from the bucket's version history.
5. Push the `git-annex` branch to GIN and GitHub **after** the export, even a partial one. The export and location records (including S3 version IDs, in `*.log.rmet`) live only in that branch; pushing it earlier silently discards them (actions-template#3), after which `get` from `s3` fails with "unknown export location". Then re-run the ETag comparison and fail on any mismatch. Each comparison is a HEAD request (`s3_head`): a 4xx counts as a missing object at once, while no answer, 429 and 5xx are retried (four attempts, 2, 4 and 8 s apart), so that one network error does not fail a run whose export is complete (tpl-NMT31Sym, 2026-12-11: two of about 1,700 requests failed).
6. Bump the superdataset gitlink with `git update-index --cacheinfo` (no submodule checkout, so `.gitmodules` is never touched), and replace the template's rows of the superdataset's `renames.tsv` with its `.renames.tsv` (paths prefixed with `tpl-X/`), skipping if the current pointer already contains the commit, and retrying the push on races. A template that is not in the superdataset yet (a new one) skips this step with a notice: the intake's MRG pull request registers it.

The superdataset push triggers `build-skeleton.yml` (the skeleton zip committed to the Python client, and the website's archive state) and `check-s3.yml` there. Because the superdataset is updated last, it never points at commits whose content is missing from GIN or S3.

## git-annex export behavior to keep in mind

Verified against the git-annex sources for 8.20210803 (in the image) and 10.20261006 (latest); both behave the same.

- `checkPresentExport` for S3 only HEADs the export path. When `export.log` lacks a record for the remote, any object already at a path is recorded as the current key **without uploading**, even if its content differs (10.x only adds a warning). The 2025-11 cleanup lost those records for many templates, which is why step 4 exists.
- With `versioning=yes`, git-annex refuses to remove, rename or replace an exported file whose key has no recorded S3 version ID ("no S3 version ID is recorded for this key"). There is no `--force`, and `versioning=` cannot be changed on an existing remote. Keys recorded by the bug above have none, so changing or removing such a file makes the export fail unless step 3 resets the export records.
- `export.log` lines read `<timestamp>s <exporting repo uuid>:<remote uuid> <exported tree> [<incompletely exported tree> ...]`, and git-annex keeps the newest line per exporting repository. `git annex export` first adds the new tree as incomplete to its own record (with the empty tree as exported, for a fresh clone), and records the new tree as exported only once the removals and renames succeed, before uploading. A run that fails in between leaves two recorded trees, an "export conflict" that the next export resolves by removing every file of the template. Incompletely exported trees also make it remove temporary files.
- Without credentials, `export` checks presence through the public URL and can print `export s3 <file> ok` without writing anything.
- Non-annexed files are exported under `GIT--<blob sha>` keys.
- When an export changes several paths that held the same key (a renamed file and its old name, which share the content), git-annex removes the object at only one of them: its diff is keyed by key. The object at the other path is then taken for the new content without an upload, as above, and the run fails its final check. The script deletes the changed paths itself before the export that replaces them.

## Verifying the outcome

A green run under the pre-2026-10 script meant nothing (no `set -e`). Check effects directly:

- S3: compare `curl -sI https://templateflow.s3.amazonaws.com/<tpl>/<file>` ETags with the MD5 in the annex key (or of the git blob). `Last-Modified` alone is misleading, and the superdataset's `.github/scripts/check-s3.py` only checks that an object exists, not its content.
- git-annex records: `git show origin/git-annex:export.log` must contain an entry for the live `s3` UUID (`git show origin/git-annex:remote.log`).
- Superdataset: `gh api repos/templateflow/templateflow/contents/<tpl> --jq .sha` must equal the template's branch tip.
- DataLad: from a fresh anonymous `datalad clone https://github.com/templateflow/templateflow`, `datalad get <tpl>/<file>` must succeed.
