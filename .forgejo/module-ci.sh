#!/usr/bin/env bash
# KernelSU module release pipeline (build and release steps of .forgejo/workflows/module-release.yml).
#
#   module-ci.sh build <workdir>    no forge token: check that main holds upstream, build
#                                   the zip of the dispatched commit (the build runs as an
#                                   unprivileged user)
#   module-ci.sh release <workdir>  forge token: compare the zip with the dispatched commit,
#                                   version + updateJson into the zip,
#                                   draft -> upload -> download back and verify ->
#                                   publish -> commit update.json
# The release step runs this script and the config as fetched from the dispatched
# commit, never the copies in the build workspace. A failure before publish (also a run
# ended by TERM or HUP)
# deletes the draft once the forge confirms it is still one (a lost reply to the
# draft request is logged instead). Upstream is never merged here: it is merged and
# reviewed in main by hand, and the build refuses while upstream has commits that the
# dispatched commit does not hold.
#
# Per-repo settings: .forgejo/module-ci.conf (sourced shell)
#   UPSTREAM_URL, UPSTREAM_BRANCH   upstream that main must already hold ("" = none)
#   ZIP_PREFIX                      release zip name prefix
#   VERSION_CODE_FLOOR              lowest versionCode allowed to release
#   VERSION_CODE_OFFSET             added to the built versionCode (default 0); a result not above
#                                   the versionCode that UPDATE_JSON_PATH in main publishes or
#                                   the highest one of a published release is raised to one
#                                   above the higher of the two
#   UPDATE_JSON_PATH                update.json path in main (default .forgejo/update.json)
#   CHANGELOG_PATH                  changelog file in the tree ("" = none); its section headed
#                                   "... after <last released version>" goes into the release body
#   PACK_PATHS                      files and folders of the zip, separated by blanks: build() packs
#                                   them, the release compares the zip with them in the commit
#   build()                         runs in the tree, leaves the module zip at "$OUT/module.zip"
set -euo pipefail
# git has no timeout of its own: a fetch/clone/push whose server stops sending fails after
# 60 s below 1 KiB/s instead of holding the runner until the job timeout (values set by the
# caller are kept)
export GIT_HTTP_LOW_SPEED_LIMIT="${GIT_HTTP_LOW_SPEED_LIMIT:-1024}" GIT_HTTP_LOW_SPEED_TIME="${GIT_HTTP_LOW_SPEED_TIME:-60}"

# bash hands environment entries whose names are no shell identifier (X-TOKEN=...) to every child
# and cannot unset them: release mode starts once more with those entries removed (names only, never
# values, in argv); MCI_ENV_CLEAN stops a second round
if [ "${1:-}" = release ] && [ -z "${MCI_ENV_CLEAN:-}" ]; then
    MCI_UNSET=()
    while IFS= read -r -d '' e; do
        [[ "${e%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || MCI_UNSET+=("--unset=${e%%=*}")
    done < "/proc/$$/environ"
    [ "${#MCI_UNSET[@]}" -eq 0 ] || exec env "${MCI_UNSET[@]}" MCI_ENV_CLEAN=1 "$BASH" "$0" "$@"
fi
MODE="${1:?mode}"; WORK="$(cd "${2:?workdir}" && pwd)"
: "${SERVER_URL:?}" "${REPOSITORY:?}" "${BASE_SHA:?}"
BUILD_UID=1000
OUT="$WORK/.ci-out"
export GIT_AUTHOR_NAME="Ivan Angelov" GIT_AUTHOR_EMAIL="ivangotoy@gmail.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
# first value of a key; the reader takes all its input (head -n1 would leave sed to die of SIGPIPE
# under pipefail on a key with many lines: status 141, no error line)
prop_get() { sed -n "s/^$1=//p" "$2" | sed -n 1p | tr -d '\r'; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
jget() { python3 -I -c 'import json,sys;d=json.load(sys.stdin)
for k in sys.argv[1].split("."): d=d[int(k)] if k.isdigit() else d[k]
print(d)' "$1"; }
# release_list_vc - the highest "versionCode N" line (module-ci.sh writes it into every release
# body) of the published (non-draft) releases in a release list on stdin, 0 when none has one;
# fails on anything but a JSON list
release_list_vc() {
    python3 -I -c 'import json, re, sys
d = json.load(sys.stdin)
if not isinstance(d, list):
    sys.exit("not a release list")
vc = 0
for r in d:
    if not isinstance(r, dict) or r.get("draft"):
        continue
    for m in re.finditer(r"^versionCode ([0-9]+)[ \t\r]*$", re.split(r"\r?\n[ \t]*\r?\n", r.get("body") or "", maxsplit=1)[0], re.M):
        vc = max(vc, int(m.group(1)))
print(vc)'
}
pack_paths() { (cd "$WORK" && zip -qr9 -X "$OUT/module.zip" "$@" -x '*/.gitkeep'); }
load_conf() {
    UPSTREAM_URL="" UPSTREAM_BRANCH="" ZIP_PREFIX="${REPOSITORY#*/}" VERSION_CODE_FLOOR=0 VERSION_CODE_OFFSET=0
    UPDATE_JSON_PATH=".forgejo/update.json" CHANGELOG_PATH="" PACK_PATHS=""
    . "$1"
}

if [ "$MODE" = build-user ]; then
    # unprivileged part of the build step
    cd "$WORK"; load_conf .forgejo/module-ci.conf
    build
    exit 0
fi

if [ "$MODE" = build ]; then
    cd "$WORK"; load_conf .forgejo/module-ci.conf
    rm -rf "$OUT"; mkdir -p "$OUT"
    git checkout -q -B main "$BASE_SHA"
    printf '.ci-out/\n.ci-home/\n' >> .git/info/exclude
    DESC=""
    if [ -n "$UPSTREAM_URL" ]; then
        # upstream code reaches a release only through a reviewed push to main, never by a
        # merge made here
        log "checking $UPSTREAM_URL $UPSTREAM_BRANCH"
        # the full name: git takes a tag of the short name before the branch
        git fetch -q "$UPSTREAM_URL" "refs/heads/$UPSTREAM_BRANCH"
        UP_SHA="$(git rev-parse FETCH_HEAD)"
        UP_NAME="${UPSTREAM_URL#https://github.com/}"; UP_NAME="${UP_NAME%.git}"
        git merge-base --is-ancestor "$UP_SHA" HEAD \
            || die "upstream has new commits: merge and review them in main first (upstream ${UP_SHA:0:12})"
        log "upstream $UP_SHA already merged"
        DESC="$UP_NAME@$UPSTREAM_BRANCH ${UP_SHA:0:12}"
    fi
    mkdir -p "$WORK/.ci-home"
    chown -R "$BUILD_UID:$BUILD_UID" "$WORK" "$OUT"
    # The runner's file-command files (act creates them 0666) set the environment and PATH of every
    # later step, the Release step with the token included: the build user cannot write them, and
    # they must hold the same content once its processes are gone
    FC_SAVE="$(mktemp -d)"
    for v in GITHUB_ENV GITHUB_PATH; do
        f="${!v:-}"
        [ -n "$f" ] || continue
        [ -f "$f" ] && [ ! -L "$f" ] || die "$v ($f) is not a regular file"
        log "$v $(stat -c '%a %U' "$f"): locked for the build"
        chmod go-w "$f"
        cp "$f" "$FC_SAVE/$v"
    done
    log "building $BASE_SHA as uid $BUILD_UID"
    # nothing the build user started outlives the build step: finished, failed or ended by a signal
    # With the "--": the kill of procps-ng 4.0.4 (Ubuntu) refuses "-9 -1"
    trap 'setpriv --reuid="$BUILD_UID" --regid="$BUILD_UID" --clear-groups kill -9 -- -1 || true' EXIT
    # The build user gets exactly the variables below. The signing secrets go by environment only,
    # never as argv (an `env -i NAME=value` argv is readable in /proc by other local users): take
    # the export off every other variable (not unset: the caller may export a name this script uses,
    # such as WORK, OUT or BUILD_UID), export these with the builtin, and let env(1) drop by name
    # whatever bash cannot un-export (names that are not identifiers, exported functions).
    (   keep=" PATH JAVA_HOME JAVA_HOME_21 JAVA_HOME_26 SIGN_KEYSTORE_B64 SIGN_KEY_ALIAS SIGN_STORE_PASSWORD SIGN_KEY_PASSWORD SERVER_URL REPOSITORY BASE_SHA GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME "
        drop=()
        for v in $(compgen -e); do
            case "$keep" in *" $v "*) ;; *) export -n "$v" 2>/dev/null || drop+=(-u "$v") ;; esac
        done
        while IFS= read -r -d '' e; do
            [[ "${e%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || drop+=(-u "${e%%=*}")
        done < "/proc/$BASHPID/environ"
        export PATH GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME HOME="$WORK/.ci-home" LANG=C.UTF-8 GRADLE_USER_HOME=/ci/gradle \
            JAVA_HOME="${JAVA_HOME:-}" JAVA_HOME_21="${JAVA_HOME_21:-}" JAVA_HOME_26="${JAVA_HOME_26:-}" \
            ANDROID_HOME=/opt/android-sdk ANDROID_SDK_ROOT=/opt/android-sdk \
            SIGN_KEYSTORE_B64="${SIGN_KEYSTORE_B64:-}" SIGN_KEY_ALIAS="${SIGN_KEY_ALIAS:-}" \
            SIGN_STORE_PASSWORD="${SIGN_STORE_PASSWORD:-}" SIGN_KEY_PASSWORD="${SIGN_KEY_PASSWORD:-}" \
            SERVER_URL="$SERVER_URL" REPOSITORY="$REPOSITORY" BASE_SHA="$BASE_SHA" OUT="$OUT"
        exec env ${drop[@]+"${drop[@]}"} setpriv --reuid="$BUILD_UID" --regid="$BUILD_UID" --clear-groups \
            bash "$WORK/.forgejo/module-ci.sh" build-user "$WORK"
    ) || build_rc=$?
    # the build user's processes end before this root half touches its files again
    kill_rc=0
    setpriv --reuid="$BUILD_UID" --regid="$BUILD_UID" --clear-groups kill -9 -- -1 || kill_rc=$?
    # a changed file fails this step, so no later step runs with what the build wrote there
    for v in GITHUB_ENV GITHUB_PATH; do
        [ -e "$FC_SAVE/$v" ] || continue
        f="${!v}"
        [ -f "$f" ] && [ ! -L "$f" ] && cmp -s "$FC_SAVE/$v" "$f" || die "the build changed $v: nothing is released"
    done
    rm -rf "$FC_SAVE"
    [ "${build_rc:-0}" = 0 ] || die "build failed"
    [ "$kill_rc" = 0 ] || die "cannot end the processes of the build user (exit $kill_rc): the next step would run beside them"
    # .ci-out belongs to the build user: no link in it is followed as root
    [ -d "$OUT" ] && [ ! -L "$OUT" ] || die "$OUT is not a directory"
    [ -f "$OUT/module.zip" ] || die "build left no $OUT/module.zip"
    rm -f "$OUT/desc"
    printf '%s\n' "$DESC" > "$OUT/desc"
    log "build done"
    exit 0
fi

[ "$MODE" = release ] || die "unknown mode $MODE"
: "${RELEASE_TOKEN:?}" "${RUN_NUMBER:?}"
# the token stays an unexported shell variable: RELEASE_TOKEN is in no child's environment (curl,
# git, python3, unzip); only the git that git_auth() runs gets its value, as a GIT_CONFIG_* entry
# the forge's automatic token (FORGEJO_TOKEN, GITHUB_TOKEN, in every step's environment) is not used
# here at all and is in no child's environment either: every *TOKEN* variable loses its export
for v in $(compgen -e); do case "$v" in *TOKEN*) export -n "$v" ;; esac; done
API="$SERVER_URL/api/v1/repos/$REPOSITORY"
# The token never goes into argv: curl reads the header from a 0600 file that is removed
# on exit, git gets it through GIT_CONFIG_* environment variables
AUTH_DIR="$(mktemp -d)"
trap 'rm -rf "$AUTH_DIR"' EXIT
AUTH_H="$AUTH_DIR/header"
(umask 077; printf 'Authorization: token %s\n' "$RELEASE_TOKEN" > "$AUTH_H")
auth() { printf 'Authorization: token %s' "$RELEASE_TOKEN"; }
# Only reads are retried: a retried POST/PATCH/DELETE can repeat a change the forge made. A read
# goes to a file, which curl starts again on every try, and then to stdout: on a pipe the error
# body of a failed try would come before the answer of the retry.
api() {
    local m="$1" p="$2" rc=0; shift 2
    case "$m" in
        GET|HEAD)
            rm -f "$AUTH_DIR/reply"
            curl -sS --connect-timeout 30 --max-time 600 --fail-with-body --retry 3 -X "$m" -H "@$AUTH_H" \
                -o "$AUTH_DIR/reply" "$@" "$API$p" || rc=$?
            cat "$AUTH_DIR/reply" 2>/dev/null || true
            return "$rc" ;;
    esac
    curl -sS --connect-timeout 30 --max-time 600 --fail-with-body -X "$m" -H "@$AUTH_H" "$@" "$API$p"
}
http_code() { curl -sS --connect-timeout 30 --max-time 600 -o /dev/null -w '%{http_code}' -H "@$AUTH_H" "$API$1"; }
git_auth() {
    (n="${GIT_CONFIG_COUNT:-0}"
     export GIT_CONFIG_COUNT=$((n + 1)) "GIT_CONFIG_KEY_$n=http.extraHeader" "GIT_CONFIG_VALUE_$n=$(auth)"
     git "$@")
}

REL="$(pwd)/rel"
rm -rf "$REL"; mkdir -p "$REL"
git_auth clone -q --branch main "$SERVER_URL/$REPOSITORY.git" "$REL/repo"
cd "$REL/repo"
git cat-file -e "$BASE_SHA^{commit}" && git merge-base --is-ancestor "$BASE_SHA" HEAD || die "base $BASE_SHA not in main"
git show "$BASE_SHA:.forgejo/module-ci.conf" > "$REL/module-ci.conf"
load_conf "$REL/module-ci.conf"

# build results are data owned by the build user: regular files only, checked before use.
# The release is the dispatched commit: no commit id is read from the build.
regular() { [ -f "$1" ] && [ ! -L "$1" ] || die "$1 is not a regular file"; }
regular "$OUT/desc"; regular "$OUT/module.zip"
SRC_SHA="$BASE_SHA"
# every reader in the pipe reads to the end: under pipefail, a reader that stops early (head -n1)
# turns the writer's SIGPIPE into a silent exit, and head -c touches the pipe once more after its data
DESC="$(head -c 200 "$OUT/desc" | sed -n 1p | tr -cd '[:print:]')"
cp "$OUT/module.zip" "$REL/module.zip"

# The build's tests run in the folder the zip is packed from: every entry must be a file (or folder)
# of the dispatched commit with its content, and none may be missing (pack_paths leaves .gitkeep
# out). Names from the zip are only looked up among the commit's and printed escaped.
git archive --format=zip -o "$REL/commit.zip" "$SRC_SHA" ${PACK_PATHS:?}
python3 -I - "$REL/module.zip" "$REL/commit.zip" <<'PY'
import sys, zipfile
built, commit = map(zipfile.ZipFile, sys.argv[1:])
want = {n: commit.read(n) for n in commit.namelist()}
for info in built.infolist():
    if info.filename not in want:
        sys.exit(f"ERROR: {info.filename!a} is in the zip but not in the dispatched commit")
    if built.read(info) != want[info.filename]:
        sys.exit(f"ERROR: {info.filename!a} in the zip is not the file of the dispatched commit")
for n in want.keys() - set(built.namelist()):
    if not n.endswith(("/", "/.gitkeep")):
        sys.exit(f"ERROR: {n!a} of the dispatched commit is missing in the zip")
PY

# version and updateJson inside the zip
unzip -p "$REL/module.zip" module.prop > "$REL/built.prop" || die "zip has no module.prop at its root"
BUILT_VERSION="$(prop_get version "$REL/built.prop")"
BUILT_VC="$(prop_get versionCode "$REL/built.prop")"
case "$BUILT_VC" in ''|*[!0-9]*) die "built versionCode '$BUILT_VC' is not a number" ;; esac
VERSION="$(printf '%s' "$BUILT_VERSION" | sed -E 's/-(fork|ci)[0-9]+$//')-ci$RUN_NUMBER"
VC=$((BUILT_VC + VERSION_CODE_OFFSET))
[ "$VC" -ge "$VERSION_CODE_FLOOR" ] || die "versionCode $VC is below the floor $VERSION_CODE_FLOOR"
# A root manager offers an update only for a versionCode above the one it already has: above
# the one main's update.json publishes (main's tip, also when it moved past the dispatched
# commit) and above every published release (one whose update.json commit failed is not in
# main). Codes only grow, so the newest 50 releases hold the highest.
PUB_VC=0
if git cat-file -e "HEAD:$UPDATE_JSON_PATH" 2>/dev/null; then
    PUB_VC="$(git show "HEAD:$UPDATE_JSON_PATH" | python3 -I -c 'import json, sys
v = json.load(sys.stdin)["versionCode"]
print(v if type(v) is int and v >= 0 else "")' 2>/dev/null || true)"
    case "$PUB_VC" in ''|*[!0-9]*) die "$UPDATE_JSON_PATH in main has no readable versionCode" ;; esac
fi
REL_VC="$(api GET "/releases?limit=50" | release_list_vc)" || die "the release list of $REPOSITORY is unreadable"
TOP_VC=$((PUB_VC > REL_VC ? PUB_VC : REL_VC))
if [ "$VC" -le "$TOP_VC" ]; then
    log "versionCode $VC is not above $TOP_VC ($UPDATE_JSON_PATH in main $PUB_VC, highest release $REL_VC): releasing as $((TOP_VC + 1))"
    VC=$((TOP_VC + 1))
fi
TAG="$(printf '%s' "$VERSION" | sed -E 's/[^A-Za-z0-9._-]+/-/g; s/-+/-/g; s/^-//; s/-$//')"
case "$TAG" in v*) ;; *) TAG="v$TAG" ;; esac
ZIP_NAME="$ZIP_PREFIX-$TAG.zip"
UPDATE_URL="$SERVER_URL/$REPOSITORY/raw/branch/main/$UPDATE_JSON_PATH"
ZIP_URL="$SERVER_URL/$REPOSITORY/releases/download/$TAG/$ZIP_NAME"
CHANGELOG_URL=""
if [ -n "$CHANGELOG_PATH" ] && git cat-file -e "$SRC_SHA:$CHANGELOG_PATH" 2>/dev/null; then
    CHANGELOG_URL="$SERVER_URL/$REPOSITORY/raw/commit/$SRC_SHA/$CHANGELOG_PATH"
fi
log "version $VERSION versionCode $VC tag $TAG"

python3 -I - "$REL/module.zip" "$REL/$ZIP_NAME" "$VERSION" "$VC" "$UPDATE_URL" <<'PY'
import hashlib, sys, zipfile
src, dst, version, vc, url = sys.argv[1:]
zin = zipfile.ZipFile(src)
lines, seen = [], set()
for line in zin.read("module.prop").decode().splitlines():
    k = line.split("=", 1)[0]
    if k in ("version", "versionCode", "updateJson"):
        if k in seen:
            continue
        seen.add(k)
        line = f"{k}=" + {"version": version, "versionCode": vc, "updateJson": url}[k]
    lines.append(line)
for k, v in (("version", version), ("versionCode", vc), ("updateJson", url)):
    if k not in seen:
        lines.append(f"{k}={v}")
prop = ("\n".join(lines) + "\n").encode()
# install-time checks that pin module.prop (module.prop.sha256, verify scripts listing
# its sha256) are updated by replacing the old hash wherever an entry holds it
old_h = hashlib.sha256(zin.read("module.prop")).hexdigest().encode()
new_h = hashlib.sha256(prop).hexdigest().encode()
with zipfile.ZipFile(dst, "w") as zout:
    for info in zin.infolist():
        data = zin.read(info)
        if info.filename == "module.prop":
            data = prop
        elif old_h in data:
            data = data.replace(old_h, new_h)
            print(f"==> module.prop hash updated in {info.filename}", file=sys.stderr)
        zi = zipfile.ZipInfo(info.filename, info.date_time)
        zi.compress_type, zi.external_attr, zi.create_system = info.compress_type, info.external_attr, info.create_system
        zout.writestr(zi, data, compresslevel=9 if info.compress_type == zipfile.ZIP_DEFLATED else None)
# every <file>.sha256 entry must hold the hash of <file>
z = zipfile.ZipFile(dst)
names = set(z.namelist())
for n in names:
    if n != "module.prop" and old_h != new_h and old_h in z.read(n):
        sys.exit(f"{n} still holds the old module.prop hash")
for n in names:
    if n.endswith(".sha256") and n[:-7] in names:
        want = z.read(n).decode().split()[0].strip()
        got = hashlib.sha256(z.read(n[:-7])).hexdigest()
        if want != got:
            sys.exit(f"sidecar {n} does not match {n[:-7]}")
PY
ZIP="$REL/$ZIP_NAME"
unzip -tq "$ZIP" >/dev/null || die "zip test failed"
[ "$(unzip -p "$ZIP" module.prop | prop_get updateJson /dev/stdin)" = "$UPDATE_URL" ] || die "updateJson not set"
ZIP_SHA="$(sha "$ZIP")"
log "zip $ZIP_NAME sha256 $ZIP_SHA"

RELEASE_ID="" PUBLISHED=0 DRAFT_REQUESTED=0 RECORDED=0 DONE=0
cleanup() {
    rc=$?
    # a second TERM/HUP/INT must not cut the cleanup short (draft left, header file left); the
    # requests below stay bounded by their curl timeouts
    trap '' TERM HUP INT
    if [ "$rc" -eq 0 ] && [ "$DONE" != 1 ]; then
        # bash runs this trap with $? = 0 when TERM or HUP (job cancel, timeout) ends the script:
        # an unfinished run is a failed one, logged before any request below can hang
        rc=1
        log "failure: interrupted (tag $TAG, release ${RELEASE_ID:-not created})"
    fi
    if [ "$rc" -ne 0 ] && [ "$PUBLISHED" = 1 ] && [ "$RECORDED" != 1 ]; then
        # live, but no root manager is offered it until update.json names it
        log "failure: release $TAG is published but $UPDATE_JSON_PATH in main was not updated, so no root manager is offered it: dispatch the release again"
    fi
    if [ "$rc" -ne 0 ] && [ -z "$RELEASE_ID" ] && [ "$DRAFT_REQUESTED" = 1 ]; then
        # a rejected request, or one the forge applied with its reply lost: no id to delete by
        log "failure: the draft request for $TAG failed or its reply was lost; the forge may hold that draft: check it by hand"
    fi
    if [ "$rc" -ne 0 ] && [ -n "$RELEASE_ID" ] && [ "$PUBLISHED" != 1 ]; then
        # a publish PATCH whose reply was lost may still have been applied: delete only a confirmed draft
        draft="$(api GET "/releases/$RELEASE_ID" | jget draft || true)"
        if [ "$draft" = True ]; then
            log "failure before publish: deleting draft release $RELEASE_ID"
            api DELETE "/releases/$RELEASE_ID" >/dev/null || true
        else
            log "failure: release $RELEASE_ID not deleted (draft state '${draft:-unreadable}'): check it by hand"
        fi
    fi
    rm -rf "$AUTH_DIR"
    exit "$rc"
}
trap cleanup EXIT

# draft release, upload, download back, verify
[ "$(http_code "/releases/tags/$TAG")" = 404 ] || die "release $TAG exists (or the check failed)"
[ "$(http_code "/tags/$TAG")" = 404 ] || die "tag $TAG exists (or the check failed)"
BODY="$(printf 'Built by module-release #%s from %s (%s).\nversionCode %s\nsha256 %s  %s\nupdateJson %s' \
    "$RUN_NUMBER" "${SRC_SHA:0:12}" "${DESC:-fork main}" "$VC" "$ZIP_SHA" "$ZIP_NAME" "$UPDATE_URL")"
# notes - the section of CHANGELOG_PATH at SRC_SHA headed "... after <V>", V the version
# main's UPDATE_JSON_PATH names (the last release), up to the next heading or "---", cut
# (at a whole character) where it would take more than 60000 characters JSON-escaped:
# the body goes to python3 and, escaped in the request, to curl as one argument each, and
# Linux refuses one over 128 KiB (a non-ASCII character is 6 escaped, 3 UTF-8 bytes);
# nothing when there is no such section or it cannot be read
notes() {
    local prev
    [ -n "$CHANGELOG_PATH" ] || return 0
    prev="$(git show "HEAD:$UPDATE_JSON_PATH" 2>/dev/null | python3 -I -c 'import json,sys
d=json.load(sys.stdin); v=d.get("version") if isinstance(d,dict) else None
print(v if isinstance(v,str) else "")')" || return 0
    [ -n "$prev" ] || return 0
    git show "$SRC_SHA:$CHANGELOG_PATH" 2>/dev/null | python3 -I -c 'import json,re,sys
want=re.compile(r"#{2,6} .* after "+re.escape(sys.argv[1])+r"[ \t]*")
out=None
for line in sys.stdin.read().splitlines():
    if out is None:
        if want.fullmatch(line): out=[line]
    elif re.match(r"#{1,6} |---[ \t]*$", line): break
    else: out.append(line)
if out:
    s="\n".join(out).strip(); n=0
    for i,c in enumerate(s):
        n+=len(json.dumps(c))-2
        if n>60000: s=s[:i]; break
    print(s)' "$prev"
}
# this release's changelog section after a blank line (the release list's versionCode lines are read
# only above it)
NOTES="$(notes)" || NOTES=""
[ -z "$NOTES" ] || BODY="$BODY"$'\n\n'"$NOTES"
REQ="$(python3 -I -c 'import json,sys;print(json.dumps({"tag_name":sys.argv[1],"target_commitish":"main","name":sys.argv[2],"body":sys.argv[3],"draft":True}))' "$TAG" "$ZIP_PREFIX $VERSION" "$BODY")"
DRAFT_REQUESTED=1
RELEASE_ID="$(api POST /releases -H 'Content-Type: application/json' -d "$REQ" | jget id)"
log "draft release $RELEASE_ID, uploading $ZIP_NAME"
ASSET_ID="$(api POST "/releases/$RELEASE_ID/assets?name=$ZIP_NAME" -F "attachment=@$ZIP" | jget id)"
ASSET_URL="$(api GET "/releases/$RELEASE_ID/assets/$ASSET_ID" | jget browser_download_url)"
log "downloading back $ASSET_URL"
curl -sSL --connect-timeout 30 --max-time 600 --fail-with-body -H "@$AUTH_H" -o "$REL/back.zip" "$ASSET_URL"
[ "$(sha "$REL/back.zip")" = "$ZIP_SHA" ] || die "downloaded asset sha256 differs"
unzip -tq "$REL/back.zip" >/dev/null || die "downloaded asset fails zip test"

# publish at the dispatched commit
REQ="$(python3 -I -c 'import json,sys;print(json.dumps({"draft":False,"target_commitish":sys.argv[1]}))' "$SRC_SHA")"
api PATCH "/releases/$RELEASE_ID" -H 'Content-Type: application/json' -d "$REQ" >/dev/null
PUBLISHED=1
TAG_SHA="$(api GET "/tags/$TAG" | jget commit.sha)"
[ "$TAG_SHA" = "$SRC_SHA" ] || die "published tag $TAG points at $TAG_SHA, expected $SRC_SHA"
for i in 1 2 3 4 5; do curl -fsSL --connect-timeout 30 --max-time 600 -o "$REL/anon.zip" "$ZIP_URL" && break; sleep 5; done
[ "$(sha "$REL/anon.zip")" = "$ZIP_SHA" ] || die "anonymous download of $ZIP_URL differs"
log "published $TAG"

# update.json in main. main can move between the fetch and the
# push (a push to main while the release ran): the refused push is followed by a new fetch and the
# commit redone on main's new tip, a bounded number of times
pushed=0
for attempt in 1 2 3 4 5; do
    git_auth fetch -q origin main
    git checkout -q -B main FETCH_HEAD
    mkdir -p "$(dirname "$UPDATE_JSON_PATH")"
    python3 -I - "$UPDATE_JSON_PATH" "$VERSION" "$VC" "$ZIP_URL" "$CHANGELOG_URL" <<'PY'
import json, sys
path, version, vc, zip_url, changelog = sys.argv[1:]
with open(path, "w") as f:
    f.write(json.dumps({"version": version, "versionCode": int(vc), "zipUrl": zip_url, "changelog": changelog}, indent=2) + "\n")
PY
    git add -- "$UPDATE_JSON_PATH"
    # a push whose reply was lost may have landed: main then already holds update.json
    if git diff --cached --quiet; then pushed=1; break; fi
    git commit -q -m "update.json: $VERSION (versionCode $VC)"
    if git_auth push -q origin HEAD:refs/heads/main; then pushed=1; break; fi
    log "push of update.json refused (try $attempt of 5): fetching main again"
done
[ "$pushed" = 1 ] || die "push of update.json failed"
RECORDED=1
got=""
for i in 1 2 3 4 5; do
    got="$(curl -fsS --connect-timeout 30 --max-time 600 "$UPDATE_URL" | jget versionCode || true)"
    [ "$got" = "$VC" ] && break; sleep 5
done
[ "$got" = "$VC" ] || die "$UPDATE_URL answers versionCode '$got', expected $VC"
DONE=1
log "done: $UPDATE_URL -> $TAG"
