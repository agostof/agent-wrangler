#!/usr/bin/env bash
# Live, opt-in qualification on a Linux Docker host. Uses a disposable
# Compose project, never the real agent_home, projects or Podman volume.
set -euo pipefail
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
image=${AW_PODMAN_TEST_IMAGE:-agentsandbox-podman:local}
uid=$(id -u)
gid=$(id -g)
[[ $uid != 0 && $gid != 0 ]] || { echo "Run this as the ordinary Docker user." >&2; exit 1; }
docker image inspect "$image" >/dev/null || {
    echo "Build the optional image first: docker compose -f docker-compose.yml -f docker-compose.podman.yml build app" >&2
    exit 1
}
tmp=$(mktemp -d)
project="aw-podman-test-$(date +%s)-$$"
cd "$tmp"
cp "$repo/docker-compose.yml" "$repo/docker-compose.podman.yml" .
cat > test.yml <<'YAML'
services:
  app:
    image: "${AW_PODMAN_TEST_IMAGE}"
YAML
mkdir -p workspace projects scripts docs tools config agent_home/{.claude,.codex,.local/state/claude,.gemini/antigravity-cli,.config/antigravity}
printf '{}\n' > agent_home/.claude.json
: > config/tmux.conf
export AW_PODMAN_TEST_IMAGE="$image" CALLER_UID="$uid" CALLER_GID="$gid"
export WORKSPACE="$tmp/workspace" PROJECTS="$tmp/projects"
export CLAUDE_DOT_DIR="$tmp/agent_home/.claude" CLAUDE_CONFIG="$tmp/agent_home/.claude.json"
export CLAUDE_STATE_DIR="$tmp/agent_home/.local/state/claude" CODEX_DOT_DIR="$tmp/agent_home/.codex"
export ANTIGRAVITY_DOT_DIR="$tmp/agent_home/.gemini/antigravity-cli" ANTIGRAVITY_CONFIG_DIR="$tmp/agent_home/.config/antigravity"
export CHOWN_AGENT_HOME=false CHOWN_WORK=false RESTART_POLICY=no
base=(docker compose --env-file /dev/null -p "$project" -f docker-compose.yml)
compose=("${base[@]}" -f docker-compose.podman.yml -f test.yml)
cleanup() {
    local rc=$?
    trap - EXIT
    if ! "${compose[@]}" down --volumes --remove-orphans; then
        echo "Cleanup failed; inspect disposable project $project and $tmp" >&2
        exit 1
    fi
    cd /
    rm -rf -- "$tmp"
    exit "$rc"
}
trap cleanup EXIT

echo "=== Verify base / opt-in Compose configuration ==="
"${base[@]}" config --format json | python3 -c '
import json,sys
app=json.load(sys.stdin)["services"]["app"]
assert "AW_PODMAN_ENABLED" not in app.get("environment",{})
assert not app.get("devices")
assert not app.get("build",{}).get("args",{}).get("AW_INSTALL_PODMAN")
assert not any(v.get("target")=="/var/lib/aw-podman" for v in app["volumes"])
'
"${compose[@]}" config --format json | python3 -c '
import json,sys
app=json.load(sys.stdin)["services"]["app"]
assert str(app["build"]["args"]["AW_INSTALL_PODMAN"]).lower()=="true"
assert app["environment"]["AW_PODMAN_ENABLED"]=="1"
assert any("/dev/fuse" in str(d) for d in app["devices"])
assert any("/dev/net/tun" in str(d) for d in app["devices"])
assert "apparmor:unconfined" in app["security_opt"]
assert "seccomp:unconfined" in app["security_opt"]
assert not app.get("privileged",False)
assert any(v.get("target")=="/var/lib/aw-podman" and v.get("type")=="volume" for v in app["volumes"])
'

printf 'host-file\n' > workspace/from-host.txt
outer() {
    "${compose[@]}" run --rm --name "$project-run" --no-deps --pull never -T app bash -se
}

echo "=== First outer container: build, network, data and ownership ==="
outer <<'INNER'
set -eu
test "$(id -u):$(id -g)" = "$LOCAL_UID:$LOCAL_GID"
jq --version
podman --version
podman info --format json
aw-podman status
podman info --format json | jq -e --arg uid "$LOCAL_UID" --arg gid "$LOCAL_GID" '
    .host.security.rootless and .store.graphDriverName=="overlay" and
    .store.graphRoot=="/var/lib/aw-podman/data/storage" and
    .host.idMappings.uidmap[0].host_id==($uid|tonumber) and
    .host.idMappings.gidmap[0].host_id==($gid|tonumber)
'
echo "=== Native Podman run and build without workaround flags ==="
test "$(podman run --rm docker.io/library/busybox echo native-run)" = native-run
test "$(podman run --rm -v /work:/extra:ro docker.io/library/busybox cat /extra/from-host.txt)" = host-file

mkdir -p /tmp/build-test
cat > /tmp/build-test/Dockerfile <<'DOCKERFILE'
FROM docker.io/library/busybox
ARG CHECK_EXTRA=no
RUN if [ "$CHECK_EXTRA" = yes ]; then test "$(cat /extra/from-host.txt)" = host-file && echo "Build volume OK"; fi
RUN echo "Built in Agent Wrangler" > /message.txt
CMD ["cat", "/message.txt"]
DOCKERFILE
podman build --no-cache -t localhost/aw-smoke /tmp/build-test
test "$(podman run --rm localhost/aw-smoke)" = "Built in Agent Wrangler"
podman build --no-cache --build-arg CHECK_EXTRA=yes -v /work:/extra:ro \
    -t localhost/aw-smoke-extra /tmp/build-test
test "$(podman run --rm localhost/aw-smoke-extra)" = "Built in Agent Wrangler"

podman volume create smoke-data
podman run --rm -v smoke-data:/data -v /work:/work \
    localhost/aw-smoke sh -ec 'test "$(cat /work/from-host.txt)" = host-file; echo persistent > /data/marker; echo nested-file > /work/from-podman.txt'

podman run -d --name smoke-web -p 127.0.0.1:18080:8080 \
    localhost/aw-smoke sh -ec 'mkdir -p /www; echo networking > /www/index.html; exec httpd -f -p 8080 -h /www'
trap 'podman rm -f smoke-web >/dev/null 2>&1 || true' EXIT
podman port smoke-web | grep -F '127.0.0.1:18080'
test "$(curl -fsS --retry 5 --retry-connrefused --connect-timeout 2 --max-time 10 http://127.0.0.1:18080/)" = networking
podman rm -f smoke-web
trap - EXIT
aw-podman usage
INNER
test "$(stat -c '%u:%g' workspace/from-podman.txt)" = "$uid:$gid"
test "$(cat workspace/from-podman.txt)" = nested-file

echo "=== Changed caller identity must be refused before remapping ==="
other_uid=12345
[[ "$uid" != "$other_uid" ]] || other_uid=12346
if "${compose[@]}" run --rm --name "$project-mismatch" --no-deps \
    --pull never -T -e "LOCAL_UID=$other_uid" app true > mismatch.log 2>&1; then
    echo "Unexpected success with changed caller UID" >&2
    exit 1
fi
cat mismatch.log
grep -F 'storage identity mismatch' mismatch.log

echo "=== Second outer container: persisted image and data, then cleanup ==="
outer <<'INNER'
set -eu
podman image exists localhost/aw-smoke
podman image exists localhost/aw-smoke-extra
test "$(podman run --rm --pull=never localhost/aw-smoke)" = "Built in Agent Wrangler"
test "$(podman run --rm --pull=never localhost/aw-smoke-extra)" = "Built in Agent Wrangler"
test "$(podman run --rm --pull=never -v smoke-data:/data localhost/aw-smoke cat /data/marker)" = persistent
# No destructive operation without explicit confirmation.
if aw-podman reset; then exit 1; fi
if aw-podman prune; then exit 1; fi
aw-podman prune --yes
podman volume exists smoke-data
aw-podman reset --yes
test -z "$(podman images -q)"
test -z "$(podman volume ls -q)"
podman info --format json
aw-podman status
INNER
test "$(cat workspace/from-podman.txt)" = nested-file
test "$(cat workspace/from-host.txt)" = host-file
echo "PASS: Agent Wrangler optional Podman smoke test (UID:GID $uid:$gid)"
