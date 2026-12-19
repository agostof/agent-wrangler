#!/usr/bin/env bash
set -euo pipefail

COMMAND="start"
TARGET_CONTAINER="agentsandbox"
RELAY_NAME="port-relay"
NETWORK=""
PORTS=()

usage() {
  cat <<EOF
Usage: $(basename "$0") [COMMAND] [OPTIONS]

Forward one or more TCP ports to a running Docker container via alpine/socat.

Commands:
  start                  Start or restart the port relay (default)
  stop                   Stop and remove the relay container
  status                 Show whether the relay is running and which ports are mapped

Options:
  -c, --container NAME   Target container name or ID (default: agentsandbox)
  -p, --port SPEC        Port to forward: PORT or HOST_PORT:CONTAINER_PORT
                         (repeatable or comma-separated, e.g. -p 13000 -p 8080:80 or -p 3000,5432)
  -n, --network NAME     Docker network to attach relay to (auto-detected if omitted)
  -r, --relay-name NAME  Name of the relay container (default: port-relay)
  -s, --stop             Alias for the 'stop' command
  -h, --help             Show this help message

Examples:
  $(basename "$0") start -p 13000 -p 8080:80
  $(basename "$0") -c agentsandbox -p 3000,5432
  $(basename "$0") status
  $(basename "$0") stop
  $(basename "$0") stop -r custom-relay
EOF
}

# Handle optional leading subcommand
if [[ $# -gt 0 ]]; then
  case "$1" in
    start|restart|stop|status)
      COMMAND="$1"
      shift
      ;;
  esac
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    -c|--container)
      TARGET_CONTAINER="$2"
      shift 2
      ;;
    -p|--port)
      IFS=',' read -ra SPLIT_PORTS <<< "$2"
      PORTS+=("${SPLIT_PORTS[@]}")
      shift 2
      ;;
    -n|--network)
      NETWORK="$2"
      shift 2
      ;;
    -r|--relay-name)
      RELAY_NAME="$2"
      shift 2
      ;;
    -s|--stop)
      COMMAND="stop"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: Unknown option '$1'" >&2
      usage >&2
      exit 1
      ;;
  esac
done

stop_relay() {
  if docker ps -a --format '{{.Names}}' | grep -qx "${RELAY_NAME}"; then
    echo "Stopping relay container '${RELAY_NAME}'..."
    docker rm -f "${RELAY_NAME}" >/dev/null
    echo "Relay '${RELAY_NAME}' stopped."
  else
    echo "Relay container '${RELAY_NAME}' is not running."
  fi
}

status_relay() {
  if docker ps --format '{{.Names}}' | grep -qx "${RELAY_NAME}"; then
    echo "Relay '${RELAY_NAME}' is RUNNING:"
    docker ps --filter "name=^/${RELAY_NAME}$" --format "  Ports:   {{.Ports}}\n  Network: {{.Networks}}\n  Uptime:  {{.Status}}"
  else
    echo "Relay '${RELAY_NAME}' is STOPPED."
    return 1
  fi
}

case "${COMMAND}" in
  stop)
    stop_relay
    exit 0
    ;;
  status)
    status_relay
    exit $?
    ;;
  start|restart)
    # Remove any existing relay container before starting fresh
    if docker ps -a --format '{{.Names}}' | grep -qx "${RELAY_NAME}"; then
      echo "Replacing existing relay container '${RELAY_NAME}'..."
      docker rm -f "${RELAY_NAME}" >/dev/null
    fi
    ;;
esac

# Default to port 13000 if no -p flags were provided
if [[ ${#PORTS[@]} -eq 0 ]]; then
  PORTS=("13000")
fi

# Verify target container exists and is running
if ! docker inspect "${TARGET_CONTAINER}" >/dev/null 2>&1; then
  echo "Error: Target container '${TARGET_CONTAINER}' not found." >&2
  exit 1
fi

# Auto-detect the target container's network if not explicitly passed
if [[ -z "${NETWORK}" ]]; then
  NETWORK=$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "${TARGET_CONTAINER}" | awk '{print $1}')
fi

if [[ -z "${NETWORK}" ]]; then
  echo "Error: Could not determine Docker network for '${TARGET_CONTAINER}'." >&2
  exit 1
fi

# Resolve the target container's IP on that specific network
IP=$(docker inspect -f "{{with index .NetworkSettings.Networks \"${NETWORK}\"}}{{.IPAddress}}{{end}}" "${TARGET_CONTAINER}")

if [[ -z "${IP}" ]]; then
  echo "Error: Could not resolve IP for '${TARGET_CONTAINER}' on network '${NETWORK}'." >&2
  exit 1
fi

echo "Target:  ${TARGET_CONTAINER} (${IP} on ${NETWORK})"

DOCKER_PORT_ARGS=()
SOCAT_CMDS=()

for spec in "${PORTS[@]}"; do
  if [[ "${spec}" == *:* ]]; then
    HOST_PORT="${spec%%:*}"
    CONT_PORT="${spec##*:}"
  else
    HOST_PORT="${spec}"
    CONT_PORT="${spec}"
  fi

  if ! [[ "${HOST_PORT}" =~ ^[0-9]+$ && "${CONT_PORT}" =~ ^[0-9]+$ ]]; then
    echo "Error: Invalid port specification '${spec}'." >&2
    exit 1
  fi

  echo "Forward: localhost:${HOST_PORT} -> ${IP}:${CONT_PORT}"
  DOCKER_PORT_ARGS+=(-p "${HOST_PORT}:${HOST_PORT}")
  SOCAT_CMDS+=("socat TCP-LISTEN:${HOST_PORT},fork,reuseaddr TCP:${IP}:${CONT_PORT} &")
done

# Run a single container executing all socat listeners in parallel
docker run -d --rm \
  --name "${RELAY_NAME}" \
  --network "${NETWORK}" \
  --entrypoint /bin/sh \
  "${DOCKER_PORT_ARGS[@]}" \
  alpine/socat \
  -c "${SOCAT_CMDS[*]} wait" >/dev/null

echo "Relay '${RELAY_NAME}' is running."

