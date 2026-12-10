# syntax = docker/dockerfile:latest

ARG ALPINE_VERSION=3.18

FROM alpine:${ALPINE_VERSION}

RUN apk add --no-cache curl jq

COPY vpn-heal.sh /vpn-heal.sh

HEALTHCHECK --interval=5s CMD pgrep -f vpn-heal.sh || exit 1

ENTRYPOINT ["/vpn-heal.sh"]