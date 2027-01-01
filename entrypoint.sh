#!/bin/bash
# Runs one job, then ends. The manager signed this runner up at GitHub and passes the
# result in ACTIONS_RUNNER_INPUT_JITCONFIG, which is good for this one runner only.
set -euo pipefail

: "${ACTIONS_RUNNER_INPUT_JITCONFIG:?the manager sets this}"

cd /actions-runner
exec ./run.sh
