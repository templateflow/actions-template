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

# S3_BASE_URL (and AWS_ENDPOINT_URL, read by the AWS CLI) only change for offline tests
S3_URL="${S3_BASE_URL:-https://templateflow.s3.amazonaws.com}/${TPL}"
RENAMES=.renames.tsv

# MD5 and size of the content of a key: "<md5> <size>"
key_md5_size() {
    local f
    if [[ "$1" =~ ^MD5E?-s([0-9]+)--([0-9a-f]{32}) ]]; then
        echo "${BASH_REMATCH[2]} ${BASH_REMATCH[1]}"
    elif [[ "$1" == GIT--* ]]; then
        echo "$(git cat-file blob "${1#GIT--}" | md5sum | cut -d' ' -f1) $(git cat-file -s "${1#GIT--}")"
    else
        f=$(git annex contentlocation "$1") || return 1
        echo "$(md5sum < "${f}" | cut -d' ' -f1) $(stat -L -c %s "${f}")"
    fi
}

# Headers of the S3 object at a path of the export tree ($1). A 4xx (no such object) returns 1
# at once; no answer, 429 and 5xx are retried (four attempts, 2, 4 and 8 s apart), then return 2,
# so that one network error is not taken for a missing or stale object. curl writes the status even when
# the transfer then fails (e.g. a timeout after "200" but before the ETag), so a failed curl
# counts as no answer, whatever the status says.
s3_head() {
    local out code try rc
    for try in 1 2 3 4; do
        rc=0
        out=$(curl -sI --max-time 60 -w '\n%{http_code}' "${S3_URL}/${1//+/%2B}") || rc=$?
        out=${out//$'\r'/}
        code=${out##*$'\n'}
        (( rc == 0 )) || code=000
        case "${code:-000}" in
            2??) printf '%s\n' "${out%$'\n'*}"; return 0 ;;
            000 | 429 | 5??) ;;
            *) return 1 ;;
        esac
        (( try < 4 )) && sleep $(( 2 ** try ))
    done
    echo "No answer from S3 for ${1} (HTTP ${code:-000}) after 4 attempts" >&2
    return 2
}

# Delete the S3 objects at paths of the export tree ($@), up to 1000 in one request (written to a
# file: 1000 paths can exceed the length of one command-line argument)
s3_delete() {
    local batch json p out request
    request="$(git rev-parse --absolute-git-dir)/s3-delete.json"
    while (( $# )); do
        batch=("${@:1:1000}")
        shift "${#batch[@]}"
        json=""
        for p in "${batch[@]}"; do
            p=${p//\\/\\\\}
            json+="{\"Key\": \"${TPL}/${p//\"/\\\"}\"},"
        done
        printf '{"Objects": [%s], "Quiet": true}\n' "${json%,}" > "${request}"
        out=$(aws s3api delete-objects --region us-east-1 --bucket templateflow --output json \
            --delete "file://${request}") || return 1
        [[ "${out}" != *'"Errors"'* ]] || { echo "S3 did not delete every object: ${out}" >&2; return 1; }
    done
    rm -f "${request}"
}

# Whether the S3 object at a path of the export tree ($1) holds the content of its key ($2):
# 0 if it does, 1 if not, 2 if there is no object, 3 if S3 did not answer. Multipart uploads have
# no MD5 ETag, so those are compared by size.
s3_matches() {
    local hdr etag md5 size rc=0
    hdr=$(s3_head "$1") || rc=$?
    (( rc == 0 )) || return $(( rc + 1 ))
    read -r md5 size <<< "$(key_md5_size "$2")" || return 1
    etag=$(sed -n 's/^etag: "\(.*\)"$/\1/Ip' <<< "${hdr}")
    if [[ "${etag}" == *-* ]]; then
        [[ "$(sed -n 's/^content-length: //Ip' <<< "${hdr}")" == "${size}" ]]
    else
        [[ "${etag}" == "${md5}" ]]
    fi
}

# Every path of a tree with its export key, as NUL-separated "<path>\t<key>" records
tree_keys() {
    local meta f mode sha
    while IFS= read -r -d '' meta && IFS= read -r -d '' f; do
        read -r mode _ sha <<< "${meta}"
        [[ "${mode}" == 160000 ]] && continue
        printf '%s\t%s\0' "${f}" "$(blob_key "${mode}" "${sha}")"
    done < <(git ls-tree -r -z "$1" | sed -z 's/\t/\x00/')
}

# A path that may be written in .renames.tsv: relative, no empty, dot or hidden parts
valid_path() {
    [[ "$1" =~ ^[A-Za-z0-9_+-][A-Za-z0-9_.+-]*(/[A-Za-z0-9_+-][A-Za-z0-9_.+-]*)*$ ]]
}

# The rows of the .renames.tsv of commit $1, as "<old_path>\t<new_path>" lines. Fails, listing
# every problem, if the table is not valid. new_path is a path of the commit, "n/a" (deleted,
# still served) or "purge" (deleted, removed from S3); old_path is no longer in the commit.
read_renames() {
    local n=0 errors=0 line old new extra
    declare -A seen=()
    git cat-file -e "$1:${RENAMES}" 2> /dev/null || return 0
    while IFS= read -r line || [[ -n "${line}" ]]; do
        line=${line%$'\r'}
        n=$((n + 1))
        if (( n == 1 )); then
            [[ "${line}" == $'old_path\tnew_path' ]] && continue
            echo "${RENAMES}:1: the header must be 'old_path<TAB>new_path'" >&2
            return 1
        fi
        [[ -z "${line}" ]] && continue
        IFS=$'\t' read -r old new extra <<< "${line}"
        if [[ -z "${old}" || -z "${new}" || -n "${extra}" ]]; then
            echo "${RENAMES}:${n}: expected two tab-separated columns" >&2
            errors=$((errors + 1)); continue
        fi
        if ! valid_path "${old}"; then
            echo "${RENAMES}:${n}: invalid old_path '${old}'" >&2
            errors=$((errors + 1))
        elif [[ -n "${seen[${old}]:-}" ]]; then
            echo "${RENAMES}:${n}: '${old}' is listed twice" >&2
            errors=$((errors + 1))
        elif git cat-file -e "$1:${old}" 2> /dev/null; then
            echo "${RENAMES}:${n}: '${old}' is still in the template" >&2
            errors=$((errors + 1))
        fi
        seen["${old}"]=1
        if [[ "${new}" != n/a && "${new}" != purge ]] \
            && [[ "$(git cat-file -t "$1:${new}" 2> /dev/null)" != blob ]]; then
            echo "${RENAMES}:${n}: '${new}' is not a file of the template (write n/a or purge for a deletion)" >&2
            errors=$((errors + 1))
        fi
        printf '%s\t%s\n' "${old}" "${new}"
    done < <(git cat-file blob "$1:${RENAMES}")
    (( errors == 0 )) || { echo "${RENAMES} has ${errors} problem(s)" >&2; return 1; }
}

# The tree to export: the tree of commit $1, plus each old path of the rows read from stdin,
# with the current content of its new path (renames) or its last content (n/a). Purged paths
# are left out, so that git annex export removes them.
export_tree() {
    local idx old new entry mode sha c tree
    idx="$(git rev-parse --absolute-git-dir)/export-tree.index"
    GIT_INDEX_FILE="${idx}" git read-tree "$1"
    while IFS=$'\t' read -r old new; do
        case "${new}" in
            purge) continue ;;
            n/a)
                # Its last version: the newest commit that touched the path and still has it.
                # --full-history, because merges can hide the commits of a side branch.
                entry=""
                while read -r c && [[ -z "${entry}" ]]; do
                    entry=$(git ls-tree "${c}" -- "${old}")
                done < <(git rev-list --full-history "$1" -- "${old}")
                ;;
            *) entry=$(git ls-tree "$1" -- "${new}") ;;
        esac
        if [[ -z "${entry}" ]]; then
            echo "${RENAMES}: no earlier version of '${old}' in the history of ${1:0:7}" >&2
            rm -f "${idx}"
            return 1
        fi
        read -r mode _ sha _ <<< "${entry}"
        GIT_INDEX_FILE="${idx}" git update-index --add --cacheinfo "${mode},${sha},${old}"
    done
    tree=$(GIT_INDEX_FILE="${idx}" git write-tree)
    rm -f "${idx}"
    echo "${tree}"
}

# Rewrite the superdataset's renames.tsv (in the current directory) with the rows of this
# template read from file $1, prefixed with the template's directory, and stage it.
update_root_renames() {
    local rows
    rows=$(
        { [[ -f renames.tsv ]] && tail -n +2 renames.tsv | awk -F'\t' -v p="${TPL}/" 'index($1, p) != 1'
          awk -F'\t' -v OFS='\t' -v p="${TPL}/" \
              '{ print p $1, ($2 == "n/a" || $2 == "purge") ? $2 : p $2 }' "$1"
        } | LC_ALL=C sort -u
    )
    if [[ -n "${rows}" ]]; then
        printf 'old_path\tnew_path\n%s\n' "${rows}" > renames.tsv
        git add renames.tsv
    elif [[ -f renames.tsv ]]; then
        git rm -q renames.tsv
    fi
}

# git-annex refuses to replace or remove an exported file whose key has no S3 version ID logged
has_version_id() {
    local log
    # shellcheck disable=SC2016
    log=$(git annex examinekey --format='${hashdirlower}${key}.log.rmet' "$1")
    grep -q "${S3_UUID}" <<< "$(git cat-file -p "git-annex:${log}" 2> /dev/null)"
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

# The live special remotes named s3, as lines of "<uuid> <public>" (public: the value of public=,
# or - when unset): the newest remote.log line of each UUID, without the UUIDs whose newest
# trust.log line marks them dead (X). There should be one (CLAUDE.md), but merging GIN's git-annex
# branch can bring back a remote.log line that the 2025-11 cleanup forgot. On 2026-12-08
# tpl-MNIColin27 got back a 2022 remote named s3 with public=yes, dead since the cleanup;
# `git annex enableremote s3` chose it all the same, removed the changed files from S3, and every
# upload failed ("The bucket does not allow ACLs").
live_s3_remotes() {
    # A missing log is empty (under set -e, a failed git show would end the group early)
    { { git show git-annex:trust.log 2> /dev/null || true; } | sed 's/^/trust /'
      { git show git-annex:remote.log 2> /dev/null || true; } | sed 's/^/remote /'
    } | awk '
        function stamp(   i, t) {
            for (i = 3; i <= NF; i++) if ($i ~ /^timestamp=/) {
                t = substr($i, 11); sub(/s$/, "", t); return t + 0
            }
            return 0
        }
        $1 == "trust" {
            t = stamp(); if (!($2 in tt) || t >= tt[$2]) { tt[$2] = t; level[$2] = $3 }
        }
        $1 == "remote" {
            t = stamp(); if (!($2 in rt) || t >= rt[$2]) { rt[$2] = t; line[$2] = $0 }
        }
        END {
            for (u in line) {
                if (level[u] == "X") continue
                n = split(line[u], f, " "); name = ""; type = ""; pub = "-"
                for (i = 3; i <= n; i++) {
                    if (f[i] ~ /^name=/) name = substr(f[i], 6)
                    else if (f[i] ~ /^type=/) type = substr(f[i], 6)
                    else if (f[i] ~ /^public=/) pub = substr(f[i], 8)
                }
                if (name == "s3" && type == "S3") print u, pub
            }
        }'
}

# The value of field $2 (such as fileprefix) in the newest remote.log line of UUID $1, or nothing
# when that line does not set it: the configuration git-annex uses for the remote
remote_field() {
    { git show git-annex:remote.log 2> /dev/null || true; } | awk -v u="$1" -v k="$2=" '
        $1 != u { next }
        {
            t = 0; v = ""
            for (i = 2; i <= NF; i++) {
                if ($i ~ /^timestamp=/) { t = substr($i, 11); sub(/s$/, "", t); t += 0 }
                else if (index($i, k) == 1) v = substr($i, length(k) + 1)
            }
            if (!seen || t >= best) { seen = 1; best = t; value = v }
        }
        END { print value }'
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
GIN_URL="https://gin.g-node.org/templateflow/${TPL}"
no_gin() {
    echo "No GIN repo: git could not read ${GIN_URL}. Each template needs a repository" \
        "under the templateflow organization on GIN, with its git history and annexed" \
        "content (the intake creates it for a new template)." >&2
    exit 1
}
if ! grep -q ' name=gin-src ' <<< "$(git show git-annex:remote.log)"; then
    git annex initremote gin-src type=git autoenable=true location="${GIN_URL}" || no_gin
fi
git fetch gin-src || no_gin
git annex merge

# A new template has no submodule in the superdataset (the intake's MRG pull request adds it)
# and no remote named s3, live or dead: create its S3 remote. Any other template without a
# usable S3 remote stops below.
echo "Reading the superdataset ..."
sd_head="$(git rev-parse --absolute-git-dir)/superdataset-head"
git clone -q --depth 1 --no-checkout git@github.com:templateflow/templateflow.git "${sd_head}"
submodule=$(git -C "${sd_head}" ls-tree HEAD -- "${TPL}")
rm -rf "${sd_head}"
if [[ -z "${submodule}" ]] && ! grep -q ' name=s3 ' <<< "$(git show git-annex:remote.log)"; then
    echo "${TPL} is a new template (not in the superdataset, no remote named s3): creating its S3 remote ..."
    # partsize: S3 takes at most 5 GB in one upload, and some templates have larger files.
    # S3_REMOTE_PARAMS only changes for offline tests (the test server's host, port and protocol)
    # shellcheck disable=SC2086
    git annex initremote s3 type=S3 encryption=none bucket=templateflow exporttree=yes \
        versioning=yes partsize=1GiB "fileprefix=${TPL}/" \
        publicurl=https://templateflow.s3.amazonaws.com/ autoenable=true ${S3_REMOTE_PARAMS:-}
    # git-annex 8 writes the remote's UUID to ${TPL}/annex-uuid, even for an export remote
    # (later versions do not), and no other template has that object: remove it
    if s3_head annex-uuid > /dev/null; then
        aws s3api delete-object --region us-east-1 --bucket templateflow --key "${TPL}/annex-uuid" > /dev/null
    fi
fi

# Old S3 keys of renamed and deleted files stay: they are exported along with the template
echo "Reading ${RENAMES} ..."
RENAME_ROWS="$(git rev-parse --absolute-git-dir)/renames.rows"
read_renames "${SHA}" > "${RENAME_ROWS}"
EXPORT_TREE=$(export_tree "${SHA}" < "${RENAME_ROWS}")
echo "$(wc -l < "${RENAME_ROWS}") old path(s) recorded; export tree ${EXPORT_TREE}"

echo "Retrieving annexed content ..."
# Enable the S3 remote by UUID: with several remotes named s3, `enableremote s3` may pick any of
# them, dead ones included (git-annex 8.20210803)
mapfile -t s3_remotes < <(live_s3_remotes)
private=()
shown=none
for r in "${s3_remotes[@]}"; do
    [[ "${r#* }" == yes ]] || private+=("${r%% *}")
    [[ "${r#* }" == - ]] && r=${r%% *} || r="${r%% *} (public=${r#* })"
    [[ "${shown}" == none ]] && shown=${r} || shown="${shown}, ${r}"
done
if (( ${#private[@]} != 1 )); then
    echo "Expected one live special remote named s3 without public=yes (the bucket refuses ACLs);" \
        "found: ${shown}. Rename the others (git annex renameremote UUID NAME)" \
        "and mark them dead (git annex dead UUID)." >&2
    exit 1
fi
S3_UUID=${private[0]}
if (( ${#s3_remotes[@]} > 1 )); then
    echo "::warning::Several live special remotes are named s3 (${shown}); using" \
        "${S3_UUID}, the one without public=yes. Rename the others (git annex renameremote" \
        "UUID NAME) and mark them dead (git annex dead UUID)."
fi
# git-annex exports under the remote's fileprefix, but this script checks and deletes the objects
# under ${TPL}/. A remote with another template's prefix writes into that template's folder, as
# tpl-onavg once did into tpl-MNI152NLin2009bAsym/ (templateflow/templateflow#186). These two
# still share one remote UUID, with a prefix each, so a remote.log line merged from one into the
# other brings the wrong prefix back.
s3_prefix=$(remote_field "${S3_UUID}" fileprefix)
if [[ "${s3_prefix}" != "${TPL}/" ]]; then
    echo "The S3 remote ${S3_UUID} has fileprefix=${s3_prefix:-(unset)}, not ${TPL}/." \
        "If it is this template's remote, run git annex enableremote ${S3_UUID}" \
        "fileprefix=${TPL}/ and push the git-annex branch to GitHub and GIN." >&2
    exit 1
fi
git annex enableremote "${S3_UUID}"
if [[ "$(git config remote.s3.annex-uuid)" != "${S3_UUID}" ]]; then
    echo "The git remote s3 is not ${S3_UUID} after enableremote" >&2
    exit 1
fi
git annex get --branch "${EXPORT_TREE}"

echo "Pushing to g-Node/GIN ..."
git annex copy --to gin-src --not --in gin-src .
git push gin-src "${BRANCH}"

echo "Exporting to S3 bucket ..."

# git-annex first removes or replaces the files of the tree recorded as exported that changed,
# and refuses to touch one whose key has no S3 version ID. Several recorded trees (left by a run
# that failed before exporting) are a conflict, which it resolves by removing every file, and
# incompletely exported trees make it remove temporary files. In any of these cases, record
# that nothing is exported and remove the files no longer in the template ourselves.
mapfile -t records < <(s3_export_records)
mapfile -t old_trees < <(printf '%s\n' "${records[@]}" | awk 'NF { print $3 }' | sort -u)
mapfile -t incomplete_trees < <(printf '%s\n' "${records[@]}" | awk '{ for (i = 4; i <= NF; i++) print $i }' | sort -u)

# Released clients list every exported path: only paths recorded as purged may leave S3
unrecorded=()
for t in "${old_trees[@]}"; do
    git cat-file -e "${t}^{tree}" 2> /dev/null || continue
    while IFS= read -r -d '' f; do
        awk -F'\t' -v f="${f}" '$1 == f && $2 == "purge" { found = 1 } END { exit !found }' \
            "${RENAME_ROWS}" || unrecorded+=("${f}")
    done < <(git diff-tree -r -z --no-renames --name-only --diff-filter=D "${t}" "${EXPORT_TREE}")
done
if (( ${#unrecorded[@]} )); then
    printf 'Removed from the template but not recorded in %s: %s\n' "${RENAMES}" "${unrecorded[@]}"
    echo "Add a row for each (old_path, then the new path, n/a to keep serving a deleted file, or purge to remove it from S3)."
    exit 1
fi

reset=0
if (( ${#old_trees[@]} > 1 || ${#incomplete_trees[@]} > 0 )); then
    reset=1
elif (( ${#old_trees[@]} == 1 )); then
    if git cat-file -e "${old_trees[0]}^{tree}" 2> /dev/null; then
        while IFS= read -r -d '' meta && IFS= read -r -d '' f; do
            read -r mode _ sha _ <<< "${meta#:}"
            [[ "${mode}" == 160000 ]] && continue
            has_version_id "$(blob_key "${mode}" "${sha}")" || { reset=1; break; }
        done < <(git diff-tree -r -z --no-renames --diff-filter=DMT "${old_trees[0]}" "${EXPORT_TREE}")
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
            echo "WARNING: tree ${t} is not in the repository; S3 objects of files it has and the export tree lacks are left in place"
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
            s3_head "${f}" > /dev/null || continue
            echo "Removing from S3: ${f}"
            aws s3api delete-object --region us-east-1 --bucket templateflow --key "${TPL}/${f}" > /dev/null
        done < <(git diff-tree -r -z --no-renames --diff-filter=D "${t}" "${EXPORT_TREE}")
    done
fi

# A file changed in place is missing from S3 from the removal of its old content until the
# upload of the new: with one export, until its turn among all the new files (tpl-NMT31Sym,
# 2026-12-10: CHANGES, LICENSE and README.md for ten minutes). So the export runs twice when the
# template changed files that S3 serves: the first export (of the "staging tree") uploads the new
# files while the changed ones keep their old content, the second only replaces the changed ones.
# A changed file keeps its old content only if S3 holds it with a version ID (git-annex refuses
# to replace it otherwise); if not, it is replaced in the first export, as with one export.
declare -A old_entries=()
if (( ${#old_trees[@]} == 1 )) && git cat-file -e "${old_trees[0]}^{tree}" 2> /dev/null; then
    while IFS= read -r -d '' meta && IFS= read -r -d '' f; do
        read -r mode new_mode sha _ <<< "${meta#:}"
        [[ "${mode}" == 160000 || "${new_mode}" == 160000 ]] && continue
        old_entries["${f}"]="${mode} ${sha}"
    done < <(git diff-tree -r -z --no-renames --diff-filter=MT "${old_trees[0]}" "${EXPORT_TREE}")
fi

# git-annex takes any object already at an export path as current, whatever its content
# (e.g. when export records were lost), and logs no version ID for it. Delete such objects
# and mark their keys absent from S3, so that the export uploads them and logs version IDs.
# Keys at paths with no object (new files) are marked absent too (git-annex skips a path that
# it records as exported, even if the object is gone). Both in batches: one AWS CLI call per
# path took ten minutes for the 949 paths of tpl-NMT31Sym's migration (2026-12-10).
mapfile -d '' entries < <(tree_keys "${EXPORT_TREE}")
kept=()
stale=()
absent=()
missing=0
for e in "${entries[@]}"; do
    f=${e%$'\t'*}; key=${e##*$'\t'}
    if [[ -n "${old_entries[${f}]:-}" ]]; then
        read -r mode sha <<< "${old_entries[${f}]}"
        old_key=$(blob_key "${mode}" "${sha}")
        if s3_matches "${f}" "${old_key}" && has_version_id "${old_key}"; then
            kept+=("${mode},${sha},${f}")
            continue
        fi
    fi
    rc=0
    s3_matches "${f}" "${key}" || rc=$?
    (( rc == 0 )) && has_version_id "${key}" && continue
    absent+=("${key}")
    if (( rc == 2 )); then
        missing=$((missing + 1))
    else
        echo "Re-uploading to S3: ${f}"
        stale+=("${f}")
    fi
done
echo "${missing} path(s) of the export tree have no S3 object yet; ${#stale[@]} stale object(s) to delete"
if (( ${#absent[@]} )); then
    printf "%s ${S3_UUID} 0\n" "${absent[@]}" | git annex setpresentkey --batch > /dev/null
fi
(( ${#stale[@]} == 0 )) || s3_delete "${stale[@]}"

staging_tree=${EXPORT_TREE}
if (( ${#kept[@]} )); then
    idx="$(git rev-parse --absolute-git-dir)/staging-tree.index"
    GIT_INDEX_FILE="${idx}" git read-tree "${EXPORT_TREE}"
    for k in "${kept[@]}"; do
        GIT_INDEX_FILE="${idx}" git update-index --cacheinfo "${k}"
    done
    staging_tree=$(GIT_INDEX_FILE="${idx}" git write-tree)
    rm -f "${idx}"
    echo "Exporting the new files first; ${#kept[@]} changed file(s) keep their old content on S3 until then: ${kept[*]##*,}"
fi
exported=0
if git annex export "${staging_tree}" --to s3; then
    if [[ "${staging_tree}" == "${EXPORT_TREE}" ]]; then
        exported=1
    else
        # git-annex removes one path per old key, and takes the object at any other path with that
        # key (a renamed file and its old name) for the new content: remove them all first
        echo "Replacing the ${#kept[@]} changed file(s) ..."
        s3_delete "${kept[@]##*,}" && git annex export "${EXPORT_TREE}" --to s3 && exported=1
    fi
fi

# Publish the export and location records (also after a partial export),
# or clones won't know what S3 and GIN hold
echo "Pushing git-annex branch ..."
push_annex_branch gin-src
push_annex_branch origin

echo "Verifying S3 export ..."
stale=()
for e in "${entries[@]}"; do
    s3_matches "${e%$'\t'*}" "${e##*$'\t'}" || stale+=("${e%$'\t'*}")
done
if (( ${#stale[@]} )); then
    printf 'S3 object does not match the export tree: %s\n' "${stale[@]}"
    exit 1
fi
(( exported )) || { echo "git annex export failed"; exit 1; }
cd ..

echo "Updating super-dataset ..."
git clone git@github.com:templateflow/templateflow.git superdataset
cd superdataset
for _ in 1 2 3; do
    if ! CURRENT=$(git rev-parse -q --verify "HEAD:${TPL}"); then
        echo "::notice::${TPL} is not in the superdataset: its update is skipped." \
            "The intake's MRG pull request on templateflow/templateflow registers a new template."
        exit 0
    fi
    # Never move the pointer backwards if a later run already advanced it
    if git -C "../${TPL}" merge-base --is-ancestor "${SHA}" "${CURRENT}"; then
        echo "Super-dataset already points at ${CURRENT}, which contains ${SHA}."
        exit 0
    fi
    git update-index --cacheinfo "160000,${SHA},${TPL}"
    update_root_renames "${RENAME_ROWS}"
    git commit -m "update(${TPL}): template action"
    git push origin HEAD && exit 0
    git fetch origin
    git reset --hard "@{u}"
done
exit 1
