#!/bin/bash
# Beats once a second, and ends after one job, as a runner for one job does.
while true; do
    job=$(curl -s --max-time 2 "http://host.docker.internal:18267/beat/$ACTIONS_RUNNER_INPUT_JITCONFIG" | jq -r .job)
    if [ -n "$job" ]; then /actions-runner/Runner.Worker "$job"; exit 0; fi
    sleep 1
done
