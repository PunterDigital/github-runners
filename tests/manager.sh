#!/bin/bash
# Tests manager/manager.sh against a stand-in for GitHub. Needs Docker Desktop (for
# host.docker.internal) and takes about 5 minutes: bash tests/manager.sh
# On a busy machine: SLOW=4 bash tests/manager.sh
set -euo pipefail
cd "$(dirname "$0")/.."
export MSYS_NO_PATHCONV=1

P=punter-test
URL=http://127.0.0.1:18267
pass() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; docker logs "$P-manager" 2>&1 | tail -40; exit 1; }
until_true() { # <seconds> <what> <command...>
    local end=$((SECONDS + $1 * ${SLOW:-1})) what=$2; shift 2
    until "$@" >/dev/null 2>&1; do [ $SECONDS -lt $end ] || fail "$what"; sleep 1; done
    pass "$what"
}
id() { docker inspect -f '{{index .Config.Labels "punter-runner.id"}}' "$P-$1" 2>/dev/null; }
changed() { local now; now=$(id "$1") && [ -n "$now" ] && [ "$now" != "$2" ]; }
online() { curl -sf -H 'Authorization: Bearer secret-token' "$URL/orgs/x/actions/runners/$(id "$1")" | grep -q online; }
logged() { docker logs "$P-manager" 2>&1 | grep -q "$1"; }
manager() {
    docker run -d --name "$P-manager" -v /var/run/docker.sock:/var/run/docker.sock \
        -e GITHUB_API_URL=http://host.docker.internal:18267 -e ORG_NAME=x -e ACCESS_TOKEN=secret-token \
        -e RUNNER_IMAGE="$P-runner" -e RUNNER_NAME_PREFIX="$P" -e RUNNERS=2 -e RUNNER_CPUS=2 \
        -e RUNNER_MEMORY=1g -e DOCKER_MEMORY=2g \
        -e CHECK_SECONDS=2 -e LOST_SECONDS=12 -e RETRY_SECONDS=2 -e RETRY_MAX_SECONDS=8 "$P-manager" >/dev/null
}
clean() {
    docker rm -fv "$P-manager" "$P-github" "$P-1" "$P-2" "$P-1-docker" "$P-2-docker" >/dev/null 2>&1 || true
    docker volume rm "$P-1-docker" "$P-2-docker" >/dev/null 2>&1 || true
    docker network rm "$P-1" "$P-2" >/dev/null 2>&1 || true
}
trap clean EXIT
clean

docker build -q -t "$P-manager" manager >/dev/null
docker build -q -t "$P-runner" -f tests/fake-runner.Dockerfile . >/dev/null
docker build -q -t "$P-github" - >/dev/null <<DOCKERFILE
FROM python:3-alpine
RUN echo '$(base64 <tests/fake-github.py | tr -d '\r\n')' | base64 -d > /app.py
CMD ["python", "/app.py"]
DOCKERFILE
docker run -d --name "$P-github" -p 127.0.0.1:18267:80 "$P-github" >/dev/null
until_true 20 "the stand-in for GitHub runs" curl -sf "$URL/test/refuse/3"

manager
until_true 90 "both runners come up after three refused sign-ups" eval 'online 1 && online 2'
logged 'next try in 2 s' && logged 'next try in 4 s' || fail "the pauses grow"
pass "the pauses grow"

docker exec "$P-1" env | grep -q secret-token && fail "the runner has the token"
docker inspect "$P-1" "$P-1-docker" | grep -q secret-token && fail "the runner's settings hold the token"
docker exec "$P-1" test -e /var/run/docker.sock && fail "the runner has the machine's Docker"
[ "$(docker inspect -f '{{.HostConfig.Privileged}}' "$P-1" "$P-1-docker" | sort -u)" = false ] || fail "privileged"
pass "no token, no Docker of the machine, not privileged"

docker exec "$P-1" docker run --rm --cpus 1 --memory 64m alpine:3 true || fail "docker run inside a runner"
docker exec "$P-1" docker info --format '{{.SecurityOptions}}' | grep -q rootless || fail "its Docker has root rights"
docker exec "$P-1" docker run -d --name web -p 127.0.0.1:8088:80 nginx:stable-alpine >/dev/null 2>&1
until_true 15 "a service container answers on localhost" docker exec "$P-1" curl -sf http://127.0.0.1:8088
[ -z "$(docker exec "$P-2" docker ps -aq)" ] || fail "runner 2 sees the containers of runner 1"
pass "each runner has its own Docker"

old=$(id 1); container=$(docker inspect -f '{{.Id}}' "$P-1")
curl -sf "$URL/test/job/$old/3" >/dev/null
until_true 60 "a new runner after a job" changed 1 "$old"
until_true 30 "and it is online" online 1
[ "$(docker inspect -f '{{.Id}}' "$P-1")" != "$container" ] || fail "the same container"
docker exec "$P-1" test -e /tmp/from-a-job && fail "a file of the last job is still there"
[ -z "$(docker exec "$P-1" docker ps -aq)" ] || fail "a container of the last job is still there"
pass "nothing of the last job is left"

old=$(id 1); two=$(id 2)
docker network disconnect "$P-1" "$P-1-docker"
until_true 90 "an idle runner without a network is replaced" changed 1 "$old"
logged 'replaced: waiting for work, but GitHub says offline' || fail "the log says why"
pass "the log says why"
[ "$(id 2)" = "$two" ] || fail "the other runner was replaced too"
until_true 30 "it is online again" online 1

old=$(id 2)
curl -sf "$URL/test/job/$old/$((150 * ${SLOW:-1}))" >/dev/null
until_true 10 "runner 2 is busy" docker exec "$P-2" pgrep -x Runner.Worker
docker network disconnect "$P-2" "$P-2-docker"
sleep 20
[ "$(id 2)" = "$old" ] || fail "a busy runner was replaced"
pass "a busy runner without a network is left alone"

docker stop -t 60 "$P-manager" >/dev/null
docker inspect "$P-1" >/dev/null 2>&1 && fail "the idle runner is still there after the manager stopped"
[ "$(id 2)" = "$old" ] || fail "the busy runner went with the manager"
docker rm "$P-manager" >/dev/null
manager
until_true 30 "the next manager takes the busy runner over" logged 'took over a runner'
until_true 200 "and replaces it after its job" changed 2 "$old"
echo "all passed"
