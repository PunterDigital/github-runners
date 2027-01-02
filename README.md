# github-runners

Self-hosted GitHub Actions runners for PunterDigital's private repositories. Public repositories use GitHub's own machines.

## How it works

`docker compose up` starts one **manager**. The manager keeps a number of runners waiting for work, and every job gets its own pair
of containers, which are deleted after that one job:

| Container | What |
|---|---|
| `punter-runner-<n>` | Runs the job (`Dockerfile`). It can sign up once, for one job, and never sees the GitHub token. |
| `punter-runner-<n>-docker` | The job's own Docker, which runs without root rights on the machine. Service containers and `docker run` go here. |

Jobs share nothing: no work folder, no network, no Docker, no cache. Only the manager can reach the machine's Docker.

**A runner that lost GitHub** is replaced by itself after 5 minutes, but only when it waits for work. One that is busy with a job is
never touched. When GitHub can't be reached or refuses a sign-up, the manager tries again after 5 seconds, then 10, 20, and so on up to
5 minutes. `docker compose logs manager` says why each runner was replaced.

**Not possible in a job here:** `container:` in a workflow, and actions that are themselves a Docker image, because the job's Docker
can't see the work folder. `services:`, `docker build` and piping files into `docker run` work.

## Settings

In `.env` next to `docker-compose.yml`:

| Name | Default | What |
|---|---|---|
| `GITHUB_PAT` | | Needed. A fine-grained token of the organisation with only "Self-hosted runners: read and write". |
| `RUNNERS` | 2 | How many jobs can run at the same time. |
| `RUNNER_CPUS` | 4 | Most cores a job may use, and the same again for its Docker. |
| `RUNNER_MEMORY` | 4g | Most memory for the job itself. |
| `DOCKER_MEMORY` | 3g | Most memory for the job's Docker, service containers included. |
| `DOCKER_APPARMOR` | `unconfined` | See "On the machine". |
| `RUNNER_GROUP_ID` | 1 | The runner group at GitHub; 1 is "Default". |

**How many runners.** Keep `RUNNERS` × (`RUNNER_MEMORY` + `DOCKER_MEMORY`) under the machine's memory, with 2 GB left for the
system. More runners than half the cores doesn't make a full queue faster: the jobs then only share the same cores. The defaults are
for 4 cores and 16 GB.

## On the machine

Ubuntu 23.10 and newer stop programs without root rights from making the kind of sandbox that the job's Docker needs. The manager's log
says so when that is the case. Allow it for these containers only:

```sh
sudo tee /etc/apparmor.d/punter-runner-docker >/dev/null <<'PROFILE'
abi <abi/4.0>,
include <tunables/global>
profile punter-runner-docker flags=(unconfined) {
  userns,
}
PROFILE
sudo apparmor_parser -r /etc/apparmor.d/punter-runner-docker
echo 'DOCKER_APPARMOR=punter-runner-docker' >> .env
```

The image is very large. Look with `df -h` that the disk has about 150 GB free before the first build, which can take more than half
an hour. Build it first (`docker compose build`), while the old runners still work.

To start or update, at a moment when no job runs:

```sh
git pull
docker compose up -d --build --remove-orphans
docker compose logs -f manager    # "runner ... is up" for each runner
```

An update of the manager takes idle runners away. One that is busy stays, and the new manager takes it over.

## Versions

Everything that goes into the images is fixed, so a rebuild changes nothing by surprise:

- **The base image:** the digest in `Dockerfile`. Its tags move every week and old ones have no name of their own, so note the date with it.
- **GitHub's runner program:** `RUNNER_VERSION` and `RUNNER_SHA256` (the hash is in the release notes). GitHub stops giving work to
  runners that are more than 30 days behind, and a runner for one job doesn't keep an update, so raise this about once a month.
- **Docker:** the digest in `manager/Dockerfile`, and `DOCKER_IMAGE` in `manager/manager.sh`. Keep them on the same version.
- **Playwright:** `PLAYWRIGHT_VERSIONS`, when an app moves on.

Use versions that are at least 7 days old.

## Test

`bash tests/manager.sh` runs the manager against a stand-in for GitHub, with Docker Desktop: sign-up with refusals, a clean start after a
job, a cut network for an idle and for a busy runner, and an update of the manager during a job.
