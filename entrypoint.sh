#!/bin/bash
set -euo pipefail

: "${SECRET_KEY:?SECRET_KEY (SSH private key) is not set}"
: "${AWS_ACCESS_KEY_ID:?AWS_ACCESS_KEY_ID is not set}"
: "${AWS_SECRET_ACCESS_KEY:?AWS_SECRET_ACCESS_KEY is not set}"

TPL="${GITHUB_REPOSITORY##*/}"
BRANCH="${GITHUB_REF_NAME}"
SHA="${GITHUB_SHA}"

git config --global user.name "$1"
git config --global user.email "$2"

# GIN answers 403 to HTTPS requests from GitHub runners: route every GIN URL over SSH
git config --global url."git@gin.g-node.org:/".insteadOf "https://gin.g-node.org/"

# Create ~/.ssh folder
mkdir -p /root/.ssh
chmod 700 /root/.ssh

# Add github and gin.g-node.org as trusted hosts
ssh-keyscan -H github.com | install -m 600 /dev/stdin /root/.ssh/known_hosts
ssh-keyscan -H gin.g-node.org >> /root/.ssh/known_hosts

# Start ssh agent
eval "$(ssh-agent -s)"

# Clear all existing identities
ssh-add -D

# Add key to ssh agent
ssh-add - <<< "${SECRET_KEY}"

# Push the git-annex branch, merging in whatever landed on the remote meanwhile
push_annex_branch() {
    for _ in 1 2 3; do
        git push "$1" git-annex && return 0
        git fetch "$1"
        git annex merge
    done
    return 1
}

S3_URL="https://templateflow.s3.amazonaws.com/${TPL}"

# Whether the S3 object for a checked-out file holds the same content.
# Multipart uploads have no MD5 ETag, so those are compared by size.
s3_matches() {
    local hdr etag
    hdr=$(curl -sfI "${S3_URL}/${1//+/%2B}" | tr -d '\r') || return 1
    etag=$(sed -n 's/^etag: "\(.*\)"$/\1/Ip' <<< "${hdr}")
    if [[ "${etag}" == *-* ]]; then
        [[ "$(sed -n 's/^content-length: //Ip' <<< "${hdr}")" == "$(stat -L -c %s "$1")" ]]
    else
        [[ "${etag}" == "$(md5sum < "$1" | cut -d' ' -f1)" ]]
    fi
}

# git-annex refuses to replace or remove an exported file whose key has no S3 version ID logged
has_version_id() {
    local log
    # shellcheck disable=SC2016
    log=$(git annex examinekey --format='${hashdirlower}${key}.log.rmet' "$1")
    grep -q "${S3_UUID}" <<< "$(git cat-file -p "git-annex:${log}" 2> /dev/null)"
}

# Key under which git-annex exports a file (non-annexed files are exported as GIT--<blob sha>)
export_key() {
    git annex lookupkey "$1" 2> /dev/null || echo "GIT--$(git rev-parse "HEAD:$1")"
}

# Same, for a blob of any tree: <mode> <blob sha>. Annexed files are symlinks or pointer files
# whose target ends in /annex/objects/.../<key>.
blob_key() {
    local target=""
    if (( $(git cat-file -s "$2") < 1024 )); then
        target=$(git cat-file blob "$2" | tr -d '\0')
    fi
    if [[ "${target}" == */annex/objects/* && "${target}" != *[[:space:]]* ]]; then
        echo "${target##*/}"
    else
        echo "GIT--$2"
    fi
}

# Newest record of each repository that exported to the s3 remote, as lines of
# "<timestamp>s <repository uuid>:<s3 uuid> <exported tree> [<incompletely exported tree> ...]"
s3_export_records() {
    git show git-annex:export.log 2> /dev/null | awk -v to=":${S3_UUID}" '
        substr($2, length($2) - length(to) + 1) == to {
            t = $1; sub(/s$/, "", t)
            if (!($2 in ts) || t + 0 > ts[$2] + 0) { ts[$2] = t; rec[$2] = $0 }
        }
        END { for (p in rec) print rec[p] }'
}

# Record that nothing (the empty tree) is exported to s3, by adding to export.log a newer record
# for each repository in the given records. git-annex then exports to s3 as if for the first time.
reset_s3_export_records() {
    local ts blob idx tree parent commit
    ts=$(printf '%s\n' "$@" | awk -v now="$(date +%s)" '
        { t = $1; sub(/s$/, "", t); if (t + 0 > max) max = t + 0 }
        END { printf "%.0f", (max >= now + 0 ? int(max) + 1 : now) }')
    blob=$( { git show git-annex:export.log | awk 1
              printf '%s\n' "$@" | awk -v ts="${ts}s" '{ print ts, $2, "4b825dc642cb6eb9a060e54bf8d69288fbee4904" }'
            } | git hash-object -w --stdin)
    # Commit with a separate index: git-annex rereads its branch when it finds it was changed
    idx="$(git rev-parse --absolute-git-dir)/export-reset.index"
    GIT_INDEX_FILE="${idx}" git read-tree git-annex
    GIT_INDEX_FILE="${idx}" git update-index --cacheinfo "100644,${blob},export.log"
    tree=$(GIT_INDEX_FILE="${idx}" git write-tree)
    rm -f "${idx}"
    parent=$(git rev-parse git-annex)
    commit=$(git commit-tree "${tree}" -p "${parent}" -m "reset export records of s3")
    git update-ref refs/heads/git-annex "${commit}" "${parent}"
}

echo "Cloning template ${TPL} at ${SHA} ..."
git clone "git@github.com:templateflow/${TPL}.git" "${TPL}"
cd "${TPL}"
git checkout -B "${BRANCH}" "${SHA}"
# Auto-enables the gin-src and s3 special remotes
git annex init "templateflow/actions-template run ${GITHUB_RUN_ID:-local}"

echo "Configuring g-Node/GIN remote ..."
if ! grep -q ' name=gin-src ' <<< "$(git show git-annex:remote.log)"; then
    git annex initremote gin-src type=git autoenable=true \
        location="https://gin.g-node.org/templateflow/${TPL}"
fi
git fetch gin-src
git annex merge

echo "Retrieving annexed content ..."
git annex enableremote s3
git annex get .

echo "Pushing to g-Node/GIN ..."
git annex copy --to gin-src --not --in gin-src .
git push gin-src "${BRANCH}"

echo "Exporting to S3 bucket ..."
S3_UUID=$(git config remote.s3.annex-uuid)
NEW_TREE=$(git rev-parse "${BRANCH}^{tree}")

# git-annex first removes or replaces the files of the tree recorded as exported that changed,
# and refuses to touch one whose key has no S3 version ID. Several recorded trees (left by a run
# that failed before exporting) are a conflict, which it resolves by removing every file, and
# incompletely exported trees make it remove temporary files. In any of these cases, record
# that nothing is exported and remove the files no longer in the template ourselves.
mapfile -t records < <(s3_export_records)
mapfile -t old_trees < <(printf '%s\n' "${records[@]}" | awk 'NF { print $3 }' | sort -u)
mapfile -t incomplete_trees < <(printf '%s\n' "${records[@]}" | awk '{ for (i = 4; i <= NF; i++) print $i }' | sort -u)
reset=0
if (( ${#old_trees[@]} > 1 || ${#incomplete_trees[@]} > 0 )); then
    reset=1
elif (( ${#old_trees[@]} == 1 )); then
    if git cat-file -e "${old_trees[0]}^{tree}" 2> /dev/null; then
        while IFS= read -r -d '' meta && IFS= read -r -d '' f; do
            read -r mode _ sha _ <<< "${meta#:}"
            [[ "${mode}" == 160000 ]] && continue
            has_version_id "$(blob_key "${mode}" "${sha}")" || { reset=1; break; }
        done < <(git diff-tree -r -z --no-renames --diff-filter=DMT "${old_trees[0]}" "${NEW_TREE}")
    else
        reset=1
    fi
fi
if (( reset )); then
    echo "Resetting the export records of s3 (exported trees: ${old_trees[*]}; incomplete: ${incomplete_trees[*]:-none}) ..."
    reset_s3_export_records "${records[@]}"
    declare -A removed=()
    for t in "${old_trees[@]}" "${incomplete_trees[@]}"; do
        if ! git cat-file -e "${t}^{tree}" 2> /dev/null; then
            echo "WARNING: tree ${t} is not in the repository; S3 objects of files it has and ${BRANCH} lacks are left in place"
            continue
        fi
        while IFS= read -r -d '' meta && IFS= read -r -d '' f; do
            read -r mode _ sha _ <<< "${meta#:}"
            [[ "${mode}" == 160000 ]] && continue
            # A key with no S3 version ID cannot be retrieved from S3 once its file is removed
            key=$(blob_key "${mode}" "${sha}")
            has_version_id "${key}" || git annex setpresentkey "${key}" "${S3_UUID}" 0
            [[ -n "${removed[${f}]:-}" ]] && continue
            removed["${f}"]=1
            curl -sfI "${S3_URL}/${f//+/%2B}" > /dev/null || continue
            echo "Removing from S3: ${f}"
            aws s3api delete-object --region us-east-1 --bucket templateflow --key "${TPL}/${f}" > /dev/null
        done < <(git diff-tree -r -z --no-renames --diff-filter=D "${t}" "${NEW_TREE}")
    done
fi

# git-annex takes any object already at an export path as current, whatever its content
# (e.g. when export records were lost), and logs no version ID for it. Delete such objects
# and mark their keys absent from S3, so that the export uploads them and logs version IDs.
mapfile -d '' files < <(git ls-files -z)
for f in "${files[@]}"; do
    key=$(export_key "${f}")
    s3_matches "${f}" && has_version_id "${key}" && continue
    echo "Re-uploading to S3: ${f}"
    aws s3api delete-object --region us-east-1 --bucket templateflow --key "${TPL}/${f}" > /dev/null
    git annex setpresentkey "${key}" "${S3_UUID}" 0
done
git annex export "${BRANCH}" --to s3 && exported=1 || exported=0

# Publish the export and location records (also after a partial export),
# or clones won't know what S3 and GIN hold
echo "Pushing git-annex branch ..."
push_annex_branch gin-src
push_annex_branch origin

echo "Verifying S3 export ..."
stale=()
for f in "${files[@]}"; do
    s3_matches "${f}" || stale+=("${f}")
done
if (( ${#stale[@]} )); then
    printf 'S3 object does not match the checkout: %s\n' "${stale[@]}"
    exit 1
fi
(( exported )) || { echo "git annex export failed"; exit 1; }
cd ..

echo "Updating super-dataset ..."
git clone git@github.com:templateflow/templateflow.git superdataset
cd superdataset
for _ in 1 2 3; do
    CURRENT=$(git rev-parse "HEAD:${TPL}")
    # Never move the pointer backwards if a later run already advanced it
    if git -C "../${TPL}" merge-base --is-ancestor "${SHA}" "${CURRENT}"; then
        echo "Super-dataset already points at ${CURRENT}, which contains ${SHA}."
        exit 0
    fi
    git update-index --cacheinfo "160000,${SHA},${TPL}"
    git commit -m "update(${TPL}): template action"
    git push origin HEAD && exit 0
    git fetch origin
    git reset --hard "@{u}"
done
exit 1
