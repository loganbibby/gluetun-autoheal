# Gluetun VPN Container Autohealer

Watches a [gluetun](https://github.com/qdm12/gluetun) container and heals it when it stops working. Based on [docker-autoheal](https://github.com/willfarrell/docker-autoheal).

Every `CHECK_INTERVAL` seconds, [vpn-heal.sh](vpn-heal.sh) checks that:

1. the primary container's Docker health status is `healthy`, and
2. `CHECK_URL` is reachable through gluetun's HTTP proxy.

If either check fails, it restarts the primary container and polls until it is healthy again or `HEALTHY_TIMEOUT` is reached.

- **Recovered:** containers that depend on the primary are restarted. This also happens if it recovers after the timeout, on the first successful check.
- **Timeout:** a Discord alert is sent, bypassing the proxy. Repeat alerts are limited by `ALERT_COOLDOWN`.

The primary container is also restarted on a schedule (`RESTART_INTERVAL`, 24h by default). Uptime is measured from the container's last start, so any restart resets the clock. A scheduled restart follows the same flow as an unhealthy one.

A primary container whose health status is `starting` is left alone until it settles.

## Add to your stack

The image is published to the GitHub Container Registry as `ghcr.io/loganbibby/gluetun-autoheal`.

1. Make sure gluetun runs the HTTP proxy (`HTTPPROXY=on`, optionally with `HTTPPROXY_USER` and `HTTPPROXY_PASSWORD`) and that its `FIREWALL_INPUT_PORTS` includes `8888`.

2. Add the service to the same compose file, or at least the same Docker network, as gluetun:

   ```yaml
   services:
     vpn-heal:
       image: ghcr.io/loganbibby/gluetun-autoheal:latest
       container_name: vpn-heal
       restart: unless-stopped
       volumes:
         - /var/run/docker.sock:/var/run/docker.sock
       environment:
         - PRIMARY_CONTAINER=gluetun
         - PROXY_URL=http://gluetun:8888
         - HTTPPROXY_USER=${HTTPPROXY_USER:-}
         - HTTPPROXY_PASSWORD=${HTTPPROXY_PASSWORD:-}
         - DISCORD_WEBHOOK_URL=${DISCORD_WEBHOOK_URL:-}
   ```

   Set `PRIMARY_CONTAINER` to gluetun's `container_name`, and use the same name in `PROXY_URL`. Add any other variables from the table above.

3. Containers that use gluetun's network (`network_mode: "service:gluetun"`) are restarted automatically. For other containers that need a restart, list them in `DEPENDENT_CONTAINERS`.

4. Start it and check the logs:

   ```sh
   docker compose up -d vpn-heal
   docker logs -f vpn-heal
   ```

   The first lines print the active configuration. Nothing else is logged while everything is healthy.

Mounting the Docker socket gives the container full control of Docker on the host, so only run images you trust. Set `DOCKER_SOCK` to a `tcp://` endpoint of a socket proxy if you want to limit what it can do.

## Dependent containers

Containers using `network_mode: container:<primary>` (or `service:<primary>` in compose) lose their network when the primary restarts. They are found in two ways:

- **Explicit list:** `DEPENDENT_CONTAINERS`, comma-separated, restarted in order.
- **Auto-detected:** enabled by default, disabled with `AUTODETECT_DEPENDENTS=false`.

## Configuration

All configuration is through environment variables.

| Variable | Default | Description |
|---|---|---|
| `PRIMARY_CONTAINER` | `gluetun` | Container to monitor and restart |
| `PROXY_URL` | `http://gluetun:8888` | HTTP proxy used for the connectivity check |
| `HTTPPROXY_USER` | | Proxy username (optional) |
| `HTTPPROXY_PASSWORD` | | Proxy password (optional) |
| `CHECK_URL` | `https://google.com` | URL fetched through the proxy |
| `CHECK_INTERVAL` | `30` | Seconds between checks |
| `CHECK_TIMEOUT` | `10` | Seconds before the proxied request times out |
| `HEALTHY_TIMEOUT` | `300` | Seconds to wait for recovery after a restart |
| `HEALTHY_POLL_INTERVAL` | `10` | Seconds between checks while waiting for recovery |
| `RESTART_INTERVAL` | `86400` | Seconds of uptime before a scheduled restart (`0` disables it) |
| `STOP_TIMEOUT` | `10` | Seconds Docker waits before killing a container on restart |
| `DEPENDENT_CONTAINERS` | | Comma-separated container names to restart after recovery |
| `AUTODETECT_DEPENDENTS` | `true` | Also restart containers sharing the primary's network |
| `DISCORD_WEBHOOK_URL` | | Discord webhook for notifications (skipped if empty) |
| `NOTIFY_ON_RESTART` | `false` | Also send restart and recovery messages |
| `ALERT_COOLDOWN` | `3600` | Seconds between repeated timeout alerts |
| `STARTUP_DELAY` | `0` | Seconds to wait before the first check |
| `STARTUP_GRACE_PERIOD` | `120` | Seconds after the primary container was created during which it is never restarted (`0` disables it). A missing container counts from the script's start |
| `DOCKER_SOCK` | `/var/run/docker.sock` | Docker socket path, or a `tcp://` / `tcps://` endpoint |
| `CURL_TIMEOUT` | `30` | Seconds before Docker API and Discord requests time out |

The script needs `curl` and `jq`, and access to the Docker socket. The primary container must have a Docker healthcheck (gluetun includes one), and the heal container must share a Docker network with the primary so `PROXY_URL` resolves.

## Test locally

[docker-compose.yml](docker-compose.yml) runs gluetun, a test container sharing gluetun's network, and the heal script.

1. Create a `.env` file (it is git-ignored). The compose file reads these variables:

   ```env
   TZ=UTC
   VPN_SERVICE_PROVIDER=
   VPN_TYPE=wireguard
   WIREGUARD_PRIVATE_KEY=
   SERVER_COUNTRIES=
   UPDATER_PERIOD=
   FIREWALL_OUTBOUND_SUBNETS=
   FIREWALL_INPUT_PORTS=
   FIREWALL_VPN_INPUT_PORTS=
   HTTPPROXY=on
   HTTPPROXY_USER=
   HTTPPROXY_PASSWORD=
   ```

   Optionally add `DISCORD_WEBHOOK_URL` and any of the variables above to override the test defaults.

2. Start the stack and follow the logs:

   ```sh
   docker compose up -d
   docker logs -f vpn-heal
   ```

   The compose file uses short test defaults: `CHECK_INTERVAL=15`, `HEALTHY_TIMEOUT=120`, `RESTART_INTERVAL=600` and `NOTIFY_ON_RESTART=true`.

3. Try each scenario:

   | Scenario | How | Expected |
   |---|---|---|
   | Container down | `docker stop gluetun` | Reports status `stopped`, restarts gluetun, then restarts `dependent` once healthy |
   | Proxy check fails | `CHECK_URL=http://127.0.0.1:1 docker compose up -d heal` | Reports the URL as unreachable and restarts gluetun |
   | Recovery timeout | `HEALTHY_TIMEOUT=10 CHECK_URL=http://127.0.0.1:1 docker compose up -d heal` | Restart, timeout, then a Discord alert if `DISCORD_WEBHOOK_URL` is set |
   | Scheduled restart | Wait `RESTART_INTERVAL` seconds, or set it lower, for example `RESTART_INTERVAL=60` | Restarts gluetun and `dependent` |

   Check that the dependent container follows the restart with `docker logs -f dependent`.

4. Clean up:

   ```sh
   docker compose down
   ```

Syntax-check the script without Docker:

```sh
sh -n vpn-heal.sh
```

## Automated tests

[test.sh](test.sh) runs the scenarios above automatically. It needs only Docker with the Compose plugin, and no VPN account.

```sh
./test.sh
```

It builds the real image from the [Dockerfile](Dockerfile) and runs it against stub containers from [docker-compose.test.yml](docker-compose.test.yml):

| Stub | Replaces |
|---|---|
| `test-primary` | gluetun: an authenticated HTTP proxy whose Docker health follows a flag file |
| `test-site` | the website behind `CHECK_URL` |
| `test-discord` | the Discord webhook, recording every request it receives |
| `test-dependent-auto`, `test-dependent-explicit`, `test-unrelated` | containers that should, or should not, be restarted |

Scenarios covered:

- A healthy primary is left alone.
- An unhealthy or stopped primary is restarted, then its dependents.
- A failing proxy check restarts the primary. If it never recovers, one Discord alert is sent and repeats are suppressed. Dependents are restarted once it does recover.
- A scheduled restart happens without a failed check.
- A primary that is still starting, or was created within `STARTUP_GRACE_PERIOD`, is not restarted.
- Wrong proxy credentials fail the check.

The stub proxy blocks the Discord stub, so the alert only arrives if it bypasses the proxy. The suite takes a few minutes, exits non-zero on any failure, prints the heal and Discord logs when something fails, and removes everything when it finishes. [.gitea/workflows/test.yml](.gitea/workflows/test.yml) runs it on pull requests and pushes to other branches, and [.gitea/workflows/build.yml](.gitea/workflows/build.yml) runs it before building the image.
