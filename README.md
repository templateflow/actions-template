# Individual template action

This action propagates a push on a template repository (`templateflow/tpl-<Name>`) to the TemplateFlow Archive:
it syncs the template to g-Node/GIN, exports its tree to the `templateflow` S3 bucket, and points the
superdataset (`templateflow/templateflow`) at the pushed commit.

## Renamed and deleted files

Released TemplateFlow clients list the files of every template, and download them from S3 by
path, so a path that was ever exported stays on S3. A template records its renamed and deleted
files in `.renames.tsv`, at its root, which keeps every row ever written:

```tsv
old_path	new_path
tpl-X_from-Y_xfm.h5	tpl-X_from-Y_mode-image_xfm.h5
tpl-X_res-1_desc-old_mask.nii.gz	n/a
tpl-X_res-1_desc-wrong_T1w.nii.gz	purge
```

- A new path: the old path keeps serving the content the new path has now.
- `n/a`: the file left the template, and its old path keeps serving its last content.
- `purge`: the file left the template, and its old path is removed from S3.

The action exports the template's tree plus these old paths, copies the rows into the
superdataset's `renames.tsv` (with `tpl-X/` prefixes), and fails before exporting anything if
the table is invalid or a file left the template without a row.

Files changed in place (a new README.md, CHANGES or `template_description.json`) keep their old
content on S3 while the new files are uploaded, and are replaced at the end, so they are missing
for seconds rather than for the whole upload.

## New templates

The intake ([templateflow/actions-intake](https://github.com/templateflow/actions-intake))
creates a new template's repositories on GitHub and GIN and pushes it, which runs this action.
A template that is not in the superdataset yet and has no remote named `s3` is new: the action
creates its S3 remote, exports it, and skips the superdataset, with a notice. The intake then
opens the pull request that adds the template to the superdataset. A template without a
repository on GIN stops the action ("No GIN repo") before anything is written.

## Inputs

The action reads its inputs from the environment and stops early if a required one is missing:

- `SECRET_KEY`: SSH private key with push access to `templateflow/templateflow` and the template repository on GitHub, and to the template's mirror on GIN.
- `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`: credentials with write access to the `templateflow` S3 bucket.

## Example usage

The canonical caller workflow lives in [templateflow/gha-workflow-superdataset](https://github.com/templateflow/gha-workflow-superdataset):

```YAML
name: Sync with G-Node, update Superdataset and export to S3
on:
  push:
    branches: [ master, main ]
    paths-ignore: [ '.github/**' ]
  workflow_dispatch:

jobs:
  update_superdataset:
    if: github.repository_owner == 'templateflow'
    runs-on: ubuntu-26.04
    steps:
      - name: "Sync with GIN, update TemplateFlow's superdataset and export to S3"
        uses: templateflow/actions-template@main
        env:
          SECRET_KEY: ${{ secrets.TEMPLATEFLOW_SSH_KEY }}
          AWS_ACCESS_KEY_ID: ${{ secrets.AWS_ACCESS_KEY_ID }}
          AWS_SECRET_ACCESS_KEY: ${{ secrets.AWS_SECRET_ACCESS_KEY }}
```

## Testing

`tests/e2e/run.sh [WORKDIR]` runs the action offline, with docker: GitHub and GIN are local
repositories, and S3 is a [moto](https://github.com/getmoto/moto) server with a versioned bucket.
It covers exports, renames, deletions (unrecorded, kept and purged), restoring purged paths, files
changed in place (which keep their old content until the new files are uploaded), invalid
tables, new templates, and templates without a GIN repository. CI runs it on every pull request.
