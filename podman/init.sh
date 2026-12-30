#!/usr/bin/env bash
# Called as root by the entrypoint, only in the optional Podman mode.
set -euo pipefail
die() { echo "aw-podman init: $*" >&2; exit 1; }

valid_id() {
    [[ "$1" =~ ^[1-9][0-9]{0,9}$ ]] && (( 10#$1 <= 4294967294 ))
}

# Keep the range stable across restarts. If either caller ID overlaps the
# usual range, select a second disjoint range. Both exclude UID/GID zero.
subid_start() {
    local uid=$1 gid=$2 first=100000 last=165535
    valid_id "$uid" && valid_id "$gid" || die "CALLER_UID and CALLER_GID must be nonzero numeric IDs"
    if (( (uid >= first && uid <= last) || (gid >= first && gid <= last) )); then
        first=200000
        last=265535
        # If the two IDs occupy both candidate ranges, choose a third one.
        if (( (uid >= first && uid <= last) || (gid >= first && gid <= last) )); then
            first=300000
        fi
    fi
    printf '%s\n' "$first"
}

[[ $# == 3 ]] || die "expected map|preflight|init UID GID"
mode=$1 uid=$2 gid=$3
start=$(subid_start "$uid" "$gid")
length=65536
if [[ "$mode" == map ]]; then
    printf '%s\n' "$start"
    exit 0
fi
[[ ( "$mode" == preflight || "$mode" == init ) && $EUID == 0 ]] || die "preflight/init must run as root"
command -v podman >/dev/null && command -v aw-podman >/dev/null ||
    die "Podman image not built; use the Podman Compose override with --build"
[[ -c /dev/fuse && -c /dev/net/tun ]] || die "missing /dev/fuse or /dev/net/tun"
[[ "$(getcap /usr/bin/newuidmap)" == "/usr/bin/newuidmap cap_setuid=ep" &&
   "$(getcap /usr/bin/newgidmap)" == "/usr/bin/newgidmap cap_setgid=ep" ]] ||
    die "mapping helpers lack the expected narrow file capabilities"

base=/var/lib/aw-podman
marker=$base/identity
identity="$uid:$gid:$start:$length"
[[ -d "$base" && ! -L "$base" ]] && mountpoint -q "$base" ||
    die "dedicated Podman storage volume must be mounted at $base"
[[ "$(stat -c '%u:%g' "$base")" == 0:0 ]] || die "storage volume root must be root-owned"
mode_bits=$(stat -c '%a' "$base")
(( (8#$mode_bits & 022) == 0 )) || die "storage volume root must not be group/other writable"

# Refuse to reuse storage with a different ID map. In particular, never
# recursively chown layers: their different subordinate IDs are intentional.
new_marker=0
if [[ -e "$marker" || -L "$marker" ]]; then
    [[ -f "$marker" && ! -L "$marker" &&
       "$(stat -c '%u:%g:%a' "$marker")" == 0:0:644 &&
       "$(cat "$marker")" == "$identity" ]] ||
        die "storage identity mismatch; keep the original caller IDs or use a fresh volume"
else
    [[ -z "$(find "$base" -mindepth 1 -maxdepth 1 -print -quit)" ]] ||
        die "refusing to initialize a nonempty unmarked volume"
    new_marker=1
fi

# Preflight checks the volume before usermod can change files in agent_home.
[[ "$mode" != preflight ]] || exit 0
[[ "$(id -u agent):$(id -g agent)" == "$uid:$gid" ]] || die "agent UID/GID remapping failed"

# Preserve any allocations for other users; fail on overlapping ranges.
for file in /etc/subuid /etc/subgid; do
    touch "$file"
    if ! awk -F: -v first="$start" -v count="$length" -v owner="$uid" '
        $1 != "agent" && $1 != "ubuntu" && NF == 3 {
            if ($1 == owner || ($2 < first + count && $2 + $3 > first)) exit 1
        }
    ' "$file"; then
        die "conflicting subordinate ID allocation in $file"
    fi
done
for file in /etc/subuid /etc/subgid; do
    # Ubuntu supplies an allocation for the original ubuntu account;
    # usermod versions differ in whether they rename it.
    sed -i -E '/^(agent|ubuntu):/d' "$file"
    printf 'agent:%s:%s\n' "$start" "$length" >> "$file"
done

if (( new_marker )); then
    (umask 022; printf '%s\n' "$identity" > "$marker")
fi
chmod 0755 "$base"
data=$base/data
if [[ ! -e "$data" && ! -L "$data" ]]; then
    install -d -m 0700 -o "$uid" -g "$gid" "$data"
fi
[[ -d "$data" && ! -L "$data" && "$(stat -c '%u:%g' "$data")" == "$uid:$gid" ]] ||
    die "unexpected storage data ownership"
graph=$data/storage
if [[ -e "$graph" || -L "$graph" ]]; then
    [[ -d "$graph" && ! -L "$graph" && "$(stat -c '%u:%g' "$graph")" == "$uid:$gid" ]] ||
        die "unexpected graph root ownership"
fi

# Runtime state stays in the outer container, not in the named volume.
install -d -m 0700 -o "$uid" -g "$gid" /run/aw-podman
