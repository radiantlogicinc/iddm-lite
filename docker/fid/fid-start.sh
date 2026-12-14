#!/usr/bin/env bash

# Not using bash strict mode because much of this is copied verbatim from existing code that does not use it

ZK_HOST=zookeeper
ZK_CLIENT_PORT=2181
ZK_ADMIN_PORT=8080
ZK_WAIT_INTERVAL=2
# 150 attempts ZK_WAIT_INTERVAL seconds apart gives zookeeper 5 minutes to become ready
ZK_WAIT_ATTEMPTS=150
FID_LDAP_PORT=2389
FID_HEALTH_PORT=9100
FID_READY_INTERVAL=2
# Logs once per 30 polls, which is once a minute at FID_READY_INTERVAL
FID_READY_LOG_EVERY=30

# Probes the zookeeper client port, which is the port FID itself connects to. The -w timeout
# bounds the connect so a filtered or blackholed endpoint cannot stall the loop.
zk_port_is_open() {
  nc -w "$ZK_WAIT_INTERVAL" -z "$ZK_HOST" "$ZK_CLIENT_PORT" > /dev/null 2>&1
}

# Probes the zookeeper admin server's is_read_only command. The admin server answers HTTP 200
# even while zookeeper is still starting, returning an `error` field in place of the
# `read_only` field, so the response body has to be inspected rather than the status code.
# The `|| return 1` keeps a failed request reading as "not ready yet" rather than an error.
zk_is_writeable() {
  local response
  response=$(curl -sS --connect-timeout 2 --max-time 5 \
    "http://$ZK_HOST:$ZK_ADMIN_PORT/commands/is_read_only" 2>/dev/null) || return 1

  echo "$response" | grep -q '"read_only"[[:space:]]*:[[:space:]]*false'
}

wait_for_zookeeper_port() {
  local i
  for ((i=1; i<=ZK_WAIT_ATTEMPTS; i++)); do
    if zk_port_is_open; then
      echo "Zookeeper is available"
      return 0
    fi

    echo "Waiting for zookeeper"
    sleep "$ZK_WAIT_INTERVAL"
  done

  echo "Timed out waiting for zookeeper at $ZK_HOST:$ZK_CLIENT_PORT" >&2
  exit 1
}

wait_for_zookeeper_writeable() {
  local i
  for ((i=1; i<=ZK_WAIT_ATTEMPTS; i++)); do
    if zk_is_writeable; then
      echo "Zookeeper is writeable"
      return 0
    fi

    echo "Waiting for zookeeper to be writeable"
    sleep "$ZK_WAIT_INTERVAL"
  done

  echo "Timed out waiting for zookeeper to become writeable at $ZK_HOST:$ZK_ADMIN_PORT" >&2
  exit 1
}

# Probes FID's health endpoint, which answers `pong` once FID is ready to serve requests.
# The `|| return 1` keeps a failed request reading as "not ready yet" rather than an error.
fid_is_ready() {
  local response
  response=$(curl -sf --connect-timeout 2 --max-time 5 \
    "http://localhost:$FID_HEALTH_PORT/ping" 2>/dev/null) || return 1

  [ "$response" = "pong" ]
}

# Waits for FID's health endpoint to answer `pong`. There is no time limit because an upgrade's
# first start can run for a long time, and giving up would invite stopping the container mid-import.
wait_for_fid_ready() {
  local attempt
  attempt=0
  while ! fid_is_ready; do
    if [ $((attempt % FID_READY_LOG_EVERY)) -eq 0 ]; then
      echo "Waiting for FID to be ready"
    fi
    attempt=$((attempt + 1))
    sleep "$FID_READY_INTERVAL"
  done

  echo "FID is ready"
}

# nc ships in the FID image today, but if that ever changes the wait loop would spin forever
# on a 127 exit code instead of reporting the problem
if ! command -v nc > /dev/null 2>&1; then
  echo "nc is not available, cannot probe zookeeper" >&2
  exit 1
fi

wait_for_zookeeper_port
wait_for_zookeeper_writeable

/opt/radiantone/hdap-migration.sh export || exit 1

echo "Preparing FID"

if [ ! -d /var/secrets ]; then
  mkdir -p /var/secrets
fi

echo "$RADIANT_LICENSE" > /var/secrets/fid-license
echo "$ZK_PASSWORD" > /var/secrets/zk-password
echo "$ZK_USERNAME" > /var/secrets/zk-username
echo "$FID_ROOT_USERNAME" > /var/secrets/fid-root-username
echo "$FID_ROOT_PASSWORD" > /var/secrets/fid-root-password

if [ -e "/opt/radiantone/vds/vds_server/license.lic" ] ; then
  LICENSE=$(cat /var/secrets/fid-license)
  OLD_LICENSE=$(cat /opt/radiantone/vds/vds_server/license.lic)
  if [ "$LICENSE" != "$OLD_LICENSE" ] ;  then
    echo "License changed, updating it..."
    echo $LICENSE > /opt/radiantone/vds/vds_server/license.lic
  fi
fi

if [ "$USE_CONTROL_PANEL" != true ]; then
  sed -i 's/\/opt\/radiantone\/vds\/bin\/launchControlPanel\.sh//g' ./run.sh
  sed -i 's/Starting Control Panel process/Skipping Starting Control Panel process/g' ./run.sh
fi

echo "Starting FID"
/opt/radiantone/hdap-migration.sh mark
# The v9 updater only runs the HDAP import with the FORK launcher, so it is set for this call alone
if /opt/radiantone/hdap-migration.sh pending; then
  JAVA_TOOL_OPTIONS="-Djdk.lang.Process.launchMechanism=FORK" ./run.sh
else
  ./run.sh
fi
RUN_STATUS=$?
if [ "$RUN_STATUS" != 0 ]; then
  echo "run.sh failed with status $RUN_STATUS" >&2
  exit "$RUN_STATUS"
fi

wait_for_fid_ready

/opt/radiantone/hdap-migration.sh verify || exit 1

echo "Post-start operations"
if [ -n "$FID_ADMIN_API_KEY" ] ; then
  /opt/radiantone/vds/bin/vdsconfig.sh add-admin-api-key -key "$FID_ADMIN_API_KEY" > /dev/null
  /opt/radiantone/vds/bin/vdsconfig.sh add-api-service-account -pwd "$FID_ADMIN_API_KEY" > /dev/null
fi
/opt/radiantone/vds/bin/vdsconfig.sh set-property -name saas -value false > /dev/null

# Stops FID cleanly so it closes its HDAP stores. The scheduler and sync agent end with the container.
stop_fid() {
  echo "Stopping FID"
  /opt/radiantone/vds/bin/stopVDSServer.sh
  while nc -z localhost "$FID_LDAP_PORT" > /dev/null 2>&1; do
    sleep 1
  done
  echo "FID stopped"
  exit 0
}
trap stop_fid TERM INT

# bash only runs a trap once its foreground command returns, so wait on a background tail
tail -f /dev/null &
wait $!
