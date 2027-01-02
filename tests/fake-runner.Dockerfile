# The real entrypoint.sh with a stand-in for GitHub's runner program.
FROM docker:29.10.2-cli
RUN apk add --no-cache bash curl jq
COPY entrypoint.sh /entrypoint.sh
COPY tests/fake-run.sh /actions-runner/run.sh
COPY tests/fake-worker.sh /actions-runner/Runner.Worker
RUN chmod +x /entrypoint.sh /actions-runner/*
ENTRYPOINT ["/entrypoint.sh"]
