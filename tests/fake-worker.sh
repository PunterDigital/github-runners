#!/bin/bash
# The process name "Runner.Worker" is how the manager sees that a job runs.
echo left-behind > /tmp/from-a-job
sleep "$1"
