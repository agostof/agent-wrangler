# Optional nested rootless Podman

## Scope

This is an opt-in development environment for building and running OCI images
inside the existing Ubuntu 24.04 Agent Wrangler sandbox. It does not use the host
Docker socket, a remote Podman engine, Docker-in-Docker, or a privileged outer
container. The default Agent Wrangler image and startup commands remain the same
(except that `jq` is now always installed).

The standalone proof of concept passed on an Ubuntu 22.04 host (kernel 5.15,
Docker 29.10) with Ubuntu 24.04 / Podman 4.9.3: rootless mapping, pull, build,
run, pasta port forwarding, image/volume persistence, and UID/GID 1000:1000
workspace ownership. A subsequent native configuration test on the same
Ubuntu/Podman version passed all four cases: plain run, run with an additional
bind mount, plain build, and build with an additional bind mount.
The integrated smoke test below qualifies the actual Agent Wrangler image
and the operator's UID/GID on their Docker host.

**Trust boundary:** this is for trusted development workloads, not a hardened
sandbox. The existing outer sandbox uses passwordless sudo, SYS_ADMIN and
unconfined seccomp. The optional override also relaxes AppArmor for this outer
container and passes /dev/fuse and /dev/net/tun. This does not disable AppArmor
globally or change host sysctls. Nested rootless Podman is not an independent
security boundary: the workaround gives inner workloads a recursive read-only
view of the outer sandbox's proc filesystem (including process information).
The outer Docker container's masked/read-only proc submounts are retained;
do not mount the physical host's proc or remove these mount restrictions.
Do not use this feature for untrusted images or production workloads.

## Start and stop

On the Linux Docker host, follow the normal [setup](../README.md#quick-start)
first, including the correct CALLER_UID / CALLER_GID settings in .env.
Check that the two devices exist:

```sh
ls -l /dev/fuse /dev/net/tun
```

Use this explicit override every time you build or start the Podman variant:

```sh
docker compose -f docker-compose.yml -f docker-compose.podman.yml build
docker compose -f docker-compose.yml -f docker-compose.podman.yml up -d
./connect_as_agent_user.sh
```

For a disposable interactive session instead:

```sh
docker compose -f docker-compose.yml -f docker-compose.podman.yml run --rm app
```

Use either the persistent or disposable outer container, not both concurrently:
the two share the same named Podman volume and runtime namespaces do not survive
outer container replacement. Stop any existing sandbox before switching modes.
The optional variant has a separate image tag (`agentsandbox-podman:local`).
Do not name the optional file docker-compose.override.yml, which would enable
it implicitly. The base Compose file still needs no Podman devices or packages.

If you use another optional Compose override, append it explicitly as appropriate.
When disabling Podman, stop the Podman variant and start the base configuration.
Normal `down` (without `--volumes`) preserves nested storage:

```sh
docker compose -f docker-compose.yml -f docker-compose.podman.yml down
docker compose up -d --build
```

## Inside the sandbox

Run native `podman` commands as `agent`, not with sudo:

```sh
podman run --rm docker.io/library/busybox id
podman build -t localhost/my-app .
podman run --rm localhost/my-app
podman ps -a
podman images
```

The optional image's containers.conf supplies the qualified recursive read-only
proc mount by default:

```toml
[containers]
default_sysctls = []
volumes = ["/proc:/proc:ro,rbind,rprivate,noexec,nosuid,nodev"]
```

Native Podman run and build also accept ordinary additional bind mounts, without
repeating the proc workaround (assuming the current directory is the project
context and the Dockerfile uses /extra if needed):

```sh
podman run --rm -v /work:/extra:ro localhost/my-app
podman build -v /work:/extra:ro -t localhost/my-app .
```

Pasta is the default rootless network; neither run nor build needs a networking
flag for the qualified cases. Explicit `--network=host` shares the outer
sandbox network, not the physical host network. Only use it when needed.
The `aw-podman` helper is primarily for storage management; its run, create
and build commands are retained as compatibility aliases that forward arguments
unchanged to native Podman. There is no shell alias or executable shim for
`podman` itself.

The optional environment selects a dedicated containers.conf (rather than
reusing any agent-home defaults), disables default inner sysctls, selects pasta
for rootless networking, uses cgroupfs and file events, and sets a separate
storage configuration. No host sysctl changes are
needed. The Ubuntu `uidmap` helpers have the narrow file capabilities
CAP_SETUID/CAP_SETGID instead of setuid-root permissions.

For application port forwarding inside the outer sandbox:

```sh
podman run -d --name web-test -p 127.0.0.1:18080:8080 \
  docker.io/library/busybox httpd -f -p 8080
curl -i http://127.0.0.1:18080/
podman port web-test
podman rm -f web-test
```

A 404 here is fine: BusyBox has no index.html in this example.
For access via the existing host [port relay](port-forwarding.md), publish an
inner port on the outer sandbox's network interface rather than only its
loopback (e.g. `-p 18080:8080`). Then on the Docker host run
`./port_relay.sh -p 18080` (host-loopback publication by default).
Avoid binding to 0.0.0.0 on the physical host unless intended.
Bridge/custom networks hit read-only sysctls in the earlier nested tests.
Docker Compose compatibility, bridge networking, resource isolation, and
untrusted workloads are outside this development qualification.

## Persistent storage and cleanup

A Compose-managed named volume (`<project>_podman_storage`, normally
`agentsandbox_podman_storage`) is mounted at /var/lib/aw-podman, **outside
the bind-mounted agent home and workspace**. The overlay graph root is
/var/lib/aw-podman/data/storage; it keeps images, layers and named inner
volumes. Runtime state under /run/aw-podman is not persistent. Inner running
processes do not survive outer container removal. Never share the named
volume between concurrently running outer sandboxes.

On startup, the entrypoint creates a dedicated data directory for the
remapped agent UID/GID and assigns 65,536 subordinate IDs (normally beginning
at 100000; a disjoint alternative is selected if a caller ID overlaps).
The volume has a root-owned identity marker recording the IDs and range.
Startup refuses mismatched or unmarked nonempty storage instead of recursively
changing its data. Use a new project/volume for changed caller IDs after
stopping the old sandbox, or explicitly remove the old volume if its data
is no longer needed. Do not recursively chown the store, including via
CHOWN_AGENT_HOME or CHOWN_WORK: mapped layer IDs must be preserved.

Inside the running optional sandbox:

| Command | Effect |
|---|---|
| `aw-podman status` | Rootless configuration, images, containers and named volumes |
| `aw-podman usage` | Podman disk usage |
| `aw-podman prune --yes` | Removes stopped containers and unused resources using native system prune; does not request pruning named volumes |
| `aw-podman reset --yes` | Destructive: removes all nested Podman data, including named volumes, via native system reset |

Stop nested development jobs before cleanup. Reset preserves the enclosing
Docker volume and its identity marker, and does not remove /work, /projects
or agent logins. Do not run native Podman or cleanup with sudo. Do not use
host-wide Docker prune to clean nested storage. If Podman cannot initialize
or the caller IDs changed, stop the outer sandbox first, inspect the exact
volume name, and remove it only if you intend to discard **all** nested data:

```sh
docker compose -f docker-compose.yml -f docker-compose.podman.yml down
docker volume ls --filter label=com.docker.compose.volume=podman_storage
docker volume inspect agentsandbox_podman_storage
# Destructive; confirm the exact volume belongs to this project first:
docker volume rm agentsandbox_podman_storage
```

## Qualification

Host-only tests (no Docker daemon needed; install jq on the host for the
storage-guard tests):

```sh
python3 -m unittest discover -s tests -p 'test_podman.py' -v
```

On a Linux Docker host, build the optional image then run the opt-in,
disposable smoke test as your ordinary Docker user:

```sh
docker compose -f docker-compose.yml -f docker-compose.podman.yml build app
bash tests/podman-smoke.sh
```

The smoke test checks the actual merged Compose configuration, starts two
separate outer containers with a disposable workspace and named volume,
checks the mapped caller IDs and overlay graph root, builds and runs images
using native Podman (including additional bind mounts), serves HTTP via pasta,
verifies bind file ownership and persistent inner images/volumes, checks
rejection of a changed caller identity before remapping, and verifies
prune/reset behavior. It cleans up its temporary Compose project, not your
live sandbox. It requires Python 3,
Docker Compose v2 and the already built optional image. If an alternate
image tag is needed, set AW_PODMAN_TEST_IMAGE. Test on each target host;
the cloud-side tests do not establish live runtime compatibility.
