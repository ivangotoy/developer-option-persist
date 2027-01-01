#!/usr/bin/env bash
# Offline end-to-end run of `.forgejo/module-ci.sh release` against tests/fake-forge.py.
#   bash tests/module-ci-release.sh      (tests/run.sh calls it; prints ok/FAIL lines)
# Needs bash, python3, git, curl, unzip, awk and tar. Nothing leaves 127.0.0.1: origin and upstream are
# local bare repos (git url.insteadOf), the forge API is the fake server, and curl/git
# are wrappers that log their argv before running the real tools.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d) || exit 1
SERVER_PID=""
trap '[ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null; rm -rf "$W"' EXIT

ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; }
check() { local n=$1; shift; if "$@"; then ok "$n"; else bad "$n"; fi; }
not() { ! "$@"; }

unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY no_proxy NO_PROXY
unset GIT_CONFIG_COUNT GIT_DIR GIT_WORK_TREE
REAL_GIT=$(command -v git)
REAL_CURL=$(command -v curl)
REAL_HEAD=$(command -v head)
TOKEN="$(printf 'example-token-%s' 5f3a9c0d)"
REPOSITORY=example/developer-option-persist
RUN_NUMBER=7
# the tag module-ci.sh makes from the built version (same rules as there)
TAG="$(sed -n 's/^version=//p' "$REPO/module.prop" | head -n1 | tr -d '\r' | sed -E 's/-(fork|ci)[0-9]+$//')-ci$RUN_NUMBER"
TAG="$(printf '%s' "$TAG" | sed -E 's/[^A-Za-z0-9._-]+/-/g; s/-+/-/g; s/^-//; s/-$//')"
case "$TAG" in v*) ;; *) TAG="v$TAG" ;; esac
ZIP_NAME=developer-option-persist-$TAG.zip
# the release-list parser of module-ci.sh, sliced out of the file by name
eval "$(sed -n '/^release_list_vc() {/,/^}/p' "$REPO/.forgejo/module-ci.sh")"

# version-manager shims (asdf, pyenv) need the real HOME, which the scenarios replace
mkdir -p "$W/bin" "$W/py"
ln -s "$(python3 -I -c 'import sys; print(sys.executable)')" "$W/py/python3"
export PATH="$W/py:$PATH"
cat > "$W/bin/curl" <<EOF
#!/bin/sh
f=\$(mktemp "\$MCI_LOG/curl.XXXXXX") && printf '%s\n' "\$@" > "\$f"
exec "$REAL_CURL" "\$@"
EOF
cat > "$W/bin/git" <<EOF
#!/bin/sh
f=\$(mktemp "\$MCI_LOG/git.XXXXXX") && printf '%s\n' "\$@" > "\$f"
i=0
while [ "\$i" -lt "\${GIT_CONFIG_COUNT:-0}" ]; do
  eval "k=\\\${GIT_CONFIG_KEY_\$i:-}"
  [ "\$k" = http.extraHeader ] && echo "\$1" >> "\$MCI_LOG/git-env-auth"
  i=\$((i + 1))
done
# MCI_RACE=<scenario dir>: right before the first push, a foreign commit lands on main of the bare
# origin (another push to main while the release runs). MCI_LOST=<scenario dir>: the first push is
# made and then answered as failed (a reply lost on the way back).
if [ "\$1" = push ] && [ -n "\${MCI_RACE:-}" ] && [ ! -e "\$MCI_RACE/race-done" ]; then
  : > "\$MCI_RACE/race-done"
  ( unset GIT_CONFIG_COUNT
    export GIT_AUTHOR_NAME="Example Dev" GIT_AUTHOR_EMAIL=dev@example.invalid GIT_COMMITTER_NAME="Example Dev" GIT_COMMITTER_EMAIL=dev@example.invalid
    "$REAL_GIT" clone -q "\$MCI_RACE/origin.git" "\$MCI_RACE/race" && cd "\$MCI_RACE/race" &&
      echo foreign > example-foreign.txt && "$REAL_GIT" add example-foreign.txt &&
      "$REAL_GIT" commit -q -m "example foreign commit" && "$REAL_GIT" push -q origin HEAD:refs/heads/main ) > "\$MCI_RACE/race.out" 2>&1
fi
if [ "\$1" = push ] && [ -n "\${MCI_LOST:-}" ] && [ ! -e "\$MCI_LOST/lost-done" ]; then
  : > "\$MCI_LOST/lost-done"
  "$REAL_GIT" "\$@"
  exit 1
fi
exec "$REAL_GIT" "\$@"
EOF
chmod 755 "$W/bin/curl" "$W/bin/git"
# head -c as the CI image's head (uutils) behaves: once its data is out it touches the pipe again,
# which raises SIGPIPE when the reader has already gone (it does so on an empty file too). Used on
# the PATH of one scenario (LATE_PATH); the write comes late, so a reader that stops early is gone.
mkdir -p "$W/late"
cat > "$W/late/head" <<EOF
#!/bin/sh
[ "\$1" = -c ] || exec "$REAL_HEAD" "\$@"
"$REAL_HEAD" "\$@" || exit
: > "\$MCI_LOG/late-head"
sleep 1
printf '\n'
EOF
chmod 755 "$W/late/head"

# run_signalled SIG pid|group MARK CMD... - runs CMD in a session of its own with the default
# signal dispositions (a background job of this script would ignore INT), sends SIG to CMD or to its
# process group once MARK exists, and returns CMD's status (128 + signal number when it was killed).
# With SIG2=1 the same signal goes once more when MARK.2 exists (a second signal during the cleanup).
# Whatever CMD left in that session (a curl still in a held request) is killed afterwards.
run_signalled() {
  python3 -I - "$@" <<'PY'
import os, signal, subprocess, sys, time
sig, target, mark = getattr(signal, "SIG" + sys.argv[1]), sys.argv[2], sys.argv[3]
def dfl():
    for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(s, signal.SIG_DFL)
p = subprocess.Popen(sys.argv[4:], preexec_fn=dfl, start_new_session=True)
end = time.time() + 60
while p.poll() is None and not os.path.exists(mark) and time.time() < end:
    time.sleep(0.05)
if p.poll() is None and os.path.exists(mark):
    (os.killpg if target == "group" else os.kill)(p.pid, sig)
    if os.environ.get("SIG2"):
        while p.poll() is None and not os.path.exists(mark + ".2") and time.time() < end:
            time.sleep(0.05)
        if p.poll() is None:
            (os.killpg if target == "group" else os.kill)(p.pid, sig)
try:
    rc = p.wait(timeout=60)
except subprocess.TimeoutExpired:
    os.killpg(p.pid, signal.SIGKILL)
    rc = p.wait()
try:
    os.killpg(p.pid, signal.SIGKILL)
except ProcessLookupError:
    pass
sys.exit(128 - rc if rc < 0 else rc)
PY
}

# scenario NAME CONF_LINES VERSION FAIL - fork main (BASE) from this tree, holding upstream main
# (merged by hand: the build refuses anything else), a build of BASE like the build step makes,
# then the release.
# A `( set -e; ... )` fixture block is checked by its status on the next line, never as
# `( ... ) || bad`: on the left of || bash turns set -e off and only the last step counts.
scenario() {
  S="$W/$1"
  RC=99
  mkdir -p "$S/seed" "$S/tmp" "$S/log" "$S/home"
  : > "$S/calls"
  export HOME="$S/home" GIT_CONFIG_GLOBAL="$S/gitconfig" GIT_CONFIG_NOSYSTEM=1
  printf '[user]\n\tname = Example Dev\n\temail = dev@example.invalid\n[init]\n\tdefaultBranch = main\n' > "$GIT_CONFIG_GLOBAL"
  printf '[url "file://%s/upstream.git"]\n\tinsteadOf = https://github.com/nikakvo/developer-option-persist.git\n' "$S" >> "$GIT_CONFIG_GLOBAL"
  (cd "$REPO" && tar -c --exclude=./.git --exclude=./.ci-out .) | tar -x -C "$S/seed"
  # build() of the conf runs tests/run.sh, which runs this harness: the fixture's copy passes at once,
  # after TEST_CODE (what a test does in the folder the zip is packed from)
  printf '#!/bin/sh\n%s\nexit 0\n' "${TEST_CODE:-}" > "$S/seed/tests/run.sh"
  [ -n "$2" ] && printf '%s\n' "$2" >> "$S/seed/.forgejo/module-ci.conf"
  # the update.json main publishes before this release: versionCode 1, or PUB=<versionCode>,
  # PUB=none (no file), PUB=bad (no versionCode in it), PUB=garbage (not JSON); never the repo's
  # live file
  case "${PUB:-1}" in
    none) rm -f "$S/seed/.forgejo/update.json" ;;
    bad) printf '{}\n' > "$S/seed/.forgejo/update.json" ;;
    garbage) printf 'not json\n' > "$S/seed/.forgejo/update.json" ;;
    *) printf '{"version": "v0-ci1", "versionCode": %s, "zipUrl": "https://forge.example.invalid/v0-ci1.zip", "changelog": ""}\n' \
         "${PUB:-1}" > "$S/seed/.forgejo/update.json" ;;
  esac
  if [ -n "$3" ]; then
    awk -v v="$3" '/^version=/ { print "version=" v; next } { print }' "$S/seed/module.prop" > "$S/module.prop"
    cp "$S/module.prop" "$S/seed/module.prop"
  fi
  (
    set -e
    cd "$S/seed"
    "$REAL_GIT" init -q
    "$REAL_GIT" add -A && "$REAL_GIT" commit -q -m "example base"
    "$REAL_GIT" checkout -q -b up
    echo "upstream change" >> CHANGELOG.md
    "$REAL_GIT" commit -q -am "example upstream change"
    "$REAL_GIT" checkout -q main
    echo "fork change" >> LICENSE
    "$REAL_GIT" commit -q -am "example fork change"
    "$REAL_GIT" init -q --bare "$S/origin.git"
    "$REAL_GIT" init -q --bare "$S/upstream.git"
    "$REAL_GIT" push -q "$S/origin.git" main:refs/heads/main
    "$REAL_GIT" push -q "$S/upstream.git" main:refs/heads/main
  )
  [ $? = 0 ] || { bad "$1: fixture repos"; return 1; }
  BASE=$("$REAL_GIT" -C "$S/seed" rev-parse main)
  # TIP_PUB=<versionCode>: main moves past the dispatched commit with an update.json of its own
  if [ -n "${TIP_PUB:-}" ]; then
    (
      set -e
      cd "$S/seed"
      printf '{"version": "v0-ci2", "versionCode": %s, "zipUrl": "https://forge.example.invalid/v0-ci2.zip", "changelog": ""}\n' \
        "$TIP_PUB" > .forgejo/update.json
      "$REAL_GIT" commit -q -am "example update.json"
      "$REAL_GIT" push -q "$S/origin.git" main:refs/heads/main
    )
    [ $? = 0 ] || { bad "$1: tip commit"; return 1; }
  fi
  # OFF_MAIN=1: dispatch a commit that is in the clone (branch side) but not on main
  RUN_BASE=$BASE
  if [ -n "${OFF_MAIN:-}" ]; then
    "$REAL_GIT" -C "$S/seed" push -q "$S/origin.git" up:refs/heads/side || { bad "$1: side branch"; return 1; }
    RUN_BASE=$("$REAL_GIT" -C "$S/seed" rev-parse up)
  fi

  # what the build step leaves in .ci-out (module-ci.sh build, without the uid switch).
  # GIT_ALLOW_PROTOCOL=file here and in the release run: a URL no insteadOf maps fails
  # instead of reaching the network
  (
    set -e
    export GIT_ALLOW_PROTOCOL=file
    "$REAL_GIT" clone -q "file://$S/origin.git" "$S/src"
    cd "$S/src"
    "$REAL_GIT" checkout -q -B main "$BASE"
    "$REAL_GIT" fetch -q https://github.com/nikakvo/developer-option-persist.git main
    up=$("$REAL_GIT" rev-parse FETCH_HEAD)
    "$REAL_GIT" merge-base --is-ancestor "$up" HEAD
    mkdir .ci-out
    # PLANT=1: a .ci-out/src naming another commit and a merge.bundle, as an older build step
    # left them (or a build user could write them): the release reads neither
    if [ -n "${PLANT:-}" ]; then
      printf '%s\n%s\n' "$("$REAL_GIT" -C "$S/seed" rev-parse up)" "$up" > .ci-out/src
      "$REAL_GIT" -C "$S/seed" bundle create -q "$S/src/.ci-out/merge.bundle" main..up
    fi
    printf 'nikakvo/developer-option-persist@main %s\n' "${up:0:12}" > .ci-out/desc
    WORK="$S/src" OUT="$S/src/.ci-out"
    pack_paths() {
      python3 -I - "$OUT/module.zip" "$@" <<'PY'
import os, sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_DEFLATED) as z:
    for p in sys.argv[2:]:
        # a directory has an entry of its own (n ""), as zip -r makes it
        for f in ([p] if os.path.isfile(p) else sorted(os.path.join(d, n) for d, _, ns in os.walk(p) for n in ["", *ns])):
            if not f.endswith(".gitkeep"):
                z.write(f)
PY
    }
    . .forgejo/module-ci.conf
    build
  )
  [ $? = 0 ] || { bad "$1: build outputs"; return 1; }

  rm -f "$S/port"
  FAKE_FORGE_FAIL="$4" FAKE_FORGE_HOLD="${HOLD:-}" FAKE_FORGE_HOLD2="${HOLD2:-}" FAKE_FORGE_FLAKY="${FLAKY:-}" FAKE_FORGE_MARK="$S/held" \
    FAKE_FORGE_RELEASES="${RELEASES:-}" \
    python3 -I "$REPO/tests/fake-forge.py" "$S/port" "$S/requests" "$S/origin.git" "$REPOSITORY" &
  SERVER_PID=$!
  for _ in $(seq 100); do [ -f "$S/port" ] && break; sleep 0.1; done
  [ -f "$S/port" ] || { bad "$1: fake forge did not start"; return 1; }
  SERVER_URL="http://127.0.0.1:$(cat "$S/port")"
  printf '[url "file://%s/origin.git"]\n\tinsteadOf = %s/%s.git\n' "$S" "$SERVER_URL" "$REPOSITORY" >> "$GIT_CONFIG_GLOBAL"

  # SIG=TERM|HUP|INT (SIG_TO=pid|group): sent once the fake forge holds the HOLD request
  (cd "$S" && export GIT_ALLOW_PROTOCOL=file PATH="${LATE_PATH:+$LATE_PATH:}$W/bin:$PATH" TMPDIR="$S/tmp" MCI_LOG="$S/log" SERVER_URL="$SERVER_URL" \
    MCI_RACE="${RACE:+$S}" MCI_LOST="${LOST:+$S}" \
    REPOSITORY="$REPOSITORY" BASE_SHA="$RUN_BASE" RELEASE_TOKEN="$TOKEN" RUN_NUMBER="$RUN_NUMBER" &&
    if [ -n "${SIG:-}" ]; then
      run_signalled "$SIG" "${SIG_TO:-pid}" "$S/held" bash "$REPO/.forgejo/module-ci.sh" release "$S/src"
    else
      bash "$REPO/.forgejo/module-ci.sh" release "$S/src"
    fi) > "$S/out" 2>&1
  RC=$?
  cp "$S/requests" "$S/requests.release" 2>/dev/null
  "$REAL_CURL" -fsS -o "$S/asset.zip" "$SERVER_URL/$REPOSITORY/releases/download/$TAG/$ZIP_NAME" 2>/dev/null || rm -f "$S/asset.zip"
  "$REAL_CURL" -fsS -o "$S/list.json" "$SERVER_URL/api/v1/repos/$REPOSITORY/releases?limit=50" 2>/dev/null || rm -f "$S/list.json"
  kill "$SERVER_PID" 2>/dev/null
  wait "$SERVER_PID" 2>/dev/null
  SERVER_PID=""
  # METHOD PATH auth|anon, one line per request
  python3 -I -c 'import json,sys
for l in open(sys.argv[1]):
    r = json.loads(l); print(r["method"], r["path"], "auth" if r["auth"] else "anon")' "$S/requests.release" > "$S/calls" 2>/dev/null
  return 0
}

zip_prop() { python3 -I -c 'import sys,zipfile; print(zipfile.ZipFile(sys.argv[1]).read("module.prop").decode(), end="")' "$1" 2>/dev/null; }
origin_show() { "$REAL_GIT" --git-dir "$S/origin.git" show "main:$1" 2>/dev/null; }
json_get() { python3 -I -c 'import json,sys; print(json.loads(sys.stdin.read())[sys.argv[1]])' "$1" 2>/dev/null; }
same_file() { cmp -s "$1" "$2" || { diff "$1" "$2" | sed "s/^/     /"; return 1; }; }
no_token_in_argv() { ! grep -rlF -e "$TOKEN" "$S/log" | grep -q .; }
tmp_empty() { [ -z "$(ls -A "$S/tmp")" ]; }
curl_timeouts() {
  local f n=0
  for f in "$S"/log/curl.*; do
    [ "$(grep -x -A1 -e --connect-timeout "$f" | sed -n 2p)" = 30 ] || return 1
    [ "$(grep -x -A1 -e --max-time "$f" | sed -n 2p)" = 600 ] || return 1
    n=$((n + 1))
  done
  [ "$n" -ge 10 ]
}
retry_reads_only() {
  local f m gets=0
  for f in "$S"/log/curl.*; do
    m=$(grep -x -A1 -e -X "$f" | sed -n 2p)
    case "$m" in
      GET) grep -qx -e --retry "$f" || return 1; gets=$((gets + 1)) ;;
      POST|PATCH|DELETE) ! grep -qx -e --retry "$f" || return 1 ;;
    esac
  done
  [ "$gets" -ge "${1:-1}" ]
}
not_published() { ! grep -q '^PATCH ' "$S/calls"; }
# seed_releases FILE ID:DRAFT:CODE... - the releases the fake forge holds from the start, with the
# body layout module-ci.sh writes. DRAFT is draft or pub; CODE "-" = no body, "near" = lines that
# only look like the versionCode line.
seed_releases() {
  local f=$1; shift
  python3 -I - "$f" "$@" <<'PY'
import json, sys
out = []
for spec in sys.argv[2:]:
    i, draft, code = spec.split(":")
    if code == "-":
        body = None
    elif code == "near":
        body = "Built by module-release #%s from 0123456789ab (example).\nversionCode: 990\nold versionCode 991\nversionCode 992x" % i
    else:
        body = ("Built by module-release #%s from 0123456789ab (example/upstream@main 0123456789ab).\nversionCode %s\n"
                "sha256 %s  example-v0-ci%s.zip\nupdateJson https://forge.example.invalid/update.json") % (i, code, "0" * 64, i)
    out.append({"id": int(i), "tag_name": "v0-ci%s" % i, "draft": draft == "draft", "body": body})
json.dump(out, open(sys.argv[1], "w"))
PY
}

conf_offset() { local v; v=$(sed -n 's/^VERSION_CODE_OFFSET=//p' "$REPO/.forgejo/module-ci.conf" | head -n1); echo "${v:-0}"; }
BUILT_VC=$(sed -n 's/^versionCode=//p' "$REPO/module.prop" | head -n1)
VC=$((BUILT_VC + $(conf_offset)))
A=/api/v1/repos/$REPOSITORY

# ---------- normal release ----------

scenario release "" "" ""
check "release: exits 0" [ "$RC" = 0 ]
cat > "$S/want" <<EOF
GET $A/releases?limit=50 auth
GET $A/releases/tags/$TAG auth
GET $A/tags/$TAG auth
POST $A/releases auth
POST $A/releases/1/assets?name=$ZIP_NAME auth
GET $A/releases/1/assets/100 auth
GET /$REPOSITORY/releases/download/$TAG/$ZIP_NAME auth
PATCH $A/releases/1 auth
GET $A/tags/$TAG auth
GET /$REPOSITORY/releases/download/$TAG/$ZIP_NAME anon
GET /$REPOSITORY/raw/branch/main/.forgejo/update.json anon
EOF
check "release: forge calls in order (draft, upload, download-verify, publish, tag, anon download, update.json)" same_file "$S/want" "$S/calls"
check "release: update.json commit right on top of the dispatched commit" [ "$("$REAL_GIT" --git-dir "$S/origin.git" rev-parse main^ 2>/dev/null)" = "$BASE" ]
check "release: the update.json commit changes .forgejo/update.json only" [ "$("$REAL_GIT" --git-dir "$S/origin.git" diff --name-only main^ main 2>/dev/null)" = .forgejo/update.json ]
check "release: update.json commit message" [ "$("$REAL_GIT" --git-dir "$S/origin.git" log -1 --format=%s main 2>/dev/null)" = "update.json: $TAG (versionCode $VC)" ]
check "release: update.json versionCode" [ "$(origin_show .forgejo/update.json | json_get versionCode)" = "$VC" ]
check "release: update.json zipUrl" [ "$(origin_show .forgejo/update.json | json_get zipUrl)" = "$SERVER_URL/$REPOSITORY/releases/download/$TAG/$ZIP_NAME" ]
check "release: update.json changelog is CHANGELOG.md of the dispatched commit" [ "$(origin_show .forgejo/update.json | json_get changelog)" = "$SERVER_URL/$REPOSITORY/raw/commit/$BASE/CHANGELOG.md" ]
check "release: published asset carries version" bash -c '[ "$(sed -n "s/^version=//p" <<<"$1")" = "$2" ]' _ "$(zip_prop "$S/asset.zip")" "$TAG"
check "release: published asset carries versionCode" bash -c '[ "$(sed -n "s/^versionCode=//p" <<<"$1")" = "$2" ]' _ "$(zip_prop "$S/asset.zip")" "$VC"
check "release: published asset carries the forge updateJson" bash -c '[ "$(sed -n "s/^updateJson=//p" <<<"$1")" = "$2" ]' _ "$(zip_prop "$S/asset.zip")" "$SERVER_URL/$REPOSITORY/raw/branch/main/.forgejo/update.json"
# the fork releases above the upstream build it replaces (VERSION_CODE_OFFSET=3, VERSION_CODE_FLOOR=13)
check "release: zip versionCode is module.prop's + 3 ($((BUILT_VC + 3)))" bash -c '[ "$(sed -n "s/^versionCode=//p" <<<"$1")" = "$2" ]' _ "$(zip_prop "$S/asset.zip")" "$((BUILT_VC + 3))"
check "release: update.json versionCode is module.prop's + 3 ($((BUILT_VC + 3)))" [ "$(origin_show .forgejo/update.json | json_get versionCode)" = "$((BUILT_VC + 3))" ]
check "release: its body carries the versionCode the next release reads" [ "$(release_list_vc < "$S/list.json" 2>/dev/null)" = "$VC" ]
check "release: its body names the dispatched commit and the upstream line of the build step" [ "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[0]["body"].split("\n")[0])' "$S/list.json" 2>/dev/null)" = "Built by module-release #$RUN_NUMBER from ${BASE:0:12} (nikakvo/developer-option-persist@main ${BASE:0:12})." ]
check "release: root module.prop untouched" bash -c '[ "$1" = "$2" ]' _ "$(origin_show module.prop)" "$(cat "$REPO/module.prop")"

check "release: token in no curl or git argv" no_token_in_argv
check "release: git clone and the one push (update.json) get the token from the environment" bash -c 'grep -qx clone "$1" && [ "$(grep -cx push "$1")" = 1 ]' _ "$S/log/git-env-auth"
check "release: header file removed after success" tmp_empty
check "release: every curl call has --connect-timeout 30 --max-time 600" curl_timeouts
check "release: --retry on GET API calls only, never POST/PATCH/DELETE" retry_reads_only

# ---------- main moves between the fetch of main and the push of update.json ----------
# The refused push must not leave the release published with update.json naming the previous one.

RACE=1 scenario push-race "" "" ""
check "update.json push refused (a commit landed on main after the fetch): released, pushed twice" bash -c '[ "$1" = 0 ] && [ -e "$2/race-done" ] && [ "$(grep -cx push "$2/log/git-env-auth")" = 2 ]' _ "$RC" "$S"
check "update.json push refused: the commit that landed in between stays in main" bash -c 'f=$("$1" -C "$2/race" rev-parse HEAD) && "$1" --git-dir "$2/origin.git" merge-base --is-ancestor "$f" main' _ "$REAL_GIT" "$S"
check "update.json push refused: update.json in main names versionCode $VC" [ "$(origin_show .forgejo/update.json | json_get versionCode)" = "$VC" ]
check "update.json push refused: main is the dispatched commit, the foreign commit and the update.json commit" bash -c '[ "$("$1" --git-dir "$2/origin.git" rev-list --count main)" = "$(( $("$1" --git-dir "$2/origin.git" rev-list --count "$3") + 2 ))" ] && [ "$("$1" --git-dir "$2/origin.git" rev-parse main^^)" = "$3" ]' _ "$REAL_GIT" "$S" "$BASE"
LOST=1 scenario push-lost "" "" ""
check "update.json push made but answered as failed: released, one update.json commit in main" bash -c '[ "$1" = 0 ] && [ -e "$2/lost-done" ] && [ "$("$3" --git-dir "$2/origin.git" rev-parse main^)" = "$4" ] && grep -q "push of update.json refused (try 1 of 5)" "$2/out"' _ "$RC" "$S" "$REAL_GIT" "$BASE"

# ---------- a pipe writer that touches the pipe again after its data ----------
# Under pipefail its SIGPIPE ended the release without a word when a reader stopped early.

LATE_PATH="$W/late" scenario late-head "" "" ""
check "head -c touching the pipe after its data: released" bash -c '[ "$1" = 0 ] && [ -f "$2/log/late-head" ]' _ "$RC" "$S"

# ---------- a .ci-out/src and merge.bundle in the build output are not read ----------

PLANT=1 scenario planted "" "" ""
check "planted .ci-out/src and merge.bundle: released" [ "$RC" = 0 ]
check "planted .ci-out/src and merge.bundle: tag and update.json commit on the dispatched commit" bash -c '[ "$(grep -c "^PATCH " "$1")" = 1 ] && [ "$("$2" --git-dir "$3/origin.git" rev-parse main^)" = "$4" ]' _ "$S/calls" "$REAL_GIT" "$S" "$BASE"
check "planted .ci-out/src and merge.bundle: nothing pushed but update.json" bash -c '[ "$(grep -cx push "$1")" = 1 ]' _ "$S/log/git-env-auth"

# ---------- failure after the draft exists ----------

scenario fail-upload "" "" upload
check "upload failure: exits non-zero" [ "$RC" != 0 ]
check "upload failure: the failed upload is not retried" [ "$(grep -c "^POST $A/releases/1/assets" "$S/calls")" = 1 ]
check "upload failure: no --retry on POST/DELETE" retry_reads_only 0
check "upload failure: draft deleted" grep -qx "DELETE $A/releases/1 auth" "$S/calls"
check "upload failure: nothing published" not_published
check "upload failure: token in no curl or git argv" no_token_in_argv
check "upload failure: header file removed" tmp_empty
check "upload failure: main not moved" [ "$("$REAL_GIT" --git-dir "$S/origin.git" rev-parse main 2>/dev/null)" = "$BASE" ]

# ---------- a read that a retry gets past (transient 500 with a JSON body) ----------
# The retried read must hand the parser the final answer only, not the error body before it.

FLAKY=asset-read scenario flaky-asset-read "" "" ""
check "asset read answered 500 once: released" bash -c '[ "$1" = 0 ] && [ "$(grep -c "^GET $2/releases/1/assets/100 auth$" "$3")" = 2 ]' _ "$RC" "$A" "$S/calls"
FLAKY=draft-read scenario flaky-draft-read "" "" upload
check "draft-state read answered 500 once after a failed upload: draft still deleted" grep -qx "DELETE $A/releases/1 auth" "$S/calls"
check "draft-state read answered 500 once after a failed upload: header file removed" tmp_empty

# ---------- failure of the publish call ----------

scenario fail-publish "" "" publish
check "publish failure: exits non-zero" [ "$RC" != 0 ]
check "publish failure: draft deleted" grep -qx "DELETE $A/releases/1 auth" "$S/calls"
check "publish failure: main not moved, no update.json commit" [ "$("$REAL_GIT" --git-dir "$S/origin.git" rev-parse main 2>/dev/null)" = "$BASE" ]
check "publish failure: header file removed" tmp_empty

# ---------- publish applied by the forge, reply lost ----------

scenario fail-publish-lost "" "" publish-lost
check "publish reply lost: exits non-zero" [ "$RC" != 0 ]
check "publish reply lost: release state read before the cleanup" grep -qx "GET $A/releases/1 auth" "$S/calls"
check "publish reply lost: published release not deleted" not grep -q "^DELETE " "$S/calls"

# ---------- failure after publish, before update.json is committed ----------

scenario fail-after-publish "" "" tag-unreadable
check "failure after publish: exits non-zero" [ "$RC" != 0 ]
check "failure after publish: published release not deleted" bash -c 'grep -q "^PATCH $1/releases/1 auth$" "$2" && ! grep -q "^DELETE " "$2"' _ "$A" "$S/calls"
check "failure after publish: update.json not committed" [ "$("$REAL_GIT" --git-dir "$S/origin.git" rev-parse main 2>/dev/null)" = "$BASE" ]
check "failure after publish: logged that update.json still names the previous release" grep -qF "release $TAG is published but .forgejo/update.json in main was not updated" "$S/out"
check "failure after publish: header file removed" tmp_empty

# ---------- runner signal (job cancel or timeout) while a forge request is in flight ----------
# bash runs the EXIT trap of a script ended by TERM or HUP (or INT to its process group) with $? = 0

HOLD=upload SIG=TERM scenario term-upload "" "" ""
check "TERM during the upload: exits non-zero" [ "$RC" != 0 ]
check "TERM during the upload: logged as interrupted" grep -qF "interrupted (tag $TAG, release 1)" "$S/out"
check "TERM during the upload: draft deleted" grep -qx "DELETE $A/releases/1 auth" "$S/calls"
check "TERM during the upload: nothing published" not_published
check "TERM during the upload: header file removed" tmp_empty
HOLD=upload HOLD2=draft-read SIG=TERM SIG2=1 scenario term-twice "" "" ""
check "second TERM while the cleanup reads the draft state: exits non-zero" [ "$RC" != 0 ]
check "second TERM while the cleanup reads the draft state: draft still deleted" grep -qx "DELETE $A/releases/1 auth" "$S/calls"
check "second TERM while the cleanup reads the draft state: header file removed" tmp_empty
HOLD=upload SIG=HUP scenario hup-upload "" "" ""
check "HUP during the upload: exits non-zero, draft deleted" bash -c '[ "$1" != 0 ] && grep -qx "DELETE $2/releases/1 auth" "$3"' _ "$RC" "$A" "$S/calls"
HOLD=upload SIG=INT SIG_TO=group scenario int-upload "" "" ""
check "INT to the process group during the upload: exits non-zero, draft deleted" bash -c '[ "$1" != 0 ] && grep -qx "DELETE $2/releases/1 auth" "$3"' _ "$RC" "$A" "$S/calls"
check "INT to the process group during the upload: header file removed" tmp_empty
HOLD=upload HOLD2=draft-read SIG=HUP SIG2=1 scenario hup-twice "" "" ""
check "second HUP while the cleanup reads the draft state: exits non-zero" [ "$RC" != 0 ]
check "second HUP while the cleanup reads the draft state: draft still deleted" grep -qx "DELETE $A/releases/1 auth" "$S/calls"
check "second HUP while the cleanup reads the draft state: header file removed" tmp_empty
HOLD=upload HOLD2=draft-read SIG=INT SIG_TO=group SIG2=1 scenario int-twice "" "" ""
check "second group INT while the cleanup reads the draft state: exits non-zero" [ "$RC" != 0 ]
check "second group INT while the cleanup reads the draft state: draft still deleted" grep -qx "DELETE $A/releases/1 auth" "$S/calls"
check "second group INT while the cleanup reads the draft state: header file removed" tmp_empty
HOLD=draft SIG=TERM scenario term-draft "" "" ""
check "TERM during the draft request: exits non-zero" [ "$RC" != 0 ]
check "TERM during the draft request: tag logged for a check by hand" grep -qF "the draft request for $TAG failed or its reply was lost" "$S/out"
check "TERM during the draft request: nothing deleted or published" not grep -q "^DELETE \|^PATCH " "$S/calls"
HOLD=tag SIG=TERM scenario term-published "" "" ""
check "TERM after publish: exits non-zero" [ "$RC" != 0 ]
check "TERM after publish: published release not deleted" not grep -q "^DELETE " "$S/calls"
check "TERM after publish: logged that update.json still names the previous release" grep -qF "release $TAG is published but .forgejo/update.json in main was not updated" "$S/out"
check "TERM after publish: header file removed" tmp_empty

# ---------- draft created by the forge, reply lost ----------

scenario fail-draft-lost "" "" draft-lost
check "draft reply lost: exits non-zero" [ "$RC" != 0 ]
check "draft reply lost: one draft request, nothing deleted or published" bash -c '[ "$(grep -c "^POST $1/releases auth$" "$2")" = 1 ] && ! grep -q "^DELETE \|^PATCH " "$2"' _ "$A" "$S/calls"
check "draft reply lost: tag logged for a check by hand" grep -qF "the draft request for $TAG failed or its reply was lost" "$S/out"
check "draft reply lost: no unbound variable" not grep -q "unbound variable" "$S/out"

# ---------- versionCode floor ----------

# the floor is pinned one above the built versionCode, so the case does not depend on module.prop
scenario below-floor "VERSION_CODE_OFFSET=0
VERSION_CODE_FLOOR=$((BUILT_VC + 1))" "" ""
check "versionCode $BUILT_VC again: exits non-zero" [ "$RC" != 0 ]
check "versionCode $BUILT_VC again: stops before the draft" not grep -q "^POST $A/releases" "$S/calls"
check "versionCode $BUILT_VC again: says why" grep -q "versionCode $BUILT_VC is below the floor $((BUILT_VC + 1))" "$S/out"

# ---------- versionCode: above main's update.json and above every published release ----------
# released_as CODE: exit 0, and update.json in main and the published asset carry CODE

released_as() {
  [ "$RC" = 0 ] && [ "$(origin_show .forgejo/update.json | json_get versionCode)" = "$1" ] &&
    [ "$(zip_prop "$S/asset.zip" | sed -n 's/^versionCode=//p')" = "$1" ]
}
on_top_of_tip() { released_as "$1" && [ "$("$REAL_GIT" --git-dir "$S/origin.git" rev-parse main^^ 2>/dev/null)" = "$BASE" ]; }
not_raised() { released_as "$1" && ! grep -q "releasing as" "$S/out"; }
parses_to() { [ "$(printf '%s' "$2" | release_list_vc 2>/dev/null)" = "$1" ]; }
refused() { ! printf '%s' "$1" | release_list_vc >/dev/null 2>&1; }
nothing_published() {
  [ "$RC" != 0 ] && ! grep -q "^POST $A/releases\|^PATCH " "$S/calls" &&
    [ "$("$REAL_GIT" --git-dir "$S/origin.git" rev-parse main 2>/dev/null)" = "$BASE" ] && tmp_empty
}
PUB=$VC scenario published-same "" "" ""
check "versionCode $VC already published by main: released as $((VC + 1))" released_as "$((VC + 1))"
check "versionCode $VC already published by main: says so" grep -qF "versionCode $VC is not above $VC (.forgejo/update.json in main $VC, highest release 0): releasing as $((VC + 1))" "$S/out"
TIP_PUB=$VC scenario tip-moved "" "" ""
check "main moved past the dispatched commit with versionCode $VC: released as $((VC + 1)) on top of it" on_top_of_tip "$((VC + 1))"
check "main moved past the dispatched commit: update.json changelog still names the dispatched commit's CHANGELOG.md" [ "$(origin_show .forgejo/update.json | json_get changelog)" = "$SERVER_URL/$REPOSITORY/raw/commit/$BASE/CHANGELOG.md" ]
seed_releases "$W/redispatch.json" 4:pub:$((VC - 2)) 5:pub:"$VC"
PUB=$((VC - 1)) RELEASES="$W/redispatch.json" scenario redispatch "" "" ""
check "a release with versionCode $VC published, its update.json commit lost: the next one is $((VC + 1))" released_as "$((VC + 1))"
seed_releases "$W/list-max.json" 3:pub:$((VC + 3)) 4:pub:- 5:draft:$((VC + 9)) 6:pub:near 8:pub:$((VC + 1))
PUB=$((VC - 1)) RELEASES="$W/list-max.json" scenario list-max "" "" ""
check "release list max $((VC + 3)) (not the newest release; drafts and look-alike lines left out): released as $((VC + 4))" released_as "$((VC + 4))"
seed_releases "$W/below.json" 2:pub:$((VC - 2)) 3:pub:$((VC - 1))
PUB=$((VC - 1)) RELEASES="$W/below.json" scenario no-raise "" "" ""
check "update.json and the release list both at $((VC - 1)): released as $VC, nothing raised" not_raised "$VC"
FLAKY=list scenario flaky-list "" "" ""
check "release list answered 500 once: released as $VC" released_as "$VC"
scenario list-unreadable "" "" list
check "release list unreadable: nothing published, main not moved, header file removed" nothing_published
check "release list unreadable: says why" grep -qF "the release list of $REPOSITORY is unreadable" "$S/out"
scenario list-garbage "" "" list-garbage
check "release list not JSON: nothing published, main not moved, header file removed" nothing_published
PUB=$((VC - 1)) scenario published-lower "" "" ""
check "versionCode $VC over a published $((VC - 1)): released" bash -c '[ "$1" = 0 ] && [ "$2" = "$3" ]' _ "$RC" "$(origin_show .forgejo/update.json | json_get versionCode)" "$VC"
PUB=none scenario published-none "" "" ""
check "no update.json in main yet (first release): released" [ "$RC" = 0 ]
PUB=bad scenario published-bad "" "" ""
check "update.json in main without a versionCode: stops before the draft and says why" bash -c '[ "$1" != 0 ] && ! grep -q "^POST $2/releases" "$3" && grep -qF ".forgejo/update.json in main has no readable versionCode" "$4"' _ "$RC" "$A" "$S/calls" "$S/out"
PUB=garbage scenario published-garbage "" "" ""
check "update.json in main not JSON: nothing published" nothing_published
PUB='"7"' scenario published-string "" "" ""
check "update.json in main with a versionCode that is not a JSON integer: nothing published" nothing_published

# ---------- the zip holds the files of the dispatched commit ----------
# A test of the build (TEST_CODE) changes the folder the zip is packed from.
# stopped_at TEXT: nothing published, and the error line holds TEXT (the file's name)
stopped_at() { nothing_published && grep "^ERROR: " "$S/out" | grep -qF -e "$1" || { echo "     rc=$RC $(tail -n 1 "$S/out")"; return 1; }; }
# asset_is_commit: the published zip has the files of build()'s paths at BASE, nothing else;
# module.prop alone has other content, in its version, versionCode and updateJson lines only
asset_is_commit() {
  python3 -I - "$S/asset.zip" "$S/seed" "$BASE" "$REAL_GIT" <<'PY'
import subprocess, sys, zipfile
asset, repo, base, git = sys.argv[1:]
def run(*a): return subprocess.run([git, "-C", repo, *a], check=True, stdout=subprocess.PIPE).stdout
top = ("META-INF/", "sh/", "webroot/", "customize.sh", "developer-option-persist.png", "module.prop", "service.sh", "uninstall.sh")
want = {n: run("show", f"{base}:{n}") for n in run("ls-tree", "-r", "-z", "--name-only", base).decode().split("\0") if n.startswith(top)}
z = zipfile.ZipFile(asset)
got = {n: z.read(n) for n in z.namelist() if not n.endswith("/")}
def rest(b): return [l for l in b.decode().splitlines() if l.split("=")[0] not in ("version", "versionCode", "updateJson")]
if sorted(got) != sorted(want):
    sys.exit(f"     files: {sorted(set(got) ^ set(want))}")
diff = [n for n in want if got[n] != want[n]]
if diff != ["module.prop"] or rest(got["module.prop"]) != rest(want["module.prop"]):
    sys.exit(f"     content: {diff}")
PY
}
scenario zip-clean "" "" ""
check "clean build: released" released_as "$VC"
check "clean build: the published zip holds the dispatched commit's files, other content only in module.prop's version, versionCode and updateJson" asset_is_commit
TEST_CODE='echo "# example change" >> service.sh' scenario zip-changed "" "" ""
check "a test changes service.sh before the zip is packed: nothing published, the file is named" stopped_at "'service.sh'"
# the name is also a pattern that matches packed files
TEST_CODE='echo example > "sh/*"' scenario zip-more "" "" ""
check "a test adds a file named sh/* before the zip is packed: nothing published, the file is named" stopped_at "'sh/*'"
TEST_CODE='rm webroot/help.html' scenario zip-missing "" "" ""
check "a test removes webroot/help.html before the zip is packed: nothing published, the file is named" stopped_at "'webroot/help.html'"

# the parser on its own: drafts and missing bodies left out, CRLF bodies read, anything but a list refused
check "release_list_vc: the highest code of the published releases" parses_to 12 \
  '[{"id": 2, "draft": false, "body": "x\r\nversionCode 12\r\ny"}, {"id": 3, "draft": true, "body": "versionCode 99"}, {"id": 4, "draft": false, "body": null}]'
check "release_list_vc: a versionCode line in a body's changelog text (after its first blank line) does not count" parses_to 12 \
  '[{"id": 2, "draft": false, "body": "x\nversionCode 12\ny\n\n### Fork fixes after v14-ci20\nversionCode 900"}, {"id": 3, "draft": false, "body": "hand-made release\r\n\r\nversionCode 950"}]'
check "release_list_vc: an empty list is 0" parses_to 0 '[]'
check "release_list_vc: an error object is refused" refused '{"message": "x"}'
check "release_list_vc: text is refused" refused 'not json'

# ---------- dispatched commit not on main ----------

OFF_MAIN=1 scenario off-main "" "" ""
check "dispatch of a commit not on main: exits non-zero" [ "$RC" != 0 ]
check "dispatch of a commit not on main: stops before the draft" not grep -q "^POST $A/releases" "$S/calls"
check "dispatch of a commit not on main: says why" grep -q "not in main" "$S/out"

# ---------- stalled upstream fetch ----------
# The upstream is a 127.0.0.1 listener that accepts and never answers. module-ci.sh supplies
# the low-speed limit; this run shortens only the time (no limit set here or in git config),
# so the build step's fetch must fail on its own instead of hanging until the job timeout.
# setpriv is a stub that refuses: should the build ever get past the fetch, its uid switch
# and its `kill -9 -- -1` as the build user never run on this machine.

S="$W/stall"
mkdir -p "$S/src" "$S/home" "$S/bin"
printf '#!/bin/sh\necho "setpriv stub: refused" >&2\nexit 1\n' > "$S/bin/setpriv"
chmod 755 "$S/bin/setpriv"
export HOME="$S/home" GIT_CONFIG_GLOBAL="$S/gitconfig" GIT_CONFIG_NOSYSTEM=1
printf '[user]\n\tname = Example Dev\n\temail = dev@example.invalid\n[init]\n\tdefaultBranch = main\n' > "$GIT_CONFIG_GLOBAL"
python3 -I -c 'import os, socket, sys
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(8)
open(sys.argv[1] + ".tmp", "w").write(str(s.getsockname()[1])); os.rename(sys.argv[1] + ".tmp", sys.argv[1])
held = []
while True: held.append(s.accept()[0])' "$S/port" &
SERVER_PID=$!
for _ in $(seq 100); do [ -f "$S/port" ] && break; sleep 0.1; done
(
  set -e
  cd "$S/src"
  "$REAL_GIT" init -q
  mkdir .forgejo
  printf 'UPSTREAM_URL=http://127.0.0.1:%s/upstream.git\nUPSTREAM_BRANCH=main\nbuild() { :; }\n' "$(cat "$S/port")" > .forgejo/module-ci.conf
  "$REAL_GIT" add -A && "$REAL_GIT" commit -q -m "example base"
)
[ $? = 0 ] || bad "stall: fixture repo"
start=$SECONDS
(cd "$S" && PATH="$S/bin:$PATH" env -u GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME=3 SERVER_URL=http://127.0.0.1:1 \
  REPOSITORY="$REPOSITORY" BASE_SHA="$("$REAL_GIT" -C "$S/src" rev-parse HEAD)" \
  timeout 30 bash "$REPO/.forgejo/module-ci.sh" build "$S/src") > "$S/out" 2>&1
RC=$? took=$((SECONDS - start))
kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null; SERVER_PID=""
check "stalled upstream fetch: build fails on its own, not by the 30 s timeout (rc $RC, ${took}s)" bash -c '[ "$1" != 0 ] && [ "$1" != 124 ] && [ "$2" -lt 20 ]' _ "$RC" "$took"
check "stalled upstream fetch: git reports the low-speed abort" grep -q "Operation too slow" "$S/out"

# ---------- build step: what the unprivileged build gets ----------
# module-ci.sh build past the fetch (no upstream). setpriv is an allow-list stub: it records the
# environment and argv of the build-user call and runs only that call, as the current user; every
# other call (the uid switch's `kill -9 -- -1`) is recorded and never run. env logs its argv; chown
# does nothing (any test uid). The caller exports names the script uses itself (WORK, OUT,
# BUILD_UID), a variable that must not reach the build, a signing secret that must, and entries
# bash cannot un-export.

S="$W/build"
mkdir -p "$S/src" "$S/bin" "$S/home"
export HOME="$S/home" GIT_CONFIG_GLOBAL="$S/gitconfig" GIT_CONFIG_NOSYSTEM=1
printf '[user]\n\tname = Example Dev\n\temail = dev@example.invalid\n[init]\n\tdefaultBranch = main\n' > "$GIT_CONFIG_GLOBAL"
cat > "$S/bin/setpriv" <<EOF
#!/bin/sh
while [ \$# -gt 0 ]; do case "\$1" in --*) shift ;; *) break ;; esac; done
if [ "\$1" = bash ] && [ "\$3" = build-user ]; then
  tr '\\0' '\\n' < /proc/\$\$/environ > "$S/build-env"
  printf '%s\\n' "\$@" > "$S/setpriv-argv"
  exec "\$@"
fi
printf '%s\\n' "\$*" >> "$S/setpriv-refused"
exit 0
EOF
# python, not sh: a shell would add PWD and SHLVL to the environment it passes on
cat > "$S/bin/env" <<EOF
#!$W/py/python3 -I
import os, sys
open("$S/env-argv", "a").write("".join(a + "\n" for a in sys.argv[1:]))
os.execv("$(command -v env)", ["env"] + sys.argv[1:])
EOF
printf '#!/bin/sh\nexit 0\n' > "$S/bin/chown"
chmod 755 "$S/bin/setpriv" "$S/bin/env" "$S/bin/chown"
(
  set -e
  cd "$S/src"
  "$REAL_GIT" init -q
  mkdir .forgejo
  cp "$REPO/.forgejo/module-ci.sh" .forgejo/
  printf 'build() { export -p > "$OUT/build-user-env"; : > "$OUT/module.zip"; }\n' > .forgejo/module-ci.conf
  "$REAL_GIT" add -A && "$REAL_GIT" commit -q -m "example base"
)
[ $? = 0 ] || bad "build: fixture repo"
SECRET="$(printf 'example-sign-secret-%s' 7c1d)"
(cd "$S" && env 'example.name=1' 'BASH_FUNC_example_fn%%=() {  :
}' SHELLOPTS=braceexpand:hashall:interactive-comments \
  WORK=/nonexistent/example-work OUT=/nonexistent/example-out BUILD_UID=1000 EXAMPLE_CALLER_VAR=1 \
  SIGN_KEY_PASSWORD="$SECRET" GIT_HTTP_LOW_SPEED_TIME=7 PATH="$S/bin:$PATH" SERVER_URL=http://127.0.0.1:1 \
  REPOSITORY="$REPOSITORY" BASE_SHA="$("$REAL_GIT" -C "$S/src" rev-parse HEAD)" \
  timeout 60 bash "$REPO/.forgejo/module-ci.sh" build "$S/src") > "$S/out" 2>&1
RC=$?
want="ANDROID_HOME ANDROID_SDK_ROOT BASE_SHA GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME GRADLE_USER_HOME HOME JAVA_HOME JAVA_HOME_21 JAVA_HOME_26 LANG OUT PATH REPOSITORY SERVER_URL SIGN_KEYSTORE_B64 SIGN_KEY_ALIAS SIGN_KEY_PASSWORD SIGN_STORE_PASSWORD "
check "build step: exits 0 when the caller exports WORK, OUT and BUILD_UID" [ "$RC" = 0 ]
check "build step: zip left in the work tree's .ci-out" [ -f "$S/src/.ci-out/module.zip" ]
check "build step: build user gets exactly the listed variables" bash -c '[ "$(cut -d= -f1 "$1" 2>/dev/null | LC_ALL=C sort | tr "\n" " ")" = "$2" ]' _ "$S/build-env" "$want"
check "build step: signing secret reaches the build user" grep -qxF "SIGN_KEY_PASSWORD=$SECRET" "$S/build-env"
check "build step: signing secret in no env or setpriv argv" bash -c '[ -s "$1" ] && [ -s "$2" ] && ! grep -qF -e "$3" "$1" "$2"' _ "$S/env-argv" "$S/setpriv-argv" "$SECRET"
check "build step: build() keeps the caller's git low-speed time, gets the default limit" bash -c 'grep -qx "declare -x GIT_HTTP_LOW_SPEED_TIME=\"7\"" "$1" && grep -qx "declare -x GIT_HTTP_LOW_SPEED_LIMIT=\"1024\"" "$1"' _ "$S/src/.ci-out/build-user-env"
check "build step: the build user's kill -9 -- -1 reached only the recording stub" grep -qx "kill -9 -- -1" "$S/setpriv-refused"

# a failed build: whatever the build user started is killed before the script stops
F="$W/build-failed"
mkdir -p "$F/src/.forgejo"
cp "$REPO/.forgejo/module-ci.sh" "$F/src/.forgejo/"
printf 'build() { echo "example build failure" >&2; return 1; }\n' > "$F/src/.forgejo/module-ci.conf"
( cd "$F/src" && "$REAL_GIT" init -q && "$REAL_GIT" add -A && "$REAL_GIT" commit -q -m "example base" ) || bad "build failed: fixture repo"
: > "$S/setpriv-refused"
(cd "$F" && env -u WORK -u OUT -u BUILD_UID PATH="$S/bin:$PATH" SERVER_URL=http://127.0.0.1:1 \
  REPOSITORY="$REPOSITORY" BASE_SHA="$("$REAL_GIT" -C "$F/src" rev-parse HEAD)" \
  timeout 60 bash "$REPO/.forgejo/module-ci.sh" build "$F/src") > "$F/out" 2>&1
RC=$?
check "build step, failed build: exits non-zero with the build's error" bash -c '[ "$1" != 0 ] && grep -q "example build failure" "$2" && ! grep -q "unbound variable" "$2"' _ "$RC" "$F/out"
check "build step, failed build: the build user's kill -9 -- -1 still reached the recording stub" grep -qx "kill -9 -- -1" "$S/setpriv-refused"

# .ci-out belongs to the build user: links that build() leaves there must not make the root half
# read or write a file outside it. build_case NAME BUILD_BODY runs the build step on a fixture whose
# build() is BUILD_BODY (with $X = a directory outside the work tree).
build_case() {
  G="$W/$1"
  mkdir -p "$G/src/.forgejo" "$G/x"
  cp "$REPO/.forgejo/module-ci.sh" "$G/src/.forgejo/"
  printf 'build() { X=%s; %s; }\n' "$G/x" "$2" > "$G/src/.forgejo/module-ci.conf"
  ( cd "$G/src" && "$REAL_GIT" init -q && "$REAL_GIT" add -A && "$REAL_GIT" commit -q -m "example base" ) || bad "$1: fixture repo"
  (cd "$G" && env -u WORK -u OUT -u BUILD_UID PATH="$S/bin:$PATH" SERVER_URL=http://127.0.0.1:1 \
    REPOSITORY="$REPOSITORY" BASE_SHA="$("$REAL_GIT" -C "$G/src" rev-parse HEAD)" \
    timeout 60 bash "$REPO/.forgejo/module-ci.sh" build "$G/src") > "$G/out" 2>&1
  RC=$?
}
build_case build-desc-link 'echo example-target > "$X/target"; ln -s "$X/target" "$OUT/desc"; : > "$OUT/module.zip"'
check "build step, desc left as a link by build(): the file it points at is not written" [ "$(cat "$G/x/target")" = example-target ]
check "build step, desc left as a link by build(): desc written as a file of its own" bash -c '[ "$1" = 0 ] && [ -f "$2" ] && [ ! -L "$2" ]' _ "$RC" "$G/src/.ci-out/desc"
build_case build-out-link 'mkdir "$X/out"; : > "$X/out/module.zip"; rm -rf "$OUT"; ln -s "$X/out" "$OUT"'
check "build step, .ci-out replaced by a link: fails without writing through it" bash -c '[ "$1" != 0 ] && [ ! -e "$2/x/out/desc" ]' _ "$RC" "$G"

# The runner's file-command files GITHUB_ENV and GITHUB_PATH (created 0666) feed the environment and
# PATH of the token-holding Release step: a line build() appends there must fail the build step. Here
# the build user owns them (the setpriv stub runs build() as the current user), so this proves the
# check; that uid 1000 cannot write them once locked is shown in the CI image. fc_case NAME BUILD_BODY:
# build_case with both files (mode 666) under $W/NAME/act, BUILD_BODY sees them as $FE and $FP.
fc_case() {
  mkdir -p "$W/$1/act"
  printf 'EXAMPLE_PREV=1\n' > "$W/$1/act/envs.txt"
  : > "$W/$1/act/pathcmd.txt"
  chmod 666 "$W/$1/act/envs.txt" "$W/$1/act/pathcmd.txt"
  GITHUB_ENV="$W/$1/act/envs.txt" GITHUB_PATH="$W/$1/act/pathcmd.txt" \
    build_case "$1" "FE=$W/$1/act/envs.txt FP=$W/$1/act/pathcmd.txt; $2"
}
fc_case build-fc-env 'echo BASH_ENV=/nonexistent/example >> "$FE"; : > "$OUT/module.zip"'
check "build step, build() appends to GITHUB_ENV: fails and says so" bash -c '[ "$1" != 0 ] && grep -q "the build changed GITHUB_ENV" "$2/out"' _ "$RC" "$G"
fc_case build-fc-path 'echo /nonexistent/example-bin >> "$FP"; : > "$OUT/module.zip"'
check "build step, build() appends to GITHUB_PATH: fails and says so" bash -c '[ "$1" != 0 ] && grep -q "the build changed GITHUB_PATH" "$2/out"' _ "$RC" "$G"
fc_case build-fc-clean ': > "$OUT/module.zip"'
check "build step, GITHUB_ENV and GITHUB_PATH left alone: built, both no longer writable by others" bash -c '[ "$1" = 0 ] && [ "$(stat -c %a "$2/act/envs.txt" "$2/act/pathcmd.txt" | tr "\n" " ")" = "644 644 " ] && [ "$(cat "$2/act/envs.txt")" = EXAMPLE_PREV=1 ]' _ "$RC" "$G"
# a link with the same content is a change too: the Release step would read whatever it points at then
fc_case build-fc-link 'cp "$FE" "$X/envs-copy"; rm -f "$FE"; ln -s "$X/envs-copy" "$FE"; : > "$OUT/module.zip"'
check "build step, build() replaces GITHUB_ENV with a link to the same content: fails and says so" bash -c '[ "$1" != 0 ] && grep -q "the build changed GITHUB_ENV" "$2/out"' _ "$RC" "$G"
# GITHUB_ENV already a link before the build: refused before build() runs, the file it points at
# keeps its mode
mkdir -p "$W/build-fc-prelink/act"
printf 'EXAMPLE_PREV=1\n' > "$W/build-fc-prelink/act/real.txt"
chmod 666 "$W/build-fc-prelink/act/real.txt"
ln -s real.txt "$W/build-fc-prelink/act/envs.txt"
GITHUB_ENV="$W/build-fc-prelink/act/envs.txt" build_case build-fc-prelink ': > "$OUT/build-ran"; : > "$OUT/module.zip"'
check "build step, GITHUB_ENV is a link: refused before build() runs, the file it points at left 666" bash -c '[ "$1" != 0 ] && grep -q "GITHUB_ENV (.*) is not a regular file" "$2/out" && [ ! -e "$2/src/.ci-out/build-ran" ] && [ "$(stat -c %a "$2/act/real.txt")" = 666 ]' _ "$RC" "$G"

# the build step ended by TERM (job cancel or timeout) while the build runs: the build user's
# processes are still killed
G="$W/build-term"
mkdir -p "$G/src/.forgejo"
cp "$REPO/.forgejo/module-ci.sh" "$G/src/.forgejo/"
printf 'build() { : > "$OUT/started"; sleep 30; }\n' > "$G/src/.forgejo/module-ci.conf"
( cd "$G/src" && "$REAL_GIT" init -q && "$REAL_GIT" add -A && "$REAL_GIT" commit -q -m "example base" ) || bad "build TERM: fixture repo"
: > "$S/setpriv-refused"
(cd "$G" && unset WORK OUT BUILD_UID && export PATH="$S/bin:$PATH" SERVER_URL=http://127.0.0.1:1 \
  REPOSITORY="$REPOSITORY" BASE_SHA="$("$REAL_GIT" -C "$G/src" rev-parse HEAD)" &&
  run_signalled TERM pid "$G/src/.ci-out/started" bash "$REPO/.forgejo/module-ci.sh" build "$G/src") > "$G/out" 2>&1
RC=$?
check "build step ended by TERM: exits non-zero" [ "$RC" != 0 ]
check "build step ended by TERM: the build user's kill -9 -- -1 still reached the recording stub" grep -qx "kill -9 -- -1" "$S/setpriv-refused"

# ---------- build step: upstream must already be in the dispatched commit ----------
# Upstream is merged and reviewed in main by hand; the build never merges it. up_case NAME
# new|merged|tagged: a local bare upstream whose main has one commit the dispatched commit lacks
# (new; tagged: with a tag named main on the dispatched commit), or is the dispatched commit
# (merged). Same stubs as the build step cases above. An
# optional third argument runs in build() before the zip is made (end it with ";").
up_case() {
  G="$W/$1"
  mkdir -p "$G/src/.forgejo"
  cp "$REPO/.forgejo/module-ci.sh" "$G/src/.forgejo/"
  printf 'UPSTREAM_URL=file://%s/upstream.git\nUPSTREAM_BRANCH=main\nbuild() { %s : > "$OUT/module.zip"; }\n' "$G" "${3:-}" > "$G/src/.forgejo/module-ci.conf"
  (
    set -e
    cd "$G/src"
    "$REAL_GIT" init -q
    "$REAL_GIT" add -A && "$REAL_GIT" commit -q -m "example base"
    "$REAL_GIT" init -q --bare "$G/upstream.git"
    if [ "$2" = merged ]; then
      "$REAL_GIT" push -q "$G/upstream.git" main:refs/heads/main
    else
      "$REAL_GIT" checkout -q -b up
      echo "upstream change" > example-upstream.txt
      "$REAL_GIT" add example-upstream.txt && "$REAL_GIT" commit -q -m "example upstream change"
      "$REAL_GIT" push -q "$G/upstream.git" up:refs/heads/main
      [ "$2" != tagged ] || "$REAL_GIT" push -q "$G/upstream.git" main:refs/tags/main
      "$REAL_GIT" checkout -q main
    fi
  )
  [ $? = 0 ] || bad "$1: fixture repos"
  UPBASE=$("$REAL_GIT" -C "$G/src" rev-parse main)
  (cd "$G" && env -u WORK -u OUT -u BUILD_UID PATH="$S/bin:$PATH" SERVER_URL=http://127.0.0.1:1 \
    REPOSITORY="$REPOSITORY" BASE_SHA="$UPBASE" \
    timeout 60 bash "$REPO/.forgejo/module-ci.sh" build "$G/src") > "$G/out" 2>&1
  RC=$?
}
up_case build-up-new new
check "build step, upstream has new commits: refuses and says to merge and review them in main first" bash -c '[ "$1" != 0 ] && grep -qF "upstream has new commits: merge and review them in main first" "$2"' _ "$RC" "$G/out"
check "build step, upstream has new commits: no merge made, nothing built" bash -c '[ "$("$1" -C "$2/src" rev-parse HEAD)" = "$3" ] && [ ! -e "$2/src/.ci-out/module.zip" ] && [ ! -e "$2/src/.ci-out/merge.bundle" ]' _ "$REAL_GIT" "$G" "$UPBASE"
up_case build-up-tagged tagged
check "build step, upstream has new commits and a tag named main on an old one: refuses, nothing built" bash -c '[ "$1" != 0 ] && grep -qF "upstream has new commits: merge and review them in main first" "$2/out" && [ ! -e "$2/src/.ci-out/module.zip" ] || { echo "     rc=$1 $(tail -n 1 "$2/out")"; exit 1; }' _ "$RC" "$G"
up_case build-up-merged merged
check "build step, upstream already in main: built from the dispatched commit" bash -c '[ "$1" = 0 ] && [ -e "$2/src/.ci-out/module.zip" ] && [ "$("$3" -C "$2/src" rev-parse HEAD)" = "$4" ]' _ "$RC" "$G" "$REAL_GIT" "$UPBASE"
check "build step, upstream already in main: release note names the upstream commit" grep -q "@main ${UPBASE:0:12}" "$G/src/.ci-out/desc"
# the release note's upstream line is the root step's own check: a file build() leaves in .ci-out
# does not replace it
up_case build-up-desc-file merged 'echo example-note > "$OUT/upstream-desc";'
check "build step, build() leaves a note file: release note still names the upstream commit" bash -c '[ "$1" = 0 ] && grep -q "@main ${2:0:12}" "$3" && ! grep -q example-note "$3" || { echo "     rc=$1 desc: $(cat "$3" 2>&1)"; exit 1; }' _ "$RC" "$UPBASE" "$G/src/.ci-out/desc"

# release env: an environment entry whose name is no shell identifier stays exported in bash and
# reaches every child; release mode must drop it. Real: the start block cut from module-ci.sh, then a
# child (env) that records its environment.
XW="$W/release-xenv"; rm -rf "$XW"; mkdir -p "$XW"
{ echo 'set -euo pipefail'; sed -n '/^# bash hands environment entries whose names are no shell identifier/,/^fi$/p' "$REPO/.forgejo/module-ci.sh"; echo 'env > "$XENV_OUT"'; } > "$XW/x.sh"
if (cd "$XW" && env 'X-TOKEN=fixture' 'A.B-TOKEN=fixture' XENV_OUT="$XW/env" bash "$XW/x.sh" release) > "$XW/err" 2>&1 && grep -q '^XENV_OUT=' "$XW/env" && ! grep -q -e '^X-TOKEN=' -e '^A\.B-TOKEN=' "$XW/env"; then
    ok "release env: an environment entry whose name is no shell identifier (X-TOKEN=..., A.B-TOKEN=...) reaches no child of release mode, the other variables do"
else
    bad "release env: an environment entry whose name is no shell identifier (X-TOKEN=..., A.B-TOKEN=...) reaches no child of release mode, the other variables do: $(grep -c -e '^X-TOKEN=' -e '^A\.B-TOKEN=' "$XW/env" 2>/dev/null) in the child, $(tail -n 1 "$XW/err")"
fi

# release token: RELEASE_TOKEN is a shell variable of module-ci.sh only; no child (curl, git, python3,
# unzip) has it in its environment (the git that git_auth() runs gets the value as a GIT_CONFIG_*
# entry only), and the workflow's fetch of module-ci.sh runs without it.
# Real: the statements from the RELEASE_TOKEN check through git_auth(), cut from module-ci.sh, and
# the Release step's run block, cut from the workflow; stubbed: curl, git and bash, which record
# whether RELEASE_TOKEN is in their environment.
EW="$W/release-env"; mkdir -p "$EW/bin"
{
    echo 'set -euo pipefail'
    echo 'SERVER_URL=https://forge.invalid REPOSITORY=example/mod'
    awk '/^: "\$\{RELEASE_TOKEN:\?\}"/ { on = 1 } on { print } on && /^git_auth\(\) \{/ { g = 1 } g && /^}$/ { exit }' "$REPO/.forgejo/module-ci.sh"
    echo 'api GET /releases > /dev/null'
    echo 'git_auth version > /dev/null'
} > "$EW/env.sh"
awk '/- name: Release/ { r = 1; next }
     r && !on && /^ *run: \|/ { match($0, /^ */); ind = RLENGTH + 2; on = 1; next }
     on && /^ *$/ { print ""; next }
     on { if (match($0, /^ */) && RLENGTH >= ind) { print substr($0, ind + 1); next } exit }' "$REPO/.forgejo/workflows/module-release.yml" > "$EW/step.sh"
for t in curl git bash; do
    printf '#!/bin/sh\nif [ -n "${RELEASE_TOKEN+x}${FORGEJO_TOKEN+x}${GITHUB_TOKEN+x}" ]; then echo "%s token-in-env"; else echo "%s clean"; fi >> "%s"\n' "$t" "$t" "$EW/calls" > "$EW/bin/$t"
    chmod 755 "$EW/bin/$t"
done
REALBASH="$(command -v bash)"
: > "$EW/calls"
if ! grep -q '^git_auth() {' "$EW/env.sh" || ! grep -q '^api() {' "$EW/env.sh"; then
    bad "release token: RELEASE_TOKEN check, api() or git_auth() not found in module-ci.sh"
elif env PATH="$EW/bin:$PATH" TMPDIR="$EW" FORGEJO_TOKEN="$(printf 'fixture-%s' forge)" GITHUB_TOKEN="$(printf 'fixture-%s' gh)" RELEASE_TOKEN=fixture-token RUN_NUMBER=7 "$REALBASH" "$EW/env.sh" > "$EW/err" 2>&1 \
    && [ "$(sort "$EW/calls" | tr '\n' ' ')" = "curl clean git clean " ]; then
    ok "release token: module-ci.sh runs curl and git without RELEASE_TOKEN, FORGEJO_TOKEN or GITHUB_TOKEN in their environment"
else
    bad "release token: in a child's environment: $(tr '\n' ' ' < "$EW/calls") $(tail -n 1 "$EW/err")"
fi
: > "$EW/calls"
if ! grep -q 'module-ci.sh release' "$EW/step.sh"; then
    bad "release token: the Release step's run block was not found in the workflow"
elif (cd "$EW" && env PATH="$EW/bin:$PATH" FORGEJO_TOKEN="$(printf 'fixture-%s' forge)" GITHUB_TOKEN="$(printf 'fixture-%s' gh)" RELEASE_TOKEN=fixture-token SERVER_URL=https://forge.invalid \
        REPOSITORY=example/mod BASE_SHA=0123 RUN_NUMBER=7 "$REALBASH" -e step.sh) > "$EW/step.err" 2>&1 \
    && [ "$(tr '\n' ' ' < "$EW/calls")" = "curl clean bash token-in-env " ]; then
    ok "release token: the Release step fetches module-ci.sh without RELEASE_TOKEN, FORGEJO_TOKEN or GITHUB_TOKEN, the script gets it"
else
    bad "release token: Release step children: $(tr '\n' ' ' < "$EW/calls") $(tail -n 1 "$EW/step.err")"
fi

# module-ci.sh prop_get under pipefail, cut from the script and run as it runs it: the first value of
# a key with many lines (module.prop in the zip is build-user data), not a SIGPIPE exit (status 141,
# no error line) from a reader that quits after line 1
PGD="$W/pipefail"; mkdir -p "$PGD"
{ printf 'id=x\nversion=v1-first\n'; awk 'BEGIN { for (i = 0; i < 40000; i++) print "version=v0-dup" }'; } > "$PGD/module.prop"
pg_out=$(bash -c 'set -euo pipefail; eval "$(sed -n "/^prop_get() /p" "$1")"; v="$(prop_get version "$2")"; echo "v=$v"' _ "$REPO/.forgejo/module-ci.sh" "$PGD/module.prop" 2>&1); pg_rc=$?
check "release: prop_get of a key on 40000 lines under pipefail: the first value, no SIGPIPE exit" [ "$pg_rc:$pg_out" = "0:v=v1-first" ]

# module-ci.sh notes() and the body lines after it, cut from the script and run in a release clone
# whose update.json names the last release 1.0-ci4: the changelog section headed "... after 1.0-ci4"
# as written (backticks, $, quotes, a versionCode line) after a blank line, not the look-alike
# "after 1.0-ci40", the older section or what follows the next heading or "---"; with no such
# section the body stays as it was (the last release is read from main's tip and the section from
# the dispatched commit: here main's tip names 1.0-ci5 and has a section after it that the
# dispatched commit, one behind, lacks); a section longer than 60000 characters JSON-escaped is cut
# before the character that would pass it (an e-acute, 6 characters escaped, that ends at 60000
# stays)
NTD="$W/notes"
rm -rf "$NTD"; mkdir -p "$NTD"; git init -q "$NTD"
printf '%s\n' '{"version": "1.0-ci4", "versionCode": 5}' > "$NTD/u.json"
printf '%s\n' '# Changelog' '' '### Fork fixes after 1.0-ci40' '' '* a look-alike' '' '### Fork fixes after 1.0-ci3' '' '* an older fix' '' \
    '### Fork fixes after 1.0-ci4' '' '* a `ctl.sh` fix for $HOME "quoted"' 'versionCode 9999' '' '## Fork fixes' '' '* a later heading' '' \
    '---' '' '## 0.9' '' '* upstream text' > "$NTD/CL.md"
(cd "$NTD" && git add -A && git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm c)
nt_prog='/^notes() {/,/^\[ -z "$NOTES" \] || BODY=/p'
nt_run() { (cd "$NTD" && CHANGELOG_PATH=CL.md UPDATE_JSON_PATH=u.json SRC_SHA="$(git rev-parse "${1:-HEAD}")" BODY="$(printf 'Built by module-release #1.\nversionCode 6')" \
    bash -c 'set -euo pipefail; eval "$(sed -n "$2" "$1")"; printf "%s" "$BODY"' _ "$REPO/.forgejo/module-ci.sh" "$nt_prog" 2>&1); }
nt_got=$(nt_run)
nt_want=$(printf '%s\n' 'Built by module-release #1.' 'versionCode 6' '' '### Fork fixes after 1.0-ci4' '' '* a `ctl.sh` fix for $HOME "quoted"' 'versionCode 9999')
printf '%s\n' '{"version": "1.0-ci5", "versionCode": 6}' > "$NTD/u.json"
printf '%s\n' '' '### Fork fixes after 1.0-ci5' '' '* only in main' >> "$NTD/CL.md"
(cd "$NTD" && git add -A && git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm c)
nt_none=$(nt_run HEAD~1)
nt_none_want=$(printf 'Built by module-release #1.\nversionCode 6')
# "### Fork fixes after 1.0-ci5" (28), a blank line (2 newlines, 4 escaped), 59962 x and the e-acute
# (6 escaped) reach 60000 exactly: kept; the space after it passes 60000 and is cut
nt_x=$(printf '%059962d' 0 | tr 0 x)$(printf '\303\251')
printf '%s\n' '### Fork fixes after 1.0-ci5' '' "$nt_x and more" > "$NTD/CL.md"
(cd "$NTD" && git add -A && git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm c)
nt_cut=$(nt_run)
nt_cut_want=$(printf '%s\n' 'Built by module-release #1.' 'versionCode 6' '' '### Fork fixes after 1.0-ci5' '' "$nt_x")
check "release body: the changelog section after the last release, as written, after a blank line; not a look-alike, the older one or what follows the next heading" [ "$nt_got" = "$nt_want" ]
check "release body: no section after the last release (main's tip) in the dispatched commit's changelog: the body as it was" [ "$nt_none" = "$nt_none_want" ]
check "release body: a section over 60000 characters JSON-escaped: cut before the character that passes it" [ "$nt_cut" = "$nt_cut_want" ]

exit 0
