#!/bin/sh
# Stand-in for gluetun: an authenticated HTTP proxy whose docker health follows /tmp/healthy.
# Marker files (they persist across restarts, tests create them with docker exec):
#   /tmp/stay-broken  never become healthy
#   /tmp/slow-start   seconds to wait before becoming healthy

rm -f /tmp/healthy

cat > /etc/tinyproxy/tinyproxy.conf <<EOF
Port 8888
Timeout 10
Filter "/etc/tinyproxy/filter"
EOF
if [ -n "$HTTPPROXY_USER" ]
then
  echo "BasicAuth $HTTPPROXY_USER $HTTPPROXY_PASSWORD" >> /etc/tinyproxy/tinyproxy.conf
fi

# Block the Discord stub so a notification sent through the proxy cannot succeed.
echo "test-discord" > /etc/tinyproxy/filter

if ! [ -f /tmp/stay-broken ]
then
  (sleep "$(cat /tmp/slow-start 2>/dev/null || echo 0)"; touch /tmp/healthy) &
fi

exec tinyproxy -d -c /etc/tinyproxy/tinyproxy.conf
