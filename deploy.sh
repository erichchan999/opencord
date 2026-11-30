#!/bin/sh
# opencord - move a running deployment to another commit, safely.
#
#   ./deploy.sh <commit> [--force]
#
# Runs on the machine that hosts opencord, in its git clone, with secrets/
# filled in. deploy.ps1 runs it there over SSH from a Windows machine.
#
#   1. Check out the commit, build the images and run the bridge's unit tests.
#      The running version is left alone; if this fails, the folder goes back.
#   2. Wait until no request is running, for up to WAIT_SECONDS (default 1800):
#      restarting the agent loses a request in progress. --force skips this.
#   3. Restart, then check every container is up and the bot is ready in each
#      server. If not, go back to the commit that was running before.
#
# The work is inside main() so the whole script is read before it runs, even
# though it checks out other versions of this file.
set -eu

WAIT_SECONDS="${WAIT_SECONDS:-1800}"

say() { printf 'deploy: %s\n' "$*"; }
fail() { printf 'deploy: %s\n' "$*" >&2; exit 1; }

compose() {
    docker compose --project-directory "$PWD" -f "$PWD/compose.yaml" "$@" </dev/null
}

short() { git rev-parse --short "$1"; }

# Builds the images for the checked-out commit, labelled with revision $1.
build() {
    export OPENCORD_REVISION="$1"
    if ! compose build --progress plain >"$log" 2>&1; then
        tail -n 40 "$log"
        return 1
    fi
}

run_tests() {
    if ! docker build --target test --progress plain -t opencord-bridge-test discord-bridge </dev/null >"$log" 2>&1; then
        tail -n 40 "$log"
        return 1
    fi
}

# What is in progress, or nothing: requests the bridge is following (also
# those waiting on an answer) and sessions the agent is working on.
busy() {
    bridge="$(compose ps -q discord-bridge 2>/dev/null)" || bridge=""
    agent="$(compose ps -q opencode-agent 2>/dev/null)" || agent=""
    if [ -n "$bridge" ]; then
        docker exec "$bridge" python -c '
import json, os
state = json.load(open(os.environ.get("STATE_FILE", "/data/threads.json")))
running = [t for t, entry in state.get("threads", {}).items() if entry.get("turn")]
if running:
    print("threads " + " ".join(running))
' 2>/dev/null || true
    fi
    if [ -n "$agent" ]; then
        status="$(docker exec -u node "$agent" sh -c 'curl -fsS -m 10 -u "opencode:$OPENCODE_SERVER_PASSWORD" "http://127.0.0.1:4096/session/status?directory=/work/sandbox"' 2>/dev/null)" || status="{}"
        if [ "$(printf '%s' "$status" | tr -d '[:space:]')" != "{}" ]; then
            printf 'sessions %s\n' "$(printf '%s' "$status" | grep -o '"ses_[^"]*"' | tr -d '"' | tr '\n' ' ')"
        fi
    fi
}

wait_idle() {
    if [ "$force" = yes ]; then
        say "--force: restarting without waiting for running requests"
        return 0
    fi
    waited=0
    while :; do
        what="$(busy)"
        [ -z "$what" ] && return 0
        [ "$waited" -ge "$WAIT_SECONDS" ] && return 1
        if [ $((waited % 60)) -eq 0 ]; then
            say "waiting for running requests to finish ($(echo $what))"
        fi
        sleep 10
        waited=$((waited + 10))
    done
}

# Starts the built images, labelled with revision $1, and waits for them.
start() {
    export OPENCORD_REVISION="$1"
    compose up -d --remove-orphans --wait --wait-timeout 180
}

# True once the bridge has logged in and finished setting up every server it
# works in, and that stays so for a few seconds (servers come up one by one).
ready() {
    bridge="$(compose ps -q discord-bridge)"
    [ -n "$bridge" ] || return 1
    since="$(docker inspect --format '{{.State.StartedAt}}' "$bridge")"
    last=""
    tries=0
    while [ "$tries" -lt 40 ]; do
        [ "$(docker inspect --format '{{.State.Status}}' "$bridge")" = running ] || return 1
        logs="$(docker logs --since "$since" "$bridge" 2>&1)"
        working="$(printf '%s\n' "$logs" | grep -c ': working in #' || true)"
        done_count="$(printf '%s\n' "$logs" | grep -c ': slash commands ready' || true)"
        now="$working/$done_count"
        if [ "$done_count" -ge 1 ] && [ "$done_count" -ge "$working" ] && [ "$now" = "$last" ]; then
            say "bot is ready in $done_count server(s)"
            return 0
        fi
        last="$now"
        sleep 3
        tries=$((tries + 1))
    done
    return 1
}

show_logs() {
    say "last log lines:"
    compose logs --no-color --tail 30 2>&1 | grep -viE 'token|password' || true
}

main() {
    [ $# -ge 1 ] || fail "usage: ./deploy.sh <commit> [--force]"
    want="$1"
    force=no
    [ "${2:-}" = --force ] && force=yes

    [ -f compose.yaml ] && [ -d .git ] || fail "run this in the opencord folder"
    [ -z "$(git status --porcelain)" ] ||
        fail "this folder has local changes (see git status). Deploys only run from a clean clone."
    git fetch -q origin
    sha="$(git rev-parse -q --verify "$want^{commit}")" || fail "unknown commit $want. Is it pushed?"
    prev="$(git rev-parse HEAD)"
    log="$(mktemp)"
    trap 'rm -f "$log"' EXIT

    say "deploying $(git log -1 --format='%h %s' "$sha")"
    [ "$prev" = "$sha" ] || say "replacing $(git log -1 --format='%h %s' "$prev")"

    git checkout -q --detach "$sha"
    rev="$(short HEAD)"
    say "building images and running the unit tests (the bot keeps running)"
    if ! build "$rev" || ! run_tests; then
        git checkout -q --detach "$prev"
        build "$(short "$prev")" >/dev/null 2>&1 || true
        fail "the build or the unit tests failed. Nothing was restarted."
    fi

    if ! wait_idle; then
        git checkout -q --detach "$prev"
        build "$(short "$prev")" >/dev/null 2>&1 || true
        fail "requests were still running after ${WAIT_SECONDS}s. Nothing was restarted. Try again later, or use --force."
    fi

    say "restarting"
    if start "$rev" && ready; then
        say "deployed $rev"
        return 0
    fi

    show_logs
    [ "$prev" != "$sha" ] || fail "$rev did not come back up, and there is no earlier commit to go back to."
    old="$(short "$prev")"
    say "$rev did not come back up. Going back to $old."
    git checkout -q --detach "$prev"
    if build "$old" && start "$old" && ready; then
        fail "the deploy failed. $old is running again."
    fi
    show_logs
    fail "the deploy failed, and so did going back to $old. Check ./start.sh --logs."
}

[ -f "$0" ] && cd "$(dirname "$0")"
main "$@"
exit
