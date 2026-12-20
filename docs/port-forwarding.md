# Dynamic TCP port forwarding

`port_relay.sh` runs on the Linux Docker host, not inside the agent
container. It publishes ports of a **running** container (by default
`agentsandbox`) without recreating it, installing anything in it, attaching
it to a new network, or interrupting its agent and application processes.

## Quick start

From the repository root on the Docker host:

```bash
./port_relay.sh                         # 127.0.0.1:13000 -> agentsandbox:13000
./port_relay.sh start -p 5173,13000      # replace the default relay
./port_relay.sh status
./port_relay.sh logs
./port_relay.sh stop
```

Services inside the target must listen on a reachable IPv4 interface, for
example `0.0.0.0`, not exclusively its loopback interface. For example,
run `python3 -m http.server 13000 --bind 0.0.0.0` inside the sandbox from an
appropriate working directory, then on the host run
`curl http://127.0.0.1:13000/` (if curl is installed).

## Relay groups

By default there is one container named `port-relay`, with a socat listener
for each requested port. Use the existing `-r` option to choose another
exact Docker container name and manage an independent group of ports.
No separate multi-container mode is required.

```bash
# RTK: frontend and backend share one relay lifecycle
./port_relay.sh start -r rtk -p 1234,8910

# Independent application, with a different host and target port
./port_relay.sh start -r notebook -p 18888:8888

./port_relay.sh list
./port_relay.sh status -r rtk
./port_relay.sh logs -r rtk
./port_relay.sh stop -r rtk
```

Stopping RTK removes only its forwarding, not its frontend, backend,
the notebook relay or the sandbox.

## Port specifications and ranges

The `-p` / `--port` option accepts individual ports, inclusive ranges,
host-to-target mappings and comma-separated lists. It can be repeated.

| Specification | Forwarding |
| --- | --- |
| `13000` | Host 13000 to target 13000 |
| `8080:80` | Host 8080 to target 80 |
| `14000-14004` | Host 14000–14004 to the same five target ports |
| `15000-15002:8000-8002` | Host 15000→8000, 15001→8001, 15002→8002 |

```bash
./port_relay.sh -p 13000,14000-14004 -p 14007,14011-14014
./port_relay.sh start -r rtk -p 15000-15002:8000-8002,8910
```

Both range endpoints are included. Host and target ranges must be ascending
(or a single port) and contain the same number of ports; every endpoint
must be between 1 and 65535. Leading zeros are interpreted as decimal.
Duplicate host ports, including overlaps between ranges and individual
ports, are rejected before replacing a relay. Duplicate target ports are
allowed when their host ports differ.

A relay supports up to 1024 expanded host ports per invocation, including
all individual ports and ranges. This guards against accidentally creating
an enormous number of processes and Docker publishing rules. A range does
not create one container per port; it expands to one socat listener per
port in the selected relay container. Use only the ports you need.

Both `start` and `restart` replace the selected relay's complete configuration;
they do not add ports or reuse previous options. To change a group, pass
the full desired port list again. Only that group's connections are
interrupted. Omitting ports uses 13000; omitting the relay name uses
`port-relay`.

Configuration validation, target/network inspection and image availability
checks occur before removal. Replacement is not transactional: Docker can
still reject a publish request (for example a port is already in use) after
the old relay is removed. Other groups are not replaced. Correct the error
and rerun with the intended configuration.

## Networks and target selection

```bash
./port_relay.sh start -c other-container -r other-relay -p 8080:80
./port_relay.sh start -n agentsandbox_default -r rtk -p 1234,8910
```

A target must be running, unpaused, and connected to a non-internal IPv4
Docker bridge network. If it has multiple networks, explicitly select one
by name. No target network is attached or changed by the utility.

Docker DNS resolves the canonical container name on user-defined bridge
networks (including the default Compose network). Docker's built-in
`bridge` lacks automatic container-name DNS, so the script uses the
inspected IPv4 address there. On that network, stop or recreate the relay
if the destination container is recreated or its address changes; a stale
address could point to a different container. On a DNS-enabled network a
replacement target of the same name may receive new connections. Existing
connections do not survive target replacement. Stop relays before retiring
a target.

## Binding and safety

Host publishing defaults to IPv4 loopback, `127.0.0.1`. Override this only
when intentional:

```bash
# Intentionally publish on all IPv4 host interfaces.
./port_relay.sh start -r rtk -b 0.0.0.0 -p 1234,8910
```

This can expose unauthenticated development servers to other computers.
Do not publish services to untrusted networks. The bind address controls
published host ports; peers on the existing bridge network can still reach
reachable services. Docker versions before 28.0.0 have a documented
[localhost publishing caveat](https://docs.docker.com/engine/network/port-publishing/):
hosts on the same layer-2 segment could reach loopback-published ports.

No Docker socket, volumes, elevated privileges, or additional permanent
daemon are added to the relay; it uses a read-only root filesystem,
`no-new-privileges`, drops capabilities (except NET_BIND_SERVICE when using
a privileged listener port), and uses Docker's init process. The host
operator must already have Docker access. Do not grant Docker access to
agents to manage relays.

## Registry and diagnostics

Docker is the only state store. The script labels each relay with its
ownership, role, exact group name, canonical target name, bind address,
and normalized host-to-target port specifications. The last metadata value
is necessary because Docker's own publishing maps host ports to **relay**
ports, not to the final target ports.

```bash
docker ps -a \
  --filter label=agent-wrangler.managed=true \
  --filter label=agent-wrangler.role=port-relay
docker inspect rtk
docker port rtk
```

The script refuses to stop, replace, or inspect an unrelated or unlabeled
container with a matching relay name. In particular, a relay from the
original version of this script is unlabeled. To migrate it, first verify
its identity and configuration yourself using `docker inspect port-relay`.
If it is indeed the old relay, remove it explicitly with
`docker rm -f port-relay` and start the new version with the desired ports.
Alternatively use a different name, provided the requested host ports
are free. Never remove an unrelated container to resolve a name conflict.

The relay supervisor exits when any socat listener process dies. Startup
requires the Docker health check to confirm that all relay TCP sockets are
listening, but does not require the destination services to accept connections.
Application availability is separate; use an actual protocol request
such as curl (for HTTP) to verify end-to-end connectivity.

`status` exits nonzero for absent, stopped, starting, or unhealthy relays;
`list` includes stopped relays. Failed/exited containers are retained for
`logs` and `status`; `stop` explicitly removes them. The default restart policy
is `no`, so there is no automatic forwarding after a daemon or host restart.
The relay may remain running when the target stops, and it won't make a
stopped target start.

## Dependencies and limitations

The utility requires Bash 4.3+, Docker Engine and its CLI on the Linux host,
and standard shell utilities. No extra host plugin, language runtime or
target image changes are needed. Docker pulls `alpine/socat` if absent.
For reproducibility, supply a tested registry digest using
`PORT_RELAY_IMAGE=alpine/socat@sha256:<digest>`. The default tag is not pinned.

TCP/IPv4 only; no UDP, IPv6 forwarding, authentication, TLS termination,
application startup/stop, or automatic port discovery. The destination sees
the relay as its TCP client. This utility is for personal development on a
host you control, not production or multi-user isolation.

## Tests

The mock-Docker CLI tests do not require Docker and run with the existing
pytest suite (or directly with Python's standard library):

```bash
python3 -m pytest tests/test_port_relay.py
python3 -m unittest discover -s tests -p test_port_relay.py
```

For an opt-in smoke test using a real Docker daemon, see the test file:

```bash
AW_TEST_DOCKER=1 python3 -m pytest tests/test_port_relay.py
```

It creates a temporary bridge network, TCP echo target and relay groups,
checks mapped-range round trips and lifecycle independence, and removes its own test
containers/network in cleanup. Run on a development Docker host only.
