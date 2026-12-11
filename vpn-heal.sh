#!/usr/bin/env sh

set -e
# shellcheck disable=2039
set -o pipefail

DOCKER_SOCK=${DOCKER_SOCK:-/var/run/docker.sock}
UNIX_SOCK=""
CURL_TIMEOUT=${CURL_TIMEOUT:-30}

PRIMARY_CONTAINER=${PRIMARY_CONTAINER:-gluetun}
PROXY_URL=${PROXY_URL:-http://gluetun:8888}
HTTPPROXY_USER=${HTTPPROXY_USER:-""}
HTTPPROXY_PASSWORD=${HTTPPROXY_PASSWORD:-""}
CHECK_URL=${CHECK_URL:-https://google.com}
CHECK_INTERVAL=${CHECK_INTERVAL:-30}
CHECK_TIMEOUT=${CHECK_TIMEOUT:-10}
HEALTHY_TIMEOUT=${HEALTHY_TIMEOUT:-300}
HEALTHY_POLL_INTERVAL=${HEALTHY_POLL_INTERVAL:-10}
RESTART_INTERVAL=${RESTART_INTERVAL:-86400}
STOP_TIMEOUT=${STOP_TIMEOUT:-10}
DEPENDENT_CONTAINERS=${DEPENDENT_CONTAINERS:-""}
AUTODETECT_DEPENDENTS=${AUTODETECT_DEPENDENTS:-true}
DISCORD_WEBHOOK_URL=${DISCORD_WEBHOOK_URL:-""}
NOTIFY_ON_RESTART=${NOTIFY_ON_RESTART:-false}
ALERT_COOLDOWN=${ALERT_COOLDOWN:-3600}
STARTUP_DELAY=${STARTUP_DELAY:-0}
STARTUP_GRACE_PERIOD=${STARTUP_GRACE_PERIOD:-120}

# only use unix domain socket if no TCP endpoint is defined
case "${DOCKER_SOCK}" in
  "tcp://"*) HTTP_ENDPOINT="$(echo "${DOCKER_SOCK}" | sed 's#tcp://#http://#')"
             ;;
  "tcps://"*) HTTP_ENDPOINT="$(echo "${DOCKER_SOCK}" | sed 's#tcps://#https://#')"
             CA="--cacert /certs/ca.pem"
             CLIENT_KEY="--key /certs/client-key.pem"
             CLIENT_CERT="--cert /certs/client-cert.pem"
             ;;
  *)         HTTP_ENDPOINT="http://localhost"
             UNIX_SOCK="--unix-socket ${DOCKER_SOCK}"
             ;;
esac

LAST_ALERT=0
START_TIME=$(date +%s)
# true while the primary was restarted but its dependents have not been yet
PENDING_DEPENDENTS=false

log() {
  echo "$(date +%d-%m-%Y" "%H:%M:%S) $*"
}

log_err() {
  echo "$(date +%d-%m-%Y" "%H:%M:%S) $*" >&2
}

# sleep in the background so the SIGTERM trap fires immediately
nap() {
  sleep "$1" &
  wait $!
}

docker_curl() {
  # shellcheck disable=SC2086
  curl --max-time "${CURL_TIMEOUT}" --no-buffer -s \
  ${CA} ${CLIENT_KEY} ${CLIENT_CERT} \
  ${UNIX_SOCK} \
  "$@"
}

container_inspect() {
  docker_curl -f "${HTTP_ENDPOINT}/containers/$1/json"
}

restart_container() {
  docker_curl -f -X POST "${HTTP_ENDPOINT}/containers/$1/restart?t=${STOP_TIMEOUT}"
}

# prints one of: healthy, unhealthy, starting, none (no healthcheck), stopped
docker_health_status() {
  container_inspect "$PRIMARY_CONTAINER" | \
    jq -r 'if .State.Running then (.State.Health.Status // "none") else "stopped" end'
}

# prints seconds since the primary container last started
uptime_seconds() {
  container_inspect "$PRIMARY_CONTAINER" | \
    jq -r 'if .State.Running then ((now | floor) - (.State.StartedAt | sub("\\.[0-9]+"; "") | fromdateiso8601)) else empty end'
}

# true (and logs) while the primary is younger than STARTUP_GRACE_PERIOD; a missing primary counts from this script's start
in_startup_grace() {
  local age

  [ "$STARTUP_GRACE_PERIOD" -gt 0 ] || return 1
  age=$(container_inspect "$PRIMARY_CONTAINER" | \
    jq -r '(now | floor) - (.Created | sub("\\.[0-9]+"; "") | fromdateiso8601)') || age=$(( $(date +%s) - START_TIME ))
  if [ "$age" -lt "$STARTUP_GRACE_PERIOD" ]
  then
    log "$PRIMARY_CONTAINER is ${age}s old, within the ${STARTUP_GRACE_PERIOD}s startup grace period"
    return 0
  fi
  return 1
}

# sets PROXY_ERROR to curl's message when the check fails
is_proxy_ok() {
  if [ -n "$HTTPPROXY_USER" ]
  then
    PROXY_ERROR=$(curl -fsS --max-time "$CHECK_TIMEOUT" -x "$PROXY_URL" --proxy-user "${HTTPPROXY_USER}:${HTTPPROXY_PASSWORD}" -o /dev/null "$CHECK_URL" 2>&1)
  else
    PROXY_ERROR=$(curl -fsS --max-time "$CHECK_TIMEOUT" -x "$PROXY_URL" -o /dev/null "$CHECK_URL" 2>&1)
  fi
}

is_healthy() {
  local status

  status=$(docker_health_status) || status="missing"
  if [ "$status" != "healthy" ]
  then
    log "$PRIMARY_CONTAINER docker health status is '$status'"
    return 1
  fi

  if ! is_proxy_ok
  then
    log "$CHECK_URL is not reachable via proxy $PROXY_URL ($PROXY_ERROR)"
    return 1
  fi
}

get_dependents() {
  local id

  {
    echo "$DEPENDENT_CONTAINERS" | tr ',' '\n'
    if [ "$AUTODETECT_DEPENDENTS" = "true" ]
    then
      id=$(container_inspect "$PRIMARY_CONTAINER" | jq -r '.Id') || id=""
      if [ -n "$id" ]
      then
        # NetworkMode is "container:<id or name>" for containers sharing the primary's network
        docker_curl -f "${HTTP_ENDPOINT}/containers/json?all=true" | \
          jq -r --arg id "$id" --arg name "$PRIMARY_CONTAINER" \
            '.[] | select((.HostConfig.NetworkMode // "") | startswith("container:") and (ltrimstr("container:") as $t | $t == $name or ($id | startswith($t)))) | .Names[0] | ltrimstr("/")' || true
      fi
    fi
  } | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | awk 'NF && !seen[$0]++'
}

notify_discord() {
  local payload

  [ -n "$DISCORD_WEBHOOK_URL" ] || return 0
  payload=$(jq -n --arg content "$1" '{content: $content}')
  # never route notifications through the VPN proxy
  if ! curl -fsS --max-time "$CURL_TIMEOUT" --noproxy '*' -X POST \
    -H "Content-Type: application/json" -d "$payload" "$DISCORD_WEBHOOK_URL" >/dev/null
  then
    log_err "Failed to send Discord notification"
  fi
}

notify_info() {
  if [ "$NOTIFY_ON_RESTART" = "true" ]
  then
    notify_discord "$1"
  fi
}

alert_timeout() {
  local now

  now=$(date +%s)
  if [ $((now - LAST_ALERT)) -ge "$ALERT_COOLDOWN" ]
  then
    notify_discord "$1"
    LAST_ALERT=$now
  else
    log "Alert suppressed (cooldown): $1"
  fi
}

wait_until_healthy() {
  local deadline

  deadline=$(( $(date +%s) + HEALTHY_TIMEOUT ))
  while [ "$(date +%s)" -lt "$deadline" ]
  do
    nap "$HEALTHY_POLL_INTERVAL"
    if is_healthy
    then
      return 0
    fi
  done
  return 1
}

restart_dependents() {
  local reason="$1"
  local dependent

  log "$PRIMARY_CONTAINER is healthy"
  for dependent in $(get_dependents)
  do
    log "Restarting dependent container $dependent"
    if ! restart_container "$dependent"
    then
      log_err "Restarting dependent container $dependent failed"
      notify_info "Failed to restart dependent container $dependent."
    fi
  done
  PENDING_DEPENDENTS=false
  notify_info "$PRIMARY_CONTAINER is healthy again ($reason); dependent containers restarted."
}

heal_cycle() {
  local reason="$1"

  log "Restarting $PRIMARY_CONTAINER ($reason)"
  notify_info "Restarting $PRIMARY_CONTAINER ($reason)"

  if ! restart_container "$PRIMARY_CONTAINER"
  then
    log_err "Restarting $PRIMARY_CONTAINER failed"
    alert_timeout "Failed to restart $PRIMARY_CONTAINER ($reason)."
    return 1
  fi
  PENDING_DEPENDENTS=true

  if ! wait_until_healthy
  then
    log_err "$PRIMARY_CONTAINER not healthy after ${HEALTHY_TIMEOUT}s"
    alert_timeout "$PRIMARY_CONTAINER is still unhealthy ${HEALTHY_TIMEOUT}s after restart ($reason)."
    return 1
  fi

  restart_dependents "$reason"
}

trap 'exit 143' TERM INT

if [ -z "$PRIMARY_CONTAINER" ]
then
  echo "PRIMARY_CONTAINER must not be empty" >&2
  exit 1
fi

if [ -n "$UNIX_SOCK" ] && ! [ -S "$DOCKER_SOCK" ]
then
  echo "unix socket is currently not available" >&2
  exit 1
fi

echo PRIMARY_CONTAINER="${PRIMARY_CONTAINER}"
echo PROXY_URL="${PROXY_URL}"
echo CHECK_URL="${CHECK_URL}"
echo CHECK_INTERVAL="${CHECK_INTERVAL}"
echo HEALTHY_TIMEOUT="${HEALTHY_TIMEOUT}"
echo RESTART_INTERVAL="${RESTART_INTERVAL}"
echo DEPENDENT_CONTAINERS="${DEPENDENT_CONTAINERS}"
echo AUTODETECT_DEPENDENTS="${AUTODETECT_DEPENDENTS}"

if [ "$STARTUP_DELAY" -gt 0 ]
then
  log "Monitoring $PRIMARY_CONTAINER in $STARTUP_DELAY second(s)"
  nap "$STARTUP_DELAY"
fi

while true
do
  if in_startup_grace
  then
    :
  elif [ "$(docker_health_status || echo missing)" = "starting" ]
  then
    log "$PRIMARY_CONTAINER is still starting"
  elif ! is_healthy
  then
    heal_cycle "unhealthy" || true
  elif [ "$PENDING_DEPENDENTS" = true ]
  then
    restart_dependents "recovered after timeout"
  elif [ "$RESTART_INTERVAL" -gt 0 ]
  then
    uptime=$(uptime_seconds) || uptime=""
    if [ -n "$uptime" ] && [ "$uptime" -ge "$RESTART_INTERVAL" ]
    then
      heal_cycle "scheduled restart after ${uptime}s uptime" || true
    fi
  fi
  nap "$CHECK_INTERVAL"
done
