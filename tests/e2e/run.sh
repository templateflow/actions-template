#!/bin/bash
# Offline end-to-end test of entrypoint.sh. GitHub and GIN are local repositories under
# WORKDIR/mirrors (the test's git config rewrites the GitHub URLs, and an ssh stub runs GIN's
# commands locally); S3 is a moto server with a versioned, publicly readable bucket. Each step
# changes the template, pushes it, runs the action, and checks what S3 and the superdataset hold.
#
# Usage: tests/e2e/run.sh [WORKDIR]    Needs docker. Exits with the number of failed checks.
# shellcheck disable=SC2016,SC2329  # checks run through eval; helpers are called through check
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "${HERE}/../.." && pwd)
W=${1:-$(mktemp -d)}
mkdir -p "${W}"
W=$(cd "${W}" && pwd)
NET=at-e2e-$$
S3=at-e2e-s3-$$
IMG=${E2E_IMAGE:-actions-template:e2e}
TPL=tpl-Test
# The work clone that change() commits in
WORK=/mirrors/work
STUBPATH=/harness/stubs:/opt/miniconda/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
failures=0

cleanup() {
    docker rm -f "${S3}" > /dev/null 2>&1 || true
    docker network rm "${NET}" > /dev/null 2>&1 || true
    # The containers write as root
    docker run --rm -v "${W}:/w" --entrypoint chown "${IMG}" -R "$(id -u):$(id -g)" /w > /dev/null 2>&1 || true
}
trap cleanup EXIT

echo "Building images ..."
docker build -q -t "${IMG}" "${REPO}" > /dev/null
docker build -q -t actions-template:e2e-s3 "${HERE}/moto" > /dev/null
docker network create "${NET}" > /dev/null
docker run -d --rm --name "${S3}" --network "${NET}" --network-alias s3 -p 127.0.0.1::5000 \
    actions-template:e2e-s3 > /dev/null
S3_PORT=$(docker port "${S3}" 5000/tcp | head -n 1 | sed 's/.*://')
mkdir -p "${W}/mirrors" "${W}/runs" "${W}/src"

# Host-side helpers ------------------------------------------------------------------------
hgit() { git -c safe.directory='*' "$@"; }
gh_tip() { hgit --git-dir="${W}/mirrors/github/${TPL}.git" rev-parse master; }
sd_tip() { hgit --git-dir="${W}/mirrors/github/templateflow.git" rev-parse master; }
pointer() { hgit --git-dir="${W}/mirrors/github/templateflow.git" rev-parse "master:${TPL}"; }
root_renames() { hgit --git-dir="${W}/mirrors/github/templateflow.git" show master:renames.tsv 2> /dev/null || true; }
# Random content for file $1 (its checksum is what S3 must serve)
content() { head -c "${2:-4000}" /dev/urandom > "${W}/src/$1"; }
md5() { md5sum < "${W}/src/$1" | cut -d' ' -f1; }
etag() {
    local hdr
    hdr=$(curl -sI "http://127.0.0.1:${S3_PORT}/templateflow/${TPL}/${1//+/%2B}" | tr -d '\r')
    [[ "${hdr}" == "HTTP/1.1 200"* ]] || { echo missing; return; }
    sed -n 's/^etag: "\(.*\)"$/\1/Ip' <<< "${hdr}"
}
serves() { [[ "$(etag "$1")" == "$(md5 "$2")" ]]; }
absent() { [[ "$(etag "$1")" == missing ]]; }
logged() { grep -q -- "$2" "${W}/runs/$1.log"; }
# S3's version history under the template: "<time>\t<put|delete>\t<path>" lines, oldest first
s3_history() {
    box << 'EOF' | LC_ALL=C sort
for kind in Versions:put DeleteMarkers:delete; do
    aws s3api list-object-versions --bucket templateflow --prefix tpl-Test/ \
        --query "${kind%%:*}[].[LastModified,Key]" --output text |
        awk -F'\t' -v k="${kind#*:}" 'NF == 2 { sub(/^tpl-Test\//, "", $2); print $1 "\t" k "\t" $2 }'
done
EOF
}
# How many object versions and delete markers S3 holds under another template's prefix
other_versions() {
    box << 'EOF'
aws s3api list-object-versions --bucket templateflow --prefix tpl-Other/ --output text \
    --query 'sum([length(Versions || `[]`), length(DeleteMarkers || `[]`)])'
EOF
}
# How many object versions and delete markers S3 holds under prefix $1
versions() {
    box << EOF
aws s3api list-object-versions --bucket templateflow --prefix $(printf %q "$1") --output text \
    --query 'sum([length(Versions || \`[]\`), length(DeleteMarkers || \`[]\`)])'
EOF
}
# The remote.log lines naming a remote s3, in the template's git-annex branch on GitHub and on GIN
s3_lines() {
    hgit --git-dir="${W}/mirrors/github/${TPL}.git" show git-annex:remote.log | grep ' name=s3 ' || true
    hgit -C "${W}/mirrors/gin/templateflow/${TPL}" show git-annex:remote.log | grep ' name=s3 ' || true
}
# One S3 remote, on GitHub and GIN, with the parameters of CLAUDE.md and without public=
new_s3_remote() {
    local line p
    mapfile -t lines < <(s3_lines | sort -u)
    (( ${#lines[@]} == 1 )) || return 1
    line=" ${lines[0]} "
    [[ "${line}" != *" public="* ]] || return 1
    for p in type=S3 encryption=none bucket=templateflow exporttree=yes versioning=yes \
        partsize=1GiB "fileprefix=${TPL}/" publicurl=https://templateflow.s3.amazonaws.com/ \
        autoenable=true; do
        [[ "${line}" == *" ${p} "* ]] || return 1
    done
}
# HEAD paths ($@) on S3 until poll_stop, as "<epoch seconds> <path> <HTTP status>" lines
poll_start() {
    rm -f "${W}/runs/poll" "${W}/runs/poll.stop"
    while [[ ! -e "${W}/runs/poll.stop" ]]; do
        for p in "$@"; do
            printf '%s %s %s\n' "$(date +%s.%N)" "${p}" \
                "$(curl -s -o /dev/null -I -w '%{http_code}' "http://127.0.0.1:${S3_PORT}/templateflow/${TPL}/${p}")"
        done
    done >> "${W}/runs/poll" &
    poller=$!
}
poll_stop() { touch "${W}/runs/poll.stop"; wait "${poller}"; }
# Seconds path $1 was missing in the poll: from its first failed HEAD to the next success
missing_for() {
    awk -v p="$1" '$2 == p && $3 != 200 && !s { s = $1 }
        $2 == p && $3 == 200 && s { printf "%.1f", $1 - s; done = 1; exit }
        END { if (!s) print "0 (never seen missing)"; else if (!done) print "? (still missing)" }' "${W}/runs/poll"
}
# When path $2 was first removed in history file $1, and when it was uploaded next
removal() {
    awk -F'\t' -v p="$2" '$3 == p && $2 == "delete" && !d { d = $1 }
        $3 == p && $2 == "put" && d { print d, $1; exit }' "$1"
}
# Whether each changed path ($2 ...) was removed after the last upload of the new files (whose
# names match $1) in the history of the last run
removed_last() {
    local last p d
    last=$(awk -F'\t' -v re="$1" '$2 == "put" && $3 ~ re { t = $1 } END { print t }' "${history}")
    for p in "${@:2}"; do
        read -r d _ <<< "$(removal "${history}" "${p}")"
        [[ -n "${d}" && -n "${last}" && ! "${d}" < "${last}" ]] || return 1
    done
}
check() {
    if "${@:2}"; then
        echo "  ok    $1"
    else
        echo "  FAIL  $1"
        failures=$((failures + 1))
    fi
}

# Run a bash script (read from stdin) in the action's image, as the template's maintainer
box() {
    docker run --rm -i --network "${NET}" -v "${HERE}:/harness:ro" -v "${W}/mirrors:/mirrors" \
        -v "${W}/src:/src:ro" -e GIT_CONFIG_SYSTEM=/harness/gitconfig -e PATH="${STUBPATH}" \
        -e AWS_ACCESS_KEY_ID=test -e AWS_SECRET_ACCESS_KEY=test -e AWS_ENDPOINT_URL=http://s3:5000 \
        -e GIT_AUTHOR_NAME=Maintainer -e GIT_AUTHOR_EMAIL=maintainer@example.invalid \
        -e GIT_COMMITTER_NAME=Maintainer -e GIT_COMMITTER_EMAIL=maintainer@example.invalid \
        --entrypoint bash "${IMG}" -euo pipefail -s
}

# Commit the work tree, then push the content to GIN and the branches to GIN and GitHub
change() {
    {
        printf 'cd %q\n' "${WORK}"
        cat
        echo 'git annex add -q . > /dev/null; git add -A'
        printf 'git commit -q -m %q\n' "$1"
        echo 'git fetch -q --all; git annex merge -q'
        echo 'git annex copy -q --to gin --not --in gin . > /dev/null'
        # Copying to a local repository also commits to its git-annex branch
        echo 'git fetch -q --all; git annex merge -q'
        echo 'git push -q gin master git-annex; git push -q github master git-annex'
    } | box
}

# Run the action on the tip of GitHub's master; its exit code goes to $rc
act() {
    local start=${SECONDS}
    mkdir -p "${W}/runs/$1"
    rc=0
    docker run --rm --network "${NET}" -v "${HERE}:/harness:ro" -v "${W}/mirrors:/mirrors" \
        -v "${W}/runs/$1:/work" -w /work \
        -e GIT_CONFIG_SYSTEM=/harness/gitconfig -e PATH="${STUBPATH}" \
        -e GITHUB_REPOSITORY="templateflow/${TPL}" -e GITHUB_REF_NAME=master \
        -e GITHUB_SHA="$(gh_tip)" -e GITHUB_RUN_ID="$1" \
        -e SECRET_KEY=dummy -e AWS_ACCESS_KEY_ID=test -e AWS_SECRET_ACCESS_KEY=test \
        -e AWS_ENDPOINT_URL=http://s3:5000 -e S3_BASE_URL=http://s3:5000/templateflow \
        -e S3_REMOTE_PARAMS="host=s3 port=5000 protocol=http requeststyle=path" \
        "${IMG}" Harness harness@example.invalid > "${W}/runs/$1.log" 2>&1 || rc=$?
    echo "== $1 (exit ${rc}, $((SECONDS - start)) s; log: ${W}/runs/$1.log)"
}

# Fixture -----------------------------------------------------------------------------------
echo "Creating the template, its GIN and GitHub repositories, the bucket and the superdataset ..."
for f in t1w mask xfm cohort xfm2; do content "${f}"; done
printf 'index\tname\n1\tA\n' > "${W}/src/dseg"
box << 'EOF'
aws s3api create-bucket --bucket templateflow --region us-east-1 > /dev/null
aws s3api put-bucket-versioning --bucket templateflow --versioning-configuration Status=Enabled
# Public reads, as on AWS (moto needs s3:HeadObject, which AWS grants with s3:GetObject;
# moto also accepts unsigned writes, which AWS refuses, but the action signs every request)
aws s3api put-bucket-policy --bucket templateflow --policy '{"Version": "2012-10-17", "Statement": [{"Effect": "Allow", "Principal": "*", "Action": ["s3:GetObject", "s3:HeadObject", "s3:ListBucket"], "Resource": ["arn:aws:s3:::templateflow", "arn:aws:s3:::templateflow/*"]}]}'
mkdir -p /mirrors/github /mirrors/gin/templateflow
git init -q /mirrors/work
cd /mirrors/work
printf '* annex.backend=MD5E\n**/.git* annex.largefiles=nothing\n*.tsv annex.largefiles=nothing\n*.json annex.largefiles=nothing\n' > .gitattributes
git annex init -q maintainer
echo '{"Name": "Test"}' > template_description.json
cp /src/dseg tpl-Test_dseg.tsv
cp /src/t1w tpl-Test_res-1_T1w.nii.gz
cp /src/mask tpl-Test_res-1_desc-brain_mask.nii.gz
cp /src/xfm tpl-Test_from-Other_xfm.h5
mkdir sub
cp /src/cohort sub/tpl-Test_cohort-1_T1w.nii.gz
git annex add -q . > /dev/null
git add -A
git commit -q -m initial
git annex initremote -q s3 type=S3 bucket=templateflow exporttree=yes versioning=yes \
    fileprefix=tpl-Test/ host=s3 port=5000 protocol=http requeststyle=path encryption=none autoenable=true
# GIN: non-bare, detached so that pushes to master are accepted, with all the content
git clone -q /mirrors/work /mirrors/gin/templateflow/tpl-Test
(cd /mirrors/gin/templateflow/tpl-Test && git annex init -q gin && git annex get -q . && git checkout -q --detach)
git remote add gin /mirrors/gin/templateflow/tpl-Test
git fetch -q gin
# As on every template (DataLad's as-common-datasrc): a git special remote named gin-src at
# GIN's public URL. git-annex matches the location against a remote's URL after insteadOf
# rewriting, so this one is recorded without the test's git config.
git remote add gin-public https://gin.g-node.org/templateflow/tpl-Test
git config remote.gin-public.annex-uuid "$(git -C /mirrors/gin/templateflow/tpl-Test config annex.uuid)"
GIT_CONFIG_SYSTEM=/dev/null git annex initremote -q gin-src type=git \
    location=https://gin.g-node.org/templateflow/tpl-Test autoenable=true
git remote remove gin-public
git clone -q --bare /mirrors/work /mirrors/github/tpl-Test.git
git remote add github /mirrors/github/tpl-Test.git
git fetch -q --all
# The superdataset, with a renames.tsv row of another template that must survive
git init -q /tmp/superdataset
cd /tmp/superdataset
printf '[submodule "tpl-Test"]\n\tpath = tpl-Test\n\turl = https://github.com/templateflow/tpl-Test\n' > .gitmodules
printf 'old_path\tnew_path\ntpl-Other/a.nii.gz\ttpl-Other/b.nii.gz\n' > renames.tsv
git add .gitmodules renames.tsv
git update-index --add --cacheinfo "160000,$(git -C /mirrors/work rev-parse HEAD),tpl-Test"
git commit -q -m superdataset
git clone -q --bare /tmp/superdataset /mirrors/github/templateflow.git
EOF

# Steps -------------------------------------------------------------------------------------
act 1-first-export
check "succeeds" test "${rc}" -eq 0
check "exports the template" eval 'serves tpl-Test_res-1_T1w.nii.gz t1w && serves tpl-Test_from-Other_xfm.h5 xfm && serves sub/tpl-Test_cohort-1_T1w.nii.gz cohort && serves tpl-Test_dseg.tsv dseg'
check "updates the superdataset" test "$(pointer)" = "$(gh_tip)"

change "rename three files" << 'EOF'
git mv tpl-Test_from-Other_xfm.h5 tpl-Test_from-Other_mode-image_xfm.h5
git mv tpl-Test_dseg.tsv tpl-Test_seg-x_dseg.tsv
mkdir cohort-1
git mv sub/tpl-Test_cohort-1_T1w.nii.gz cohort-1/tpl-Test_cohort-1_res-1_T1w.nii.gz
printf 'old_path\tnew_path\n' > .renames.tsv
printf 'tpl-Test_from-Other_xfm.h5\ttpl-Test_from-Other_mode-image_xfm.h5\n' >> .renames.tsv
printf 'tpl-Test_dseg.tsv\ttpl-Test_seg-x_dseg.tsv\n' >> .renames.tsv
printf 'sub/tpl-Test_cohort-1_T1w.nii.gz\tcohort-1/tpl-Test_cohort-1_res-1_T1w.nii.gz\n' >> .renames.tsv
EOF
act 2-renames
check "succeeds" test "${rc}" -eq 0
check "serves the new names" eval 'serves tpl-Test_from-Other_mode-image_xfm.h5 xfm && serves tpl-Test_seg-x_dseg.tsv dseg && serves cohort-1/tpl-Test_cohort-1_res-1_T1w.nii.gz cohort'
check "keeps the old names" eval 'serves tpl-Test_from-Other_xfm.h5 xfm && serves tpl-Test_dseg.tsv dseg && serves sub/tpl-Test_cohort-1_T1w.nii.gz cohort'
check "records the renames in the superdataset" eval '[[ "$(root_renames | grep -c "^tpl-Test/")" == 3 ]] && root_renames | grep -q "^tpl-Other/a.nii.gz"'
check "updates the superdataset" test "$(pointer)" = "$(gh_tip)"

act 3-again
check "a second run succeeds" test "${rc}" -eq 0
check "re-uploads nothing" eval '! logged 3-again "Re-uploading"'

change "delete the mask without recording it" << 'EOF'
git rm -q tpl-Test_res-1_desc-brain_mask.nii.gz
EOF
before=$(pointer)
act 4-unrecorded-deletion
check "fails" test "${rc}" -ne 0
check "says why" logged 4-unrecorded-deletion "not recorded in .renames.tsv: tpl-Test_res-1_desc-brain_mask.nii.gz"
check "keeps serving the mask" serves tpl-Test_res-1_desc-brain_mask.nii.gz mask
check "leaves the superdataset alone" test "$(pointer)" = "${before}"

change "record the deletion" << 'EOF'
printf 'tpl-Test_res-1_desc-brain_mask.nii.gz\tn/a\n' >> .renames.tsv
EOF
act 5-deletion
check "succeeds" test "${rc}" -eq 0
check "keeps serving the deleted mask" serves tpl-Test_res-1_desc-brain_mask.nii.gz mask
check "records it as n/a" eval 'root_renames | grep -q "^tpl-Test/tpl-Test_res-1_desc-brain_mask.nii.gz	n/a$"'

change "new content for the renamed transform" << 'EOF'
git annex unlock tpl-Test_from-Other_mode-image_xfm.h5
cp /src/xfm2 tpl-Test_from-Other_mode-image_xfm.h5
EOF
act 6-new-content
check "succeeds" test "${rc}" -eq 0
check "the new name serves the new content" serves tpl-Test_from-Other_mode-image_xfm.h5 xfm2
check "so does the old name" serves tpl-Test_from-Other_xfm.h5 xfm2

change "purge the mask, rename the T1w and purge its old name" << 'EOF'
sed -i 's#^\(tpl-Test_res-1_desc-brain_mask.nii.gz\)\tn/a$#\1\tpurge#' .renames.tsv
git mv tpl-Test_res-1_T1w.nii.gz tpl-Test_res-2_T1w.nii.gz
printf 'tpl-Test_res-1_T1w.nii.gz\tpurge\n' >> .renames.tsv
EOF
act 7-purge
check "succeeds" test "${rc}" -eq 0
check "removes the purged files" eval 'absent tpl-Test_res-1_desc-brain_mask.nii.gz && absent tpl-Test_res-1_T1w.nii.gz'
check "serves the new name" serves tpl-Test_res-2_T1w.nii.gz t1w

change "restore both (as for the 25.0.1 transforms)" << 'EOF'
sed -i -e 's#^\(tpl-Test_res-1_desc-brain_mask.nii.gz\)\tpurge$#\1\tn/a#' \
       -e 's#^\(tpl-Test_res-1_T1w.nii.gz\)\tpurge$#\1\ttpl-Test_res-2_T1w.nii.gz#' .renames.tsv
EOF
act 8-restore
check "succeeds" test "${rc}" -eq 0
check "serves the old T1w name again" serves tpl-Test_res-1_T1w.nii.gz t1w
check "serves the deleted mask again, from the history" serves tpl-Test_res-1_desc-brain_mask.nii.gz mask
check "the superdataset has every row" test "$(root_renames | LC_ALL=C sort)" = "$(LC_ALL=C sort << 'EOF'
old_path	new_path
tpl-Other/a.nii.gz	tpl-Other/b.nii.gz
tpl-Test/sub/tpl-Test_cohort-1_T1w.nii.gz	tpl-Test/cohort-1/tpl-Test_cohort-1_res-1_T1w.nii.gz
tpl-Test/tpl-Test_dseg.tsv	tpl-Test/tpl-Test_seg-x_dseg.tsv
tpl-Test/tpl-Test_from-Other_xfm.h5	tpl-Test/tpl-Test_from-Other_mode-image_xfm.h5
tpl-Test/tpl-Test_res-1_T1w.nii.gz	tpl-Test/tpl-Test_res-2_T1w.nii.gz
tpl-Test/tpl-Test_res-1_desc-brain_mask.nii.gz	n/a
EOF
)"

# A migration: new files, and files changed in place (as CHANGES, README.md and the template
# description), which must keep their old content on S3 until the new files are uploaded
for i in $(seq -w 1 20); do content "new${i}"; done
content t1w2
printf '{"Name": "Test", "Version": 2}\n' > "${W}/src/desc2"
change "twenty new files, the description and the T1w changed in place" << 'EOF'
for i in $(seq -w 1 20); do cp "/src/new${i}" "tpl-Test_desc-n${i}_mask.nii.gz"; done
cp /src/desc2 template_description.json
git annex unlock tpl-Test_res-2_T1w.nii.gz
cp /src/t1w2 tpl-Test_res-2_T1w.nii.gz
EOF
s3_history > "${W}/runs/history-before"
poll_start template_description.json tpl-Test_res-2_T1w.nii.gz tpl-Test_res-1_T1w.nii.gz
act 9-changed-files
poll_stop
history="${W}/runs/9-changed-files.history"
s3_history | LC_ALL=C comm -13 "${W}/runs/history-before" - > "${history}"
changed=(template_description.json tpl-Test_res-2_T1w.nii.gz tpl-Test_res-1_T1w.nii.gz)
check "succeeds" test "${rc}" -eq 0
check "serves the new files" eval 'serves tpl-Test_desc-n01_mask.nii.gz new01 && serves tpl-Test_desc-n20_mask.nii.gz new20'
check "serves the changed files (the old T1w name too)" eval 'serves template_description.json desc2 && serves tpl-Test_res-2_T1w.nii.gz t1w2 && serves tpl-Test_res-1_T1w.nii.gz t1w2'
check "removes the changed files after uploading the new ones" removed_last '^tpl-Test_desc-n[0-9]+_mask' "${changed[@]}"
check "deletes nothing at the new paths (AWS would add delete markers)" eval '! logged 9-changed-files "Re-uploading to S3: tpl-Test_desc-n"'
for p in "${changed[@]}"; do echo "        ${p} was missing from S3 for $(missing_for "${p}") s"; done

# GIN's git-annex branch brings back remotes named s3, as on tpl-MNIColin27 (2026-12-08): a dead
# one, and a live one with public=yes (AWS refuses its ACLs; moto accepts them, so the checks
# look at which remote exported)
box << 'EOF'
cd /mirrors/gin/templateflow/tpl-Test
remote=$(git show git-annex:remote.log)
good=$(awk '/ name=s3 / { print $1 }' <<< "${remote}")
ts=$(date +%s)
{ printf '%s\n' "${remote}"
  for u in 00000000-0000-4000-8000-00000000dead 00000000-0000-4000-8000-0000000000ac; do
      grep "^${good} " <<< "${remote}" | sed "s/^${good} /${u} /; s/ timestamp=[0-9.]*s$/ public=yes timestamp=${ts}s/"
  done
} > /tmp/remote.log
{ git show git-annex:trust.log 2> /dev/null || true
  echo "00000000-0000-4000-8000-00000000dead X timestamp=${ts}s"
} > /tmp/trust.log
export GIT_INDEX_FILE=/tmp/annex.index
git read-tree git-annex
git update-index --add --cacheinfo "100644,$(git hash-object -w /tmp/remote.log),remote.log"
git update-index --add --cacheinfo "100644,$(git hash-object -w /tmp/trust.log),trust.log"
git update-ref refs/heads/git-annex "$(git commit-tree "$(git write-tree)" -p git-annex -m 'old remotes')"
EOF
content mask2
change "a new mask" << 'EOF'
cp /src/mask2 tpl-Test_res-2_desc-brain_mask.nii.gz
EOF
act 10-stale-remotes
check "succeeds" test "${rc}" -eq 0
check "warns" logged 10-stale-remotes "Several live special remotes are named s3"
check "exports the new mask" serves tpl-Test_res-2_desc-brain_mask.nii.gz mask2
check "exports with the remote without public=yes" eval '! hgit --git-dir="${W}/mirrors/github/${TPL}.git" show git-annex:export.log | grep -q -e 00000000dead -e 0000000000ac'

content xfm3
change "the s3 remote is marked dead" << 'EOF'
git annex dead "$(git config remote.s3.annex-uuid)" > /dev/null
cp /src/xfm3 tpl-Test_from-Third_xfm.h5
EOF
before=$(pointer)
act 11-only-public
check "fails" test "${rc}" -ne 0
check "says why" logged 11-only-public "Expected one live special remote named s3 without public=yes"
check "changes nothing" eval 'absent tpl-Test_from-Third_xfm.h5 && serves tpl-Test_res-2_desc-brain_mask.nii.gz mask2 && [[ "$(pointer)" == "${before}" ]]'

change "an invalid table" << 'EOF'
printf 'template_description.json\tn/a\ngone.nii.gz\tnowhere.nii.gz\n../up\tpurge\n' >> .renames.tsv
EOF
before=$(pointer)
act 12-invalid-table
check "fails" test "${rc}" -ne 0
check "lists every problem" eval 'logged 12-invalid-table "is still in the template" && logged 12-invalid-table "is not a file of the template" && logged 12-invalid-table "invalid old_path"'
check "changes nothing" eval 'serves tpl-Test_res-1_T1w.nii.gz t1w2 && [[ "$(pointer)" == "${before}" ]]'

# A remote.log line merged from another template that shares the remote's UUID (as
# tpl-MNI152NLin2009bAsym and tpl-onavg do) gives it that template's prefix
box << 'EOF2'
cd /mirrors/gin/templateflow/tpl-Test
remote=$(git show git-annex:remote.log)
good=$(awk '/ fileprefix=tpl-Test\// && / name=s3 / && !/ public=/ { print $1 }' <<< "${remote}" | head -n 1)
{ printf '%s\n' "${remote}"
  grep "^${good} " <<< "${remote}" | tail -n 1 | sed "s| fileprefix=tpl-Test/ | fileprefix=tpl-Other/ |; s/ timestamp=[0-9.]*s$/ timestamp=$(date +%s)s/"
} > /tmp/remote.log
export GIT_INDEX_FILE=/tmp/annex.index
git read-tree git-annex
git update-index --add --cacheinfo "100644,$(git hash-object -w /tmp/remote.log),remote.log"
git update-ref refs/heads/git-annex "$(git commit-tree "$(git write-tree)" -p git-annex -m 'merged from another template')"
EOF2
change "the s3 remote is back, and the table is valid again" << 'EOF2'
git annex semitrust "$(git config remote.s3.annex-uuid)" > /dev/null
git show HEAD~1:.renames.tsv > .renames.tsv
EOF2
before=$(pointer)
act 13-other-prefix
check "fails" test "${rc}" -ne 0
check "says why" logged 13-other-prefix "has fileprefix=tpl-Other/, not tpl-Test/"
check "changes nothing" eval 'absent tpl-Test_from-Third_xfm.h5 && [[ "$(pointer)" == "${before}" ]]'
check "writes nothing under tpl-Other/" test "$(other_versions)" = 0

# The fix the action suggests
change "the s3 remote gets its prefix back" << 'EOF2'
git annex enableremote "$(git config remote.s3.annex-uuid)" fileprefix=tpl-Test/ > /dev/null
echo restored > restored.txt
EOF2
act 14-prefix-restored
check "succeeds" test "${rc}" -eq 0
check "exports what the failed run left" serves tpl-Test_from-Third_xfm.h5 xfm3
check "updates the superdataset" test "$(pointer)" = "$(gh_tip)"

# New templates, as the intake leaves them: on GitHub and GIN, with gin-src, without a remote
# named s3, and not in the superdataset (the intake's MRG pull request adds them later)
TPL=tpl-New
WORK=/mirrors/new
content new-t1w
content new-mask
box << 'EOF'
new_template() {
    local t=$1 w=$2
    git init -q "${w}"
    cd "${w}"
    printf '* annex.backend=MD5E\n**/.git* annex.largefiles=nothing\n*.json annex.largefiles=nothing\n' > .gitattributes
    git annex init -q contributor
    echo "{\"Name\": \"${t}\"}" > template_description.json
    cp /src/new-t1w "${t}_res-1_T1w.nii.gz"
    git annex add -q . > /dev/null
    git add -A
    git commit -q -m initial
    git clone -q "${w}" "/mirrors/gin/templateflow/${t}"
    (cd "/mirrors/gin/templateflow/${t}" && git annex init -q gin && git annex get -q . && git checkout -q --detach)
    git remote add gin "/mirrors/gin/templateflow/${t}"
    git fetch -q gin
    git remote add gin-public "https://gin.g-node.org/templateflow/${t}"
    git config remote.gin-public.annex-uuid "$(git -C "/mirrors/gin/templateflow/${t}" config annex.uuid)"
    GIT_CONFIG_SYSTEM=/dev/null git annex initremote -q gin-src type=git \
        location="https://gin.g-node.org/templateflow/${t}" autoenable=true
    git remote remove gin-public
    git fetch -q gin
    git annex merge -q
    git push -q gin master git-annex
    git clone -q --bare "${w}" "/mirrors/github/${t}.git"
    git remote add github "/mirrors/github/${t}.git"
    git fetch -q --all
}
new_template tpl-New /mirrors/new
new_template tpl-NoGin /mirrors/nogin
# A GIN repository that is gone (or was never created)
rm -rf /mirrors/gin/templateflow/tpl-NoGin
EOF
sd_before=$(sd_tip)
act 15-new-template
check "succeeds" test "${rc}" -eq 0
check "creates the S3 remote as CLAUDE.md says, on GitHub and GIN" new_s3_remote
check "exports the template" eval 'serves tpl-New_res-1_T1w.nii.gz new-t1w && [[ "$(etag template_description.json)" != missing ]]'
check "writes no annex-uuid object" absent annex-uuid
check "records the export" eval 'hgit --git-dir="${W}/mirrors/github/${TPL}.git" show git-annex:export.log | grep -q "$(s3_lines | head -n 1 | cut -d" " -f1)"'
check "skips the superdataset, saying why" eval 'logged 15-new-template "tpl-New is not in the superdataset: its update is skipped" && [[ "$(sd_tip)" == "${sd_before}" ]]'

change "a mask for the new template" << 'EOF'
cp /src/new-mask tpl-New_res-1_desc-brain_mask.nii.gz
EOF
act 16-new-template-again
check "succeeds" test "${rc}" -eq 0
check "keeps its one S3 remote" new_s3_remote
check "does not create another" eval '! logged 16-new-template-again "is a new template"'
check "exports the new file" serves tpl-New_res-1_desc-brain_mask.nii.gz new-mask
check "skips the superdataset again" eval 'logged 16-new-template-again "is not in the superdataset" && [[ "$(sd_tip)" == "${sd_before}" ]]'

TPL=tpl-NoGin
act 17-missing-gin
check "fails" test "${rc}" -ne 0
check "says why" logged 17-missing-gin "No GIN repo"
check "creates no S3 remote" eval '[[ -z "$(hgit --git-dir="${W}/mirrors/github/${TPL}.git" show git-annex:remote.log | grep " name=s3 ")" ]]'
check "writes nothing to S3" test "$(versions tpl-NoGin/)" = 0
check "leaves the superdataset alone" test "$(sd_tip)" = "${sd_before}"

echo
echo "${failures} failed check(s)"
exit "${failures}"
