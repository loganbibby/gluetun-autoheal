FROM alpine:3.18

RUN apk add --no-cache tinyproxy

COPY entrypoint.sh /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
