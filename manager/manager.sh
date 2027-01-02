#!/bin/bash
# Keeps RUNNERS GitHub Actions runners waiting for work. Every job gets a fresh pair of
# containers, and both are deleted after it:
#
#   <prefix>-<n>         the runner. No token, no access to the machine's Docker.
#   <prefix>-<n>-docker  its own Docker, run without root rights on the machine.
#
# A runner that waits for work but that GitHub has not seen for LOST_SECONDS is replaced.
# One that is busy with a job is never touched.
set -uo pipefail

: "${ORG_NAME:?ORG_NAME is required}"
: "${ACCESS_TOKEN:?ACCESS_TOKEN is required}"

RUNNERS="${RUNNERS:-2}"
RUNNER_IMAGE="${RUNNER_IMAGE:-punter-runner-full:latest}"
DOCKER_IMAGE="${DOCKER_IMAGE:-docker:29.10.2-dind-rootless@sha256:e56c5ebc87cf108b571f65b11955793eeeda593c7ef40565e368a222c28f9ad9}"
PREFIX="${RUNNER_NAME_PREFIX:-punter-runner}"
RUNNER_GROUP_ID="${RUNNER_GROUP_ID:-1}"
LABELS="${LABELS:-self-hosted,linux,x64}"
RUNNER_CPUS="${RUNNER_CPUS:-4}"
RUNNER_MEMORY="${RUNNER_MEMORY:-4g}"
DOCKER_MEMORY="${DOCKER_MEMORY:-3g}"
DOCKER_APPARMOR="${DOCKER_APPARMOR:-unconfined}"
API="${GITHUB_API_URL:-https://api.github.com}/orgs/${ORG_NAME}/actions/runners"
CHECK_SECONDS="${CHECK_SECONDS:-30}"
LOST_SECONDS="${LOST_SECONDS:-300}"
RETRY_SECONDS="${RETRY_SECONDS:-5}"
RETRY_MAX_SECONDS="${RETRY_MAX_SECONDS:-300}"

# The user that the image docker:*-dind-rootless runs as.
DOCKER_UID=1000
LABEL="punter-runner.slot"

log() { echo "$(date -u +%FT%TZ) [${SLOT:-manager}] $*"; }

# api <method> <path> [json]: the answer, then the HTTP status on a line of its own. The
# token goes in through a file descriptor, so it is in no process list.
api() {
    curl -sS --max-time 30 -X "$1" -w '\n%{http_code}' \
        -H @<(printf 'Authorization: Bearer %s\n' "$ACCESS_TOKEN") \
        -H 'Accept: application/vnd.github+json' \
        ${3:+--data "$3"} "${API}$2"
}

runner() { echo "${PREFIX}-$1"; }

is_running() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ]; }

# busy, idle, or nothing when the container gives no answer.
activity() {
    timeout 20 docker exec "$(runner "$1")" \
        sh -c 'if pgrep -x Runner.Worker >/dev/null; then echo busy; else echo idle; fi' 2>/dev/null
}

# What GitHub says: online, offline, gone, or unknown when it can't be asked.
github_status() {
    local answer code
    answer=$(api GET "/$1" 2>/dev/null) || { echo unknown; return; }
    code=${answer##*$'\n'}
    case "$code" in
        200) jq -r '.status // "unknown"' <<<"${answer%$'\n'*}" 2>/dev/null || echo unknown ;;
        404) echo gone ;;
        *) echo unknown ;;
    esac
}

clean() {
    local name; name=$(runner "$1")
    docker rm -fv "$name" "$name-docker" >/dev/null 2>&1
    docker volume rm -f "$name-docker" >/dev/null 2>&1
    docker network rm "$name" >/dev/null 2>&1
    return 0
}

start() {
    local slot=$1 name answer code body config id
    name=$(runner "$slot")

    # No shared network: one job can't reach another one's containers.
    docker network create --label "$LABEL=$slot" "$name" >/dev/null || return 1
    docker volume create --label "$LABEL=$slot" "$name-docker" >/dev/null || return 1
    docker run --rm -u 0 --network none --entrypoint chown -v "$name-docker:/docker" "$DOCKER_IMAGE" \
        "$DOCKER_UID:$DOCKER_UID" /docker || return 1

    # Not --privileged: these are the exact rights that Docker without root needs.
    docker run -d --name "$name-docker" --label "$LABEL=$slot" --network "$name" \
        --cpus "$RUNNER_CPUS" --memory "$DOCKER_MEMORY" --memory-swap "$DOCKER_MEMORY" \
        --security-opt seccomp=unconfined --security-opt apparmor="$DOCKER_APPARMOR" \
        --security-opt systempaths=unconfined --security-opt label=disable \
        --device /dev/net/tun -v "$name-docker:/docker" "$DOCKER_IMAGE" \
        dockerd --host=unix:///docker/docker.sock --group root >/dev/null || return 1

    local tries=0
    until docker exec -e DOCKER_HOST=unix:///docker/docker.sock "$name-docker" docker version >/dev/null 2>&1; do
        tries=$((tries + 1))
        if [ "$tries" -ge 60 ] || ! is_running "$name-docker"; then
            log "its own Docker did not start. Last lines of its log:"
            docker logs --tail 15 "$name-docker" 2>&1
            return 1
        fi
        sleep 1
    done

    # Sign up for one job. Only the answer goes to the runner, never ACCESS_TOKEN.
    body=$(jq -nc --arg name "$name-$(date +%s)-$RANDOM" --argjson group "$RUNNER_GROUP_ID" --arg labels "$LABELS" \
        '{name: $name, runner_group_id: $group, labels: ($labels | split(",")), work_folder: "_work"}')
    answer=$(api POST /generate-jitconfig "$body") || { log "could not reach GitHub to sign up"; return 1; }
    code=${answer##*$'\n'}
    answer=${answer%$'\n'*}
    if [ "$code" != 201 ]; then
        log "GitHub refused the sign-up: HTTP $code $(jq -r '.message // empty' <<<"$answer" 2>/dev/null)"
        return 1
    fi
    config=$(jq -r .encoded_jit_config <<<"$answer")
    id=$(jq -r .runner.id <<<"$answer")

    ACTIONS_RUNNER_INPUT_JITCONFIG="$config" docker run -d --init --name "$name" \
        --label "$LABEL=$slot" --label "punter-runner.id=$id" \
        --network "container:$name-docker" --cpus "$RUNNER_CPUS" \
        --memory "$RUNNER_MEMORY" --memory-swap "$RUNNER_MEMORY" --shm-size 1g \
        --security-opt label=disable --group-add "$DOCKER_UID" \
        -v "$name-docker:/docker" -e DOCKER_HOST=unix:///docker/docker.sock \
        -e ACTIONS_RUNNER_INPUT_JITCONFIG "$RUNNER_IMAGE" >/dev/null || return 1

    log "runner $id is up ($(jq -r .runner.name <<<"$answer"))"
}

# Returns when the runner is finished or has to be replaced.
watch_runner() {
    local slot=$1 name id status lost_since=0 now
    name=$(runner "$slot")
    id=$(docker inspect -f '{{index .Config.Labels "punter-runner.id"}}' "$name")

    while is_running "$name"; do
        nap "$CHECK_SECONDS"
        status=$(github_status "$id")
        case "$status" in
            online) lost_since=0; continue ;;
            # GitHub can't be asked, so a new runner could not sign up either.
            unknown) continue ;;
        esac

        # Ask the runner last: what counts is what it does right now.
        case "$(activity "$slot")" in
            idle) ;;
            busy) lost_since=0; continue ;;
            *) is_running "$name" && log "GitHub says $status, but the container gives no answer. Left alone: it may be busy."
               continue ;;
        esac

        now=$(date +%s)
        [ "$lost_since" -eq 0 ] && lost_since=$now
        if [ $((now - lost_since)) -ge "$LOST_SECONDS" ]; then
            log "replaced: waiting for work, but GitHub says $status for $((now - lost_since)) s. Last lines of its log:"
            docker logs --tail 15 "$name" 2>&1
            return
        fi
    done

    log "runner $id ended with code $(docker inspect -f '{{.State.ExitCode}}' "$name" 2>/dev/null)"
}

# A sleep that a stop signal can interrupt.
nap() { sleep "$1" & wait $!; }

# An update of the manager: take the idle runner away, leave a busy one to the next manager.
stop_slot() {
    trap '' TERM INT
    if is_running "$(runner "$SLOT")" && [ "$(activity "$SLOT")" != idle ]; then
        log "stopping. The runner may be busy, so it stays and the next manager takes it over."
    else
        clean "$SLOT"
    fi
    exit 0
}

run_slot() {
    local pause=$RETRY_SECONDS began
    SLOT=$1
    trap stop_slot TERM INT

    while true; do
        if is_running "$(runner "$SLOT")"; then
            log "took over a runner that is still at work"
        else
            clean "$SLOT"
            if ! start "$SLOT"; then
                clean "$SLOT"
                log "could not start a runner, next try in $pause s"
                nap "$pause"
                pause=$((pause * 2 > RETRY_MAX_SECONDS ? RETRY_MAX_SECONDS : pause * 2))
                continue
            fi
        fi

        began=$(date +%s)
        watch_runner "$SLOT"
        clean "$SLOT"

        # A runner that ends at once, again and again, must not ask GitHub non-stop.
        if [ $(($(date +%s) - began)) -lt 10 ]; then
            log "that was quick, next one in $pause s"
            nap "$pause"
            pause=$((pause * 2 > RETRY_MAX_SECONDS ? RETRY_MAX_SECONDS : pause * 2))
        else
            pause=$RETRY_SECONDS
        fi
    done
}

# Runners above the number now wanted: gone if idle, left to finish if busy.
retire_extra_slots() {
    local slot
    for slot in $(docker ps -aq --filter "label=$LABEL" | xargs -r docker inspect -f "{{index .Config.Labels \"$LABEL\"}}" | sort -un); do
        [ "$slot" -le "$RUNNERS" ] && continue
        if is_running "$(runner "$slot")" && [ "$(activity "$slot")" != idle ]; then
            log "runner $slot is one too many. It may be busy, so it is left to finish."
        else
            clean "$slot"
        fi
    done
}

if [ "$DOCKER_APPARMOR" = unconfined ] && [ "$(docker run --rm --network none --entrypoint cat "$DOCKER_IMAGE" /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null)" = 1 ]; then
    log "this machine probably blocks Docker without root. See \"On the machine\" in README.md."
fi

log "$RUNNERS runners, each up to $RUNNER_CPUS cores, $RUNNER_MEMORY for the job and $DOCKER_MEMORY for its Docker"
retire_extra_slots
slots=()
trap 'kill -TERM "${slots[@]}" 2>/dev/null; wait; exit 0' TERM INT
for slot in $(seq 1 "$RUNNERS"); do
    run_slot "$slot" &
    slots+=($!)
done
wait
