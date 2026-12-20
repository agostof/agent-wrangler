#!/usr/bin/env bash
# Host-side TCP relays for live containers. Never run this inside the sandbox.
set -euo pipefail

COMMAND=start
TARGET_CONTAINER=agentsandbox
RELAY_NAME=port-relay
NETWORK=
BIND_ADDRESS=127.0.0.1
IMAGE=${PORT_RELAY_IMAGE:-alpine/socat}
PORTS=()
# Each expanded host port consumes a listener and Docker publish rule.
MAX_PORTS=1024
OWNER_LABEL=agent-wrangler.managed
ROLE_LABEL=agent-wrangler.role
GROUP_LABEL=agent-wrangler.relay-group
TARGET_LABEL=agent-wrangler.target
PORTS_LABEL=agent-wrangler.ports
BIND_LABEL=agent-wrangler.bind

usage() {
  cat <<'HELP'
Usage: port_relay.sh [COMMAND] [OPTIONS]

Forward TCP ports to a live container through one alpine/socat relay.

Commands:
  start, restart         Create or replace the selected relay (default)
  stop                   Remove the selected managed relay
  status                 Inspect the selected managed relay
  list                   List all managed relay containers
  logs                   Show logs of the selected managed relay

Options:
  -c, --container NAME   Running target container name or ID (default: agentsandbox)
  -p, --port SPEC        PORT, START-END, HOST_PORT:TARGET_PORT, or
                         HOST_START-HOST_END:TARGET_START-TARGET_END
                         Repeatable or comma-separated; inclusive ranges of equal size
                         (default: 13000; max: 1024 expanded host ports per relay)
  -n, --network NAME     Existing target bridge network; required if multiple
  -r, --relay-name NAME  Exact Docker relay name (default: port-relay)
  -b, --bind ADDRESS     Host IPv4 bind address (default: 127.0.0.1)
  -s, --stop             Alias for stop
  -h, --help             Show this help

Environment:
  PORT_RELAY_IMAGE       Relay image reference (default: alpine/socat)

Examples:
  ./port_relay.sh -p 13000,14000-14004 -p 8080:80
  ./port_relay.sh -p 15000-15002:8000-8002
  ./port_relay.sh start -r rtk -p 1234,8910
  ./port_relay.sh list
  ./port_relay.sh status -r rtk
  ./port_relay.sh stop -r rtk

Start/restart replace the selected relay with the supplied configuration;
omitted options use defaults. Stop never stops the target or its services.
HELP
}

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

require_value() {
  [[ $# -ge 2 && -n "${2:-}" && "$2" != -* ]] ||
    die "Option '$1' requires a value."
}

if [[ $# -gt 0 ]]; then
  case "$1" in
    start|restart|stop|status|list|logs) COMMAND="$1"; shift ;;
  esac
fi

START_OPTIONS=0
NAME_OPTION=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -c|--container) require_value "$@"; TARGET_CONTAINER="$2"; START_OPTIONS=1; shift 2 ;;
    -n|--network) require_value "$@"; NETWORK="$2"; START_OPTIONS=1; shift 2 ;;
    -r|--relay-name) require_value "$@"; RELAY_NAME="$2"; NAME_OPTION=1; shift 2 ;;
    -b|--bind) require_value "$@"; BIND_ADDRESS="$2"; START_OPTIONS=1; shift 2 ;;
    -p|--port)
      require_value "$@"
      # read -a drops a terminal empty element; reject empty components first.
      [[ "$2" != ,* && "$2" != *, && "$2" != *,,* ]] ||
        die "Invalid port list '$2'."
      IFS=',' read -r -a split_ports <<< "$2"
      [[ "$2" != *$'\n'* && "$2" != *$'\r'* ]] || die "Invalid port list."
      PORTS+=("${split_ports[@]}"); START_OPTIONS=1; shift 2 ;;
    -s|--stop) COMMAND=stop; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown option or command '$1'. Use --help." ;;
  esac
done

valid_name() { [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]; }
valid_ipv4() {
  local address=$1 part
  [[ "$address" =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
  local -a octets
  IFS=. read -r -a octets <<< "$address"
  for part in "${octets[@]}"; do (( 10#$part <= 255 )) || return 1; done
}
valid_port() {
  [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

valid_name "$RELAY_NAME" || die "Invalid relay name '$RELAY_NAME'."
if [[ "$COMMAND" != start && "$COMMAND" != restart ]]; then
  (( START_OPTIONS == 0 )) || die "Container, port, network and bind options apply only to start/restart."
fi
if [[ "$COMMAND" == list ]]; then
  (( NAME_OPTION == 0 )) || die "list shows all managed relays; omit --relay-name."
fi

command -v docker >/dev/null || die "Docker CLI not found."
docker info --format '{{.ServerVersion}}' >/dev/null ||
  die "Cannot communicate with the Docker daemon."

# Discover by exact name, not a regex. Inspect labels and operate by immutable ID.
# An unlabeled legacy relay (or any unrelated container) is never auto-removed.
RELAY_ID=
find_relay() {
  local names name record actual managed role
  RELAY_ID=
  names=$(docker container ls -a --format '{{.Names}}') ||
    die "Cannot list Docker containers."
  while IFS= read -r name; do
    [[ "$name" == "$RELAY_NAME" ]] || continue
    record=$(docker container inspect --format '{{.Id}}|{{.Name}}|{{index .Config.Labels "agent-wrangler.managed"}}|{{index .Config.Labels "agent-wrangler.role"}}' -- "$name") ||
      die "Cannot inspect relay '$name'."
    IFS='|' read -r RELAY_ID actual managed role <<< "$record"
    [[ "$actual" == "/$RELAY_NAME" && "$managed" == true && "$role" == port-relay ]] ||
      die "Container '$RELAY_NAME' is not a managed relay. Choose another -r name or review and remove the old container manually."
    [[ -n "$RELAY_ID" ]] || die "Cannot determine relay ID."
    return 0
  done <<< "$names"
}

case "$COMMAND" in
  list)
    docker container ls -a \
      --filter "label=$OWNER_LABEL=true" --filter "label=$ROLE_LABEL=port-relay" \
      --format 'table {{.Names}}\t{{.Label "agent-wrangler.target"}}\t{{.Label "agent-wrangler.bind"}}\t{{.Label "agent-wrangler.ports"}}\t{{.Status}}'
    exit 0 ;;
  stop|status|logs)
    find_relay
    if [[ -z "$RELAY_ID" ]]; then
      if [[ "$COMMAND" == stop ]]; then
        printf "Relay '%s' does not exist.\n" "$RELAY_NAME"
        exit 0
      fi
      die "Relay '$RELAY_NAME' does not exist."
    fi
    case "$COMMAND" in
      stop)
        docker container rm -f -- "$RELAY_ID" >/dev/null
        printf "Relay '%s' removed.\n" "$RELAY_NAME" ;;
      logs) docker container logs -- "$RELAY_ID" ;;
      status)
        docker container inspect --format 'Relay:    {{.Name}}
Target:   {{index .Config.Labels "agent-wrangler.target"}}
Bind:     {{index .Config.Labels "agent-wrangler.bind"}}
Forwards: {{index .Config.Labels "agent-wrangler.ports"}}
Network:  {{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}
State:    {{.State.Status}} (exit={{.State.ExitCode}})
Health:   {{if .State.Health}}{{.State.Health.Status}}{{else}}not available{{end}}' -- "$RELAY_ID"
        state=$(docker container inspect --format '{{.State.Running}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}' -- "$RELAY_ID")
        [[ "$state" == 'true|healthy' ]] || exit 1 ;;
    esac
    exit 0 ;;
esac

# Normalize and validate every requested mapping before modifying a relay.
valid_name "$TARGET_CONTAINER" || die "Invalid target container name or ID."
valid_ipv4 "$BIND_ADDRESS" || die "Bind address must be an IPv4 address."
[[ "${NETWORK}" != -* && "$NETWORK" != *$'\n'* && "$NETWORK" != *'|'* ]] ||
  die "Invalid network name."
(( ${#PORTS[@]} > 0 )) || PORTS=(13000)
declare -A seen_ports=()
DOCKER_PORT_ARGS=()
MAPPINGS=()
LISTEN_HEX=()
NEED_LOW_PORT=0
# Expand ranges into the same normalized mappings used by single-port rules.
# Keep Docker arguments, supervisor arguments, health checks and labels in sync.
add_mapping() {
  local host_port=$1 target_port=$2 hex
  [[ ! -v "seen_ports[$host_port]" ]] || die "Duplicate host port $host_port."
  seen_ports[$host_port]=1
  MAPPINGS+=("$host_port:$target_port")
  DOCKER_PORT_ARGS+=(-p "$BIND_ADDRESS:$host_port:$host_port/tcp")
  printf -v hex '%04X' "$host_port"
  LISTEN_HEX+=("$hex")
  if (( host_port < 1024 )); then NEED_LOW_PORT=1; fi
}

expand_port_spec() {
  local spec=$1 host_spec target_spec
  local host_start host_end target_start target_end offset count
  [[ "$spec" =~ ^[0-9]{1,5}(-[0-9]{1,5})?(:[0-9]{1,5}(-[0-9]{1,5})?)?$ ]] ||
    die "Invalid port specification '$spec'."
  host_spec=${spec%%:*}
  target_spec=${spec##*:}
  host_start=${host_spec%%-*}
  host_end=${host_spec##*-}
  target_start=${target_spec%%-*}
  target_end=${target_spec##*-}
  valid_port "$host_start" && valid_port "$host_end" &&
    valid_port "$target_start" && valid_port "$target_end" ||
    die "Port out of range in '$spec' (1-65535)."

  # Base 10 preserves the existing handling of leading zeros.
  host_start=$((10#$host_start))
  host_end=$((10#$host_end))
  target_start=$((10#$target_start))
  target_end=$((10#$target_end))
  (( host_start <= host_end && target_start <= target_end )) ||
    die "Descending port range in '$spec'."
  (( host_end - host_start == target_end - target_start )) ||
    die "Host and target ranges must have equal lengths in '$spec'."
  count=$((host_end - host_start + 1))
  (( ${#MAPPINGS[@]} + count <= MAX_PORTS )) ||
    die "Too many ports: maximum $MAX_PORTS expanded host ports per relay."

  for ((offset=0; offset<count; offset++)); do
    add_mapping "$((host_start + offset))" "$((target_start + offset))"
  done
}

for spec in "${PORTS[@]}"; do
  expand_port_spec "$spec"
done
PORT_SPEC=$(IFS=,; printf '%s' "${MAPPINGS[*]}")

target_record=$(docker container inspect --format '{{.Id}}|{{.Name}}|{{.State.Running}}|{{.State.Paused}}' -- "$TARGET_CONTAINER") ||
  die "Cannot inspect target '$TARGET_CONTAINER'."
IFS='|' read -r target_id canonical_target running paused <<< "$target_record"
canonical_target=${canonical_target#/}
[[ "$running" == true && "$paused" == false ]] || die "Target '$TARGET_CONTAINER' is not running or is paused."
valid_name "$canonical_target" || die "Invalid target container name."
[[ "$canonical_target" != "$RELAY_NAME" ]] || die "Relay must not be the target container."

network_records=$(docker container inspect --format '{{range $k, $v := .NetworkSettings.Networks}}{{printf "%s|%s\n" $k $v.IPAddress}}{{end}}' -- "$target_id") ||
  die "Cannot inspect target networks."
networks=()
IP=
while IFS='|' read -r name address; do
  [[ -n "$name" ]] || continue
  networks+=("$name")
  if [[ "$name" == "$NETWORK" ]]; then IP=$address; fi
done <<< "$network_records"
if [[ -z "$NETWORK" ]]; then
  case "${#networks[@]}" in
    0) die "Target has no attached network." ;;
    1) NETWORK=${networks[0]}; IP=${network_records#*|} ;;
    *) die "Target has multiple networks (${networks[*]}). Specify --network." ;;
  esac
fi
valid_ipv4 "$IP" && [[ "$IP" != 0.0.0.0 ]] ||
  die "Target has no IPv4 address on network '$NETWORK'."
network_info=$(docker network inspect --format '{{.Driver}}|{{.Internal}}' -- "$NETWORK") ||
  die "Cannot inspect network '$NETWORK'."
[[ "$network_info" == 'bridge|false' ]] ||
  die "Only non-internal IPv4 Docker bridge networks are supported."
DESTINATION=$canonical_target
if [[ "$NETWORK" == bridge ]]; then DESTINATION=$IP; fi

find_relay
[[ "$RELAY_ID" != "$target_id" ]] || die "Relay must not be the target container."

# Pre-fetch the image before replacing anything. A digest can be supplied via
# PORT_RELAY_IMAGE; use the resolved local image ID for this invocation.
if ! image_id=$(docker image inspect --format '{{.Id}}' -- "$IMAGE" 2>/dev/null); then
  docker image pull -- "$IMAGE" || die "Cannot pull relay image '$IMAGE'."
  image_id=$(docker image inspect --format '{{.Id}}' -- "$IMAGE") ||
    die "Cannot inspect relay image."
fi
[[ "$image_id" =~ ^sha256:[0-9a-f]{64}$ ]] || die "Invalid relay image ID."

# The shell receives validated arguments, never interpolated executable source.
# Supervise the parent socat processes (one per port); fail the entire group
# if a listener exits. --init handles orphaned forked connections.
SUPERVISOR='
dest=$1; shift
pids=""
cleanup() { for pid in $pids; do kill "$pid" 2>/dev/null || :; done; }
trap "cleanup; exit 0" TERM INT
trap cleanup EXIT
for mapping do
  host_port=${mapping%%:*}
  target_port=${mapping##*:}
  socat "TCP4-LISTEN:$host_port,bind=0.0.0.0,fork,reuseaddr" "TCP4:$dest:$target_port" &
  pids="$pids $!"
done
while :; do
  for pid in $pids; do
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "A socat listener (PID $pid) exited; stopping relay group." >&2
      exit 1
    fi
  done
  sleep 1
done'

# Verify actual listening sockets without opening a connection to the service.
# The health check runs inside the relay and does not require target readiness.
HEALTH_COMMAND="awk -v ports='${LISTEN_HEX[*]}' 'BEGIN { n=split(ports,want,\" \") } \$4==\"0A\" { split(\$2,a,\":\"); seen[a[2]]=1 } END { for(i=1;i<=n;i++) if(!seen[want[i]]) exit 1 }' /proc/net/tcp"

CAP_ARGS=(--cap-drop ALL)
if (( NEED_LOW_PORT )); then CAP_ARGS+=(--cap-add NET_BIND_SERVICE); fi
if [[ "$BIND_ADDRESS" != 127.* ]]; then
  printf "Warning: publishing on %s may expose target services to other machines.\n" "$BIND_ADDRESS" >&2
fi

# All deterministic validation precedes replacement. Docker may still reject
# a host port at create/start time; keep the stopped replacement for logs.
if [[ -n "$RELAY_ID" ]]; then
  printf "Replacing managed relay '%s'...\n" "$RELAY_NAME"
  docker container rm -f -- "$RELAY_ID" >/dev/null
fi
printf 'Target: %s (%s on %s)\n' "$canonical_target" "$DESTINATION" "$NETWORK"
for mapping in "${MAPPINGS[@]}"; do
  printf 'Forward: %s:%s -> %s:%s\n' "$BIND_ADDRESS" "${mapping%%:*}" "$canonical_target" "${mapping##*:}"
done

# Leave stopped containers for diagnostics; stop removes them explicitly.
if ! new_id=$(docker run -d --name "$RELAY_NAME" --network "$NETWORK" \
  --restart=no --init --read-only --security-opt no-new-privileges:true \
  "${CAP_ARGS[@]}" \
  --label "$OWNER_LABEL=true" --label "$ROLE_LABEL=port-relay" \
  --label "$GROUP_LABEL=$RELAY_NAME" --label "$TARGET_LABEL=$canonical_target" \
  --label "$PORTS_LABEL=$PORT_SPEC" --label "$BIND_LABEL=$BIND_ADDRESS" \
  --health-cmd "$HEALTH_COMMAND" --health-interval 1s --health-timeout 2s --health-retries 3 \
  --entrypoint /bin/sh "${DOCKER_PORT_ARGS[@]}" \
  "$image_id" -c "$SUPERVISOR" relay "$DESTINATION" "${MAPPINGS[@]}"); then
  die "Could not start relay '$RELAY_NAME'. Inspect Docker's error or use logs/status."
fi

# Detached docker run alone is not proof that the listeners bound successfully.
for ((attempt=0; attempt<15; attempt++)); do
  state=$(docker container inspect --format '{{.State.Running}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}' -- "$new_id") ||
    die "Cannot inspect new relay '$RELAY_NAME'."
  case "$state" in
    true\|healthy)
      printf "Relay '%s' is running; listeners are ready.\n" "$RELAY_NAME"
      exit 0 ;;
    false\|*|true\|unhealthy) break ;;
  esac
  sleep 1
done
docker container logs -- "$new_id" >&2 || :
# Do not leave a partially working group active.
docker container stop --time 3 -- "$new_id" >/dev/null || :
die "Relay '$RELAY_NAME' failed to become healthy. See logs/status."
