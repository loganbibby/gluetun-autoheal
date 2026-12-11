#!/usr/bin/env bash
# Integration tests for vpn-heal.sh against stub containers (see docker-compose.test.yml).
# No pipefail on purpose: `docker logs | grep -q` would otherwise fail on SIGPIPE.
set -u
cd "$(dirname "$0")" || exit 1

COMPOSE=(docker compose -p vpn-heal-test -f docker-compose.test.yml)
PRIMARY=test-primary
DEP_AUTO=test-dependent-auto
DEP_EXPLICIT=test-dependent-explicit
UNRELATED=test-unrelated
HEAL=test-heal
DISCORD=test-discord
SITE=test-site

PASSED=0
FAILED=0

pass() { echo "  PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { echo "  FAIL: $1"; FAILED=$((FAILED + 1)); }

# check <description> <predicate...>
check() {
  local desc=$1
  shift
  if "$@"; then pass "$desc"; else fail "$desc"; fi
}

# wait_for <seconds> <predicate...>
wait_for() {
  local deadline=$((SECONDS + $1))
  shift
  while [ "$SECONDS" -lt "$deadline" ]
  do
    if "$@"; then return 0; fi
    sleep 1
  done
  return 1
}

# expect <description> <seconds> <predicate...>
expect() {
  local desc=$1 timeout=$2
  shift 2
  if wait_for "$timeout" "$@"; then pass "$desc"; else fail "$desc"; fi
}

started_at() { docker inspect -f '{{.State.StartedAt}}' "$1"; }
is_running() { [ "$(docker inspect -f '{{.State.Running}}' "$1")" = true ]; }
primary_healthy() { [ "$(docker inspect -f '{{.State.Health.Status}}' "$PRIMARY")" = healthy ]; }
discord_ready() { docker exec "$DISCORD" python -c "import socket; socket.create_connection(('127.0.0.1', 8080), 1)" >/dev/null 2>&1; }
restarted_since() { [ "$(started_at "$1")" != "$2" ]; }
unchanged() { [ "$(started_at "$1")" = "$2" ]; }
started_before() { [[ "$(started_at "$1")" < "$(started_at "$2")" ]]; }
heal_log_has() { docker logs "$HEAL" 2>&1 | grep -qF -- "$1"; }
heal_log_lacks() { ! heal_log_has "$1"; }
# While Docker tears a stopped container down it can still report healthy, so the failed proxy check may notice first.
heal_saw_primary_down() { heal_log_has "docker health status is 'stopped'" || heal_log_has "is not reachable via proxy"; }
discord_has() { docker logs "$DISCORD" 2>&1 | grep -qF -- "$1"; }
discord_count_is() { [ "$(docker logs "$DISCORD" 2>&1 | grep -cF -- "$1")" -eq "$2" ]; }
proxy_blocks_discord() {
  [ "$(docker exec "$HEAL" sh -c 'curl -s -o /dev/null -w "%{http_code}" -x "$PROXY_URL" --proxy-user "$HTTPPROXY_USER:$HTTPPROXY_PASSWORD" http://test-discord:8080/')" = 403 ]
}

# start_heal [VAR=value...]: (re)create the heal container with compose variable overrides.
start_heal() {
  env "$@" "${COMPOSE[@]}" up -d --force-recreate --no-deps heal >/dev/null 2>&1
}

# Return every stub to a healthy state with the heal container stopped.
reset() {
  "${COMPOSE[@]}" stop -t 1 heal >/dev/null 2>&1
  docker start "$SITE" "$PRIMARY" >/dev/null 2>&1
  docker exec "$PRIMARY" rm -f /tmp/stay-broken /tmp/slow-start /tmp/healthy
  docker restart -t 1 "$PRIMARY" >/dev/null
  wait_for 30 primary_healthy || fail "primary healthy during reset"
  "${COMPOSE[@]}" up -d --force-recreate --no-deps discord >/dev/null 2>&1
  wait_for 30 discord_ready || fail "discord stub ready during reset"
}

# run_scenario <function>: run it and print the relevant logs if anything failed.
run_scenario() {
  local before=$FAILED
  "$1"
  if [ "$FAILED" -gt "$before" ]
  then
    local name
    for name in "$HEAL" "$PRIMARY" "$DISCORD"
    do
      echo "  ---- $name logs ----"
      docker logs "$name" 2>&1 | tail -40 | sed 's/^/  | /'
    done
  fi
}

cleanup() {
  "${COMPOSE[@]}" down -v --remove-orphans -t 1 >/dev/null 2>&1
}
trap cleanup EXIT

scenario_healthy_left_alone() {
  echo "Scenario: healthy primary is left alone"
  reset
  local p0
  p0=$(started_at "$PRIMARY")
  start_heal
  expect "heal is monitoring" 15 heal_log_has "PRIMARY_CONTAINER=$PRIMARY"
  sleep 8
  check "primary was not restarted" unchanged "$PRIMARY" "$p0"
  check "no restart logged" heal_log_lacks "Restarting"
}

scenario_unhealthy() {
  echo "Scenario: primary becomes unhealthy"
  reset
  local p0 a0 e0 u0
  p0=$(started_at "$PRIMARY"); a0=$(started_at "$DEP_AUTO")
  e0=$(started_at "$DEP_EXPLICIT"); u0=$(started_at "$UNRELATED")
  start_heal
  docker exec "$PRIMARY" rm -f /tmp/healthy
  expect "primary restarted" 30 restarted_since "$PRIMARY" "$p0"
  expect "auto-detected dependent restarted" 40 restarted_since "$DEP_AUTO" "$a0"
  expect "explicit dependent restarted" 40 restarted_since "$DEP_EXPLICIT" "$e0"
  check "dependents restarted after primary" started_before "$PRIMARY" "$DEP_AUTO"
  check "unrelated container left alone" unchanged "$UNRELATED" "$u0"
  check "unhealthy status logged" heal_log_has "docker health status is 'unhealthy'"
  expect "recovery notification sent" 10 discord_has "dependent containers restarted"
}

scenario_stopped() {
  echo "Scenario: primary is stopped"
  reset
  local p0 a0
  p0=$(started_at "$PRIMARY"); a0=$(started_at "$DEP_AUTO")
  start_heal
  docker stop -t 1 "$PRIMARY" >/dev/null
  expect "primary running again" 30 is_running "$PRIMARY"
  expect "primary restarted" 5 restarted_since "$PRIMARY" "$p0"
  expect "dependent restarted" 40 restarted_since "$DEP_AUTO" "$a0"
  check "stopped primary noticed" heal_saw_primary_down
}

scenario_proxy_check_fails() {
  echo "Scenario: proxy check fails and recovery times out"
  reset
  local p0 a0 e0
  p0=$(started_at "$PRIMARY"); a0=$(started_at "$DEP_AUTO"); e0=$(started_at "$DEP_EXPLICIT")
  start_heal
  check "stub proxy blocks the Discord stub (so alerts must bypass it)" proxy_blocks_discord
  docker stop -t 1 "$SITE" >/dev/null
  expect "unreachable URL logged" 20 heal_log_has "is not reachable via proxy"
  expect "primary restarted" 20 restarted_since "$PRIMARY" "$p0"
  expect "timeout alert sent to Discord" 40 discord_has "still unhealthy"
  expect "second alert suppressed by cooldown" 40 heal_log_has "Alert suppressed"
  check "exactly one alert sent" discord_count_is "still unhealthy" 1
  check "alert is a JSON message" discord_has '"content"'
  check "auto-detected dependent untouched while unhealthy" unchanged "$DEP_AUTO" "$a0"
  check "explicit dependent untouched while unhealthy" unchanged "$DEP_EXPLICIT" "$e0"

  docker start "$SITE" >/dev/null
  expect "dependents restarted once the site is back" 40 restarted_since "$DEP_AUTO" "$a0"
  expect "recovery notification sent" 10 discord_has "dependent containers restarted"
}

scenario_scheduled_restart() {
  echo "Scenario: scheduled restart"
  reset
  local p0 a0
  p0=$(started_at "$PRIMARY"); a0=$(started_at "$DEP_AUTO")
  start_heal RESTART_INTERVAL=15
  expect "scheduled restart logged" 40 heal_log_has "scheduled restart"
  expect "primary restarted" 10 restarted_since "$PRIMARY" "$p0"
  expect "dependent restarted" 40 restarted_since "$DEP_AUTO" "$a0"
  check "no failed check triggered it" heal_log_lacks "(unhealthy)"
}

scenario_starting_not_restarted() {
  echo "Scenario: primary still starting is not restarted"
  reset
  docker exec "$PRIMARY" sh -c 'echo 8 > /tmp/slow-start'
  docker restart -t 1 "$PRIMARY" >/dev/null
  local p0
  p0=$(started_at "$PRIMARY")
  start_heal
  expect "starting status logged" 15 heal_log_has "is still starting"
  expect "primary becomes healthy by itself" 30 primary_healthy
  check "primary was not restarted" unchanged "$PRIMARY" "$p0"
  check "no restart logged" heal_log_lacks "Restarting"
}

scenario_startup_grace() {
  echo "Scenario: new primary is left alone during the startup grace period"
  reset
  local p0
  p0=$(started_at "$PRIMARY")
  start_heal STARTUP_GRACE_PERIOD=3600
  docker exec "$PRIMARY" rm -f /tmp/healthy
  expect "grace period logged" 15 heal_log_has "startup grace period"
  sleep 6
  check "unhealthy primary was not restarted" unchanged "$PRIMARY" "$p0"
  check "no restart logged" heal_log_lacks "Restarting"
}

scenario_wrong_proxy_credentials() {
  echo "Scenario: wrong proxy credentials"
  reset
  start_heal HEAL_PROXY_PASSWORD=wrong
  expect "proxy check fails" 20 heal_log_has "is not reachable via proxy"
}

echo "Building and starting stubs"
if ! "${COMPOSE[@]}" up -d --build --remove-orphans site discord primary dependent-auto dependent-explicit unrelated heal >/dev/null 2>&1
then
  echo "Failed to start the test stack" >&2
  FAILED=$((FAILED + 1))
  exit 1
fi

run_scenario scenario_healthy_left_alone
run_scenario scenario_unhealthy
run_scenario scenario_stopped
run_scenario scenario_proxy_check_fails
run_scenario scenario_scheduled_restart
run_scenario scenario_starting_not_restarted
run_scenario scenario_startup_grace
run_scenario scenario_wrong_proxy_credentials

echo
echo "$PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
