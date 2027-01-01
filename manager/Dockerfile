# The manager: starts a fresh pair of containers for every job. It runs no jobs itself.
FROM docker:29.10.2-cli@sha256:cc8dfc3346c62e18fef4a763004e6a4a09edbe23c2796b5a531bc416fea27439

RUN apk add --no-cache bash curl jq

COPY manager.sh /manager.sh
ENTRYPOINT ["bash", "/manager.sh"]
