#!/usr/bin/env bash
set -euo pipefail

VERSION="0.8"
ROOT_DIR=""
CFG_PATH="/etc/noty/config.yml"
FORCE=0
PRUNE=1
LOCKED=0
MODE=""
POS_ARGS=()

_usage() {
    cat <<EOF
NotyLinux Declarative System & Package Manager v${VERSION}
Usage: noty <command> [args] [flags]

Commands:
  init                Initialize minimal FHS + usr-merge rootfs structure
  apply               Declaratively sync system using noty.lock.yml (if present)
  update              Sync repos, re-resolve versions/hashes, apply & update noty.lock.yml
  sync                Fetch/update repositories defined in config.yml
  install <pkg[@ver]> Build/fetch and install a package (alias: build)
  remove <pkg>        Uninstall a package safely (checks reverse deps & shared files)
  list                List installed packages
  info <pkg>          Show metadata and files for an installed package
  generations         List saved system generations (lockfile snapshots)
  rollback [id]       Rollback system to previous (or specified) generation
  version             Show version
  help                Show this help message

Flags:
  -r, --root <path>    Target rootfs directory (e.g., ./noty-rootfs)
  -c, --config <path>  Path to config.yml (default: /etc/noty/config.yml)
  -f, --force          Force reinstall or force remove ignoring reverse dependencies
      --locked         Strict reproducible mode: fail if noty.lock.yml is missing or out of sync
      --no-prune       Do not remove unlisted packages during 'noty apply' / 'update'
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -r|--root)
            [[ $# -lt 2 ]] && { echo "Error: '$1' requires a path argument."; exit 1; }
            ROOT_DIR="${2%/}"
            shift 2
            ;;
        -c|--config)
            [[ $# -lt 2 ]] && { echo "Error: '$1' requires a path argument."; exit 1; }
            CFG_PATH="$2"
            shift 2
            ;;
        -f|--force)
            FORCE=1
            shift
            ;;
        --locked)
            LOCKED=1
            shift
            ;;
        --no-prune)
            PRUNE=0
            shift
            ;;
        -h|--help)
            _usage
            exit 0
            ;;
        -v|--version)
            echo "$VERSION"
            exit 0
            ;;
        -*)
            echo "Error: unknown flag '$1'"
            exit 1
            ;;
        *)
            if [[ -z "$MODE" ]]; then
                MODE="$1"
            else
                POS_ARGS+=("$1")
            fi
            shift
            ;;
    esac
done

case "$MODE" in
    ""|"help") _usage; exit 0 ;;
    "version") echo "$VERSION"; exit 0 ;;
esac

if [[ -n "$ROOT_DIR" && -f "$CFG_PATH" && "$CFG_PATH" != /* ]]; then
    CFG="$CFG_PATH"
elif [[ -n "$ROOT_DIR" && "$CFG_PATH" == /* && ! -f "${ROOT_DIR}${CFG_PATH}" && -f "$CFG_PATH" ]]; then
    CFG="$CFG_PATH"
else
    CFG="${ROOT_DIR}${CFG_PATH}"
fi

if [[ -n "$ROOT_DIR" ]]; then
    mkdir -p "$ROOT_DIR"
    ROOT_DIR="$(cd "$ROOT_DIR" && pwd)"
fi

if [[ -f "$CFG" ]]; then
    CFG="$(cd "$(dirname "$CFG")" && pwd)/$(basename "$CFG")"
fi

LOCK_FILE="$(dirname "$CFG")/noty.lock.yml"

CACHE_DIR="${ROOT_DIR}/usr/pkg"
DL_CACHE_DIR="${CACHE_DIR}/cache"
REPO_DIR="${CACHE_DIR}/repos"
BUILD_DIR="${CACHE_DIR}/build"
STAGE_DIR="${CACHE_DIR}/stage"
STATE_DIR="${CACHE_DIR}/installed"
GEN_DIR="${CACHE_DIR}/generations"

DEPS=("bash" "yq" "tar" "find" "sort")

declare -A RESOLVING=()
declare -A VISITED_PKGS=()
declare -A DESIRED_PKGS=()
declare -A IGNORE_DEPS=()
declare -A LOCK_REPOS=()
declare -A LOCK_PKGS=()

_load_ignore_deps() {
    [[ -f "$CFG" ]] || return 0
    local ignored=() d
    mapfile -t ignored <<< "$(yq -r '.system.ignore_deps // [] | .[]' "$CFG" 2>/dev/null || true)"
    for d in "${ignored[@]}"; do
        [[ -n "$d" ]] && IGNORE_DEPS["$d"]=1
    done
    return 0
}

USE_LOCK=0
LOCK_ARCH="x86_64"
NEED_LDCONFIG=0

_check_deps() {
    local need_cfg="${1:-1}"
    for dep in "${DEPS[@]}"; do
        if ! command -v "$dep" >/dev/null 2>&1; then
            echo "Error: cannot find '$dep' in \$PATH."
            exit 1
        fi
    done

    if ! yq --version 2>&1 | grep -q "mikefarah/yq"; then
        echo "Error: please install mikefarah/yq (https://github.com/mikefarah/yq/)"
        exit 1
    fi

    if [[ "$need_cfg" == "1" && ! -f "$CFG" ]]; then
        echo "Error: config file '$CFG' not found."
        exit 1
    fi
    [[ "$need_cfg" == "1" ]] && _load_ignore_deps

    mkdir -p "$DL_CACHE_DIR" "$REPO_DIR" "$BUILD_DIR" "$STAGE_DIR" "$STATE_DIR" "$GEN_DIR"
}

_download() {
    local url="$1"
    local out="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fL --progress-bar -o "$out" "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -q --show-progress -O "$out" "$url"
    else
        echo "Error: neither 'curl' nor 'wget' found in \$PATH."
        exit 1
    fi
}

# Fetch URL using /usr/pkg/cache/ (validates sha256 on hit for instant offline rollback/reinstall)
_fetch_cached() {
    local url="$1"
    local dl_name="$2"
    local dest="$3"
    local expected_sha="${4:-}"
    local cached="${DL_CACHE_DIR}/${dl_name}"

    if [[ -f "$cached" ]]; then
        if [[ -n "$expected_sha" ]] && command -v sha256sum >/dev/null 2>&1; then
            local csha
            csha=$(sha256sum "$cached" | awk '{print $1}')
            if [[ "$csha" == "$expected_sha" ]]; then
                echo "  -> Using cached $dl_name"
                cp -f "$cached" "$dest"
                return 0
            fi
            echo "  -> Cache hash mismatch for $dl_name, re-downloading..."
        else
            echo "  -> Using cached $dl_name"
            cp -f "$cached" "$dest"
            return 0
        fi
    fi

    echo "  -> Fetching $url"
    _download "$url" "${cached}.part"
    mv -f "${cached}.part" "$cached"
    cp -f "$cached" "$dest"
}

_run_ldconfig() {
    [[ "$NEED_LDCONFIG" == "1" ]] || return 0
    NEED_LDCONFIG=0
    local ldcfg=""
    if command -v ldconfig >/dev/null 2>&1; then
        ldcfg="ldconfig"
    elif [[ -x /usr/sbin/ldconfig ]]; then
        ldcfg="/usr/sbin/ldconfig"
    elif [[ -x /sbin/ldconfig ]]; then
        ldcfg="/sbin/ldconfig"
    fi
    [[ -n "$ldcfg" ]] || return 0

    if [[ -n "$ROOT_DIR" ]]; then
        "$ldcfg" -r "$ROOT_DIR" 2>/dev/null || true
    else
        "$ldcfg" 2>/dev/null || true
    fi
}

_record_lock_repo() {
    local name="$1" rtype="$2" url="$3" branch="$4" commit="$5" rfile="$6" sha="$7"
    local block=""
    block+="  ${name}:"$'\n'
    block+="    source: [${rtype}, ${url}]"$'\n'
    [[ -n "$branch" ]] && block+="    branch: ${branch}"$'\n'
    [[ -n "$commit" ]] && block+="    commit: ${commit}"$'\n'
    [[ -n "$rfile" ]]  && block+="    file: ${rfile}"$'\n'
    [[ -n "$sha" ]]    && block+="    sha256: ${sha}"$'\n'
    LOCK_REPOS["$name"]="$block"
}

_record_lock_pkg() {
    local name="$1" ver="$2" stype="$3" surl="$4" sha="$5" commit="$6" deps_csv="$7"
    local block=""
    block+="  ${name}:"$'\n'
    block+="    version: \"${ver}\""$'\n'
    if [[ -n "$surl" ]]; then
        block+="    source: [${stype}, ${surl}]"$'\n'
    else
        block+="    source: [${stype}]"$'\n'
    fi
    [[ -n "$sha" ]]    && block+="    sha256: ${sha}"$'\n'
    [[ -n "$commit" ]] && block+="    commit: ${commit}"$'\n'
    if [[ -n "$deps_csv" ]]; then
        local deps_inline="${deps_csv//,/, }"
        block+="    deps: [${deps_inline}]"$'\n'
    fi
    LOCK_PKGS["$name"]="$block"
}

_write_lock_and_generation() {
    local tmp
    tmp="$(mktemp)"
    {
        echo "lock_version: 1"
        echo "noty_version: \"${VERSION}\""
        echo "arch: ${LOCK_ARCH}"
        echo "generated_at: \"$(date '+%Y-%m-%dT%H:%M:%S%z')\""
        if [[ "${#LOCK_REPOS[@]}" -eq 0 ]]; then
            echo "repos: {}"
        else
            echo "repos:"
            local k
            while IFS= read -r k; do
                [[ -n "$k" ]] && printf '%s' "${LOCK_REPOS[$k]}"
            done <<< "$(printf '%s\n' "${!LOCK_REPOS[@]}" | LC_ALL=C sort)"
        fi
        if [[ "${#LOCK_PKGS[@]}" -eq 0 ]]; then
            echo "packages: {}"
        else
            echo "packages:"
            local k
            while IFS= read -r k; do
                [[ -n "$k" ]] && printf '%s' "${LOCK_PKGS[$k]}"
            done <<< "$(printf '%s\n' "${!LOCK_PKGS[@]}" | LC_ALL=C sort)"
        fi
    } > "$tmp"

    local changed=1
    if [[ -f "$LOCK_FILE" ]]; then
        local old_body new_body
        old_body=$(grep -v '^generated_at:' "$LOCK_FILE" || true)
        new_body=$(grep -v '^generated_at:' "$tmp" || true)
        [[ "$old_body" == "$new_body" ]] && changed=0
    fi

    if [[ "$changed" == "1" || ! -f "$LOCK_FILE" ]]; then
        cp -f "$tmp" "$LOCK_FILE"
        echo ">>> Updated lockfile: $LOCK_FILE"
    fi
    rm -f "$tmp"

    local save_gen=0
    if [[ ! -L "${GEN_DIR}/current" ]]; then
        save_gen=1
    else
        local cur_body new_body
        cur_body=$(grep -v '^generated_at:' "${GEN_DIR}/current" 2>/dev/null || true)
        new_body=$(grep -v '^generated_at:' "$LOCK_FILE" 2>/dev/null || true)
        [[ "$cur_body" != "$new_body" ]] && save_gen=1
    fi

    if [[ "$save_gen" == "1" ]]; then
        local max_num=0 g num
        for g in "${GEN_DIR}"/gen-*.lock.yml; do
            [[ -f "$g" ]] || continue
            num="${g##*/gen-}"
            num="${num%.lock.yml}"
            num=$((10#$num))
            (( num > max_num )) && max_num=$num
        done
        local gen_name
        gen_name=$(printf "gen-%04d.lock.yml" "$((max_num + 1))")
        cp -f "$LOCK_FILE" "${GEN_DIR}/${gen_name}"
        ln -sfn "$gen_name" "${GEN_DIR}/current"
        echo ">>> Saved generation: ${gen_name%.lock.yml}"
    fi
}

_init_rootfs() {
    local target="${ROOT_DIR:-/}"
    echo ">>> Initializing minimal FHS + usr-merge rootfs at: $target"

    mkdir -p \
        "${ROOT_DIR}/boot" \
        "${ROOT_DIR}/dev" \
        "${ROOT_DIR}/etc/noty" \
        "${ROOT_DIR}/etc/init.d" \
        "${ROOT_DIR}/etc/pam.d" \
        "${ROOT_DIR}/etc/sudoers.d" \
        "${ROOT_DIR}/etc/skel" \
        "${ROOT_DIR}/home" \
        "${ROOT_DIR}/mnt" \
        "${ROOT_DIR}/proc" \
        "${ROOT_DIR}/root" \
        "${ROOT_DIR}/run" \
        "${ROOT_DIR}/sys" \
        "${ROOT_DIR}/tmp" \
        "${ROOT_DIR}/var/log" \
        "${ROOT_DIR}/var/tmp" \
        "${ROOT_DIR}/usr/bin" \
        "${ROOT_DIR}/usr/include" \
        "${ROOT_DIR}/usr/lib" \
        "${ROOT_DIR}/usr/share" \
        "${ROOT_DIR}/usr/pkg/cache" \
        "${ROOT_DIR}/usr/pkg/repos" \
        "${ROOT_DIR}/usr/pkg/build" \
        "${ROOT_DIR}/usr/pkg/stage" \
        "${ROOT_DIR}/usr/pkg/installed" \
        "${ROOT_DIR}/usr/pkg/generations"

    chmod 1777 "${ROOT_DIR}/tmp" "${ROOT_DIR}/var/tmp"
    chmod 0700 "${ROOT_DIR}/root"

    ln -sfn usr/bin "${ROOT_DIR}/bin"
    ln -sfn usr/bin "${ROOT_DIR}/sbin"
    ln -sfn usr/lib "${ROOT_DIR}/lib"
    ln -sfn usr/lib "${ROOT_DIR}/lib64"
    ln -sfn bin "${ROOT_DIR}/usr/sbin"
    ln -sfn lib "${ROOT_DIR}/usr/lib64"
    ln -sfn /run "${ROOT_DIR}/var/run"

    if [[ -f "./noty/config.yml" ]]; then
        cp ./noty/config.yml "${ROOT_DIR}/etc/noty/"; fi
    if [[ -f "./noty/noty.lock.yml" ]]; then
        cp ./noty/noty.lock.yml "${ROOT_DIR}/etc/noty"; fi

    [[ -f "${ROOT_DIR}/etc/os-release" ]] || cat > "${ROOT_DIR}/etc/os-release" <<EOF
NAME="NotyLinux"
ID=notylinux
PRETTY_NAME="NotyLinux"
VERSION_ID="${VERSION}"
EOF

    [[ -f "${ROOT_DIR}/etc/passwd" ]] || cat > "${ROOT_DIR}/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/usr/bin/bash
nobody:x:65534:65534:nobody:/:/usr/bin/false
messagebus:x:102:102:D-Bus:/nonexistent:/usr/bin/false
EOF

    [[ -f "${ROOT_DIR}/etc/group" ]] || cat > "${ROOT_DIR}/etc/group" <<'EOF'
root:x:0:
wheel:x:10:
audio:x:18:
video:x:27:
input:x:97:
render:x:98:
messagebus:x:102:
nogroup:x:65534:
EOF

    if [[ ! -f "${ROOT_DIR}/etc/shadow" ]]; then
        cat > "${ROOT_DIR}/etc/shadow" <<'EOF'
root::0:0:99999:7:::
nobody:*:0:0:99999:7:::
messagebus:*:0:0:99999:7:::
EOF
        chmod 600 "${ROOT_DIR}/etc/shadow"
    fi

    [[ -f "${ROOT_DIR}/etc/machine-id" ]] || echo "0123456789abcdef0123456789abcdef" > "${ROOT_DIR}/etc/machine-id"

    [[ -f "${ROOT_DIR}/etc/hosts" ]] || cat > "${ROOT_DIR}/etc/hosts" <<'EOF'
127.0.0.1 localhost
127.0.1.1 notylinux
::1       localhost
EOF

    [[ -f "${ROOT_DIR}/etc/nsswitch.conf" ]] || cat > "${ROOT_DIR}/etc/nsswitch.conf" <<'EOF'
passwd: files
group: files
shadow: files
hosts: files dns
EOF

    [[ -f "${ROOT_DIR}/etc/pam.d/common-auth" ]] || cat > "${ROOT_DIR}/etc/pam.d/common-auth" <<'EOF'
auth    sufficient    pam_unix.so nullok
auth    sufficient    pam_permit.so
EOF
    [[ -f "${ROOT_DIR}/etc/pam.d/common-account" ]] || cat > "${ROOT_DIR}/etc/pam.d/common-account" <<'EOF'
account sufficient    pam_unix.so
account sufficient    pam_permit.so
EOF
    [[ -f "${ROOT_DIR}/etc/pam.d/common-password" ]] || cat > "${ROOT_DIR}/etc/pam.d/common-password" <<'EOF'
password sufficient   pam_unix.so sha512 shadow nullok
password sufficient   pam_permit.so
EOF
    [[ -f "${ROOT_DIR}/etc/pam.d/common-session" ]] || cat > "${ROOT_DIR}/etc/pam.d/common-session" <<'EOF'
session optional      pam_unix.so
session sufficient    pam_permit.so
EOF
    [[ -f "${ROOT_DIR}/etc/pam.d/common-session-noninteractive" ]] || cat > "${ROOT_DIR}/etc/pam.d/common-session-noninteractive" <<'EOF'
session optional      pam_unix.so
session sufficient    pam_permit.so
EOF

    if [[ ! -f "${ROOT_DIR}/etc/sudoers.d/wheel" ]]; then
        echo "%wheel ALL=(ALL:ALL) NOPASSWD: ALL" > "${ROOT_DIR}/etc/sudoers.d/wheel"
        chmod 0440 "${ROOT_DIR}/etc/sudoers.d/wheel"
    fi

    [[ -f "${ROOT_DIR}/etc/skel/.xinitrc" ]] || cat > "${ROOT_DIR}/etc/skel/.xinitrc" <<'EOF'
#!/bin/sh
command -v pipewire >/dev/null 2>&1 && pipewire &
command -v pipewire-pulse >/dev/null 2>&1 && pipewire-pulse &
command -v wireplumber >/dev/null 2>&1 && wireplumber &
exec i3
EOF

    [[ -f "${ROOT_DIR}/etc/profile" ]] || cat > "${ROOT_DIR}/etc/profile" <<'EOF'
export PATH="/usr/bin:/usr/sbin"
export HOME="${HOME:-/root}"
export TERM="${TERM:-xterm-256color}"
export PS1='[noty:\w]\$ '
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
mkdir -p "$XDG_RUNTIME_DIR" 2>/dev/null && chmod 700 "$XDG_RUNTIME_DIR" 2>/dev/null || true
export LIBSEAT_BACKEND=seatd
export MOZ_ENABLE_WAYLAND=1
export WLR_RENDERER_ALLOW_SOFTWARE=1
export WLR_NO_HARDWARE_CURSORS=1
export XKB_DEFAULT_LAYOUT=us
EOF

    [[ -f "${ROOT_DIR}/etc/ld.so.conf" ]] || cat > "${ROOT_DIR}/etc/ld.so.conf" <<'EOF'
/usr/lib
/usr/lib/x86_64-linux-gnu
EOF

    [[ -f "${ROOT_DIR}/etc/resolv.conf" ]] || cat > "${ROOT_DIR}/etc/resolv.conf" <<'EOF'
nameserver 1.1.1.1
nameserver 8.8.8.8
EOF

    [[ -f "${ROOT_DIR}/etc/issue" ]] || cat > "${ROOT_DIR}/etc/issue" <<'EOF'

======================================================
  NotyLinux  (\l)
------------------------------------------------------
  Login:  guest  (desktop, no password)
          root   (admin, no password)

  Desktop : startx (i3) / sway
  Wi-Fi   : nmtui        Install OS : sudo noty-install
======================================================

EOF

    [[ -f "${ROOT_DIR}/etc/inittab" ]] || cat > "${ROOT_DIR}/etc/inittab" <<'EOF'
::sysinit:/etc/init.d/rcS
tty1::respawn:/usr/bin/agetty --noclear tty1 38400 linux
tty2::respawn:/usr/bin/agetty --noclear tty2 38400 linux
ttyS0::respawn:/usr/bin/agetty -L ttyS0 115200 vt100
::ctrlaltdel:/usr/bin/reboot
::shutdown:/usr/bin/umount -a -r
EOF

    if [[ ! -f "${ROOT_DIR}/etc/init.d/rcS" ]]; then
        cat > "${ROOT_DIR}/etc/init.d/rcS" <<'EOF'
#!/usr/bin/sh
export PATH=/usr/bin:/usr/sbin

mount -t proc proc /proc 2>/dev/null || true
mount -t sysfs sysfs /sys 2>/dev/null || true
mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
mkdir -p /dev/pts /dev/shm /run /tmp
chmod 1777 /dev/shm /tmp
mount -t devpts devpts /dev/pts 2>/dev/null || true
mount -t tmpfs tmpfs /run 2>/dev/null || true
mount -t tmpfs tmpfs /tmp 2>/dev/null || true
mkdir -p /run/dbus /run/user/0 /var/lib/NetworkManager /run/wpa_supplicant
chmod 700 /run/user/0

ln -sfn /proc/self/fd /dev/fd 2>/dev/null || true
[ -f /etc/hostname ] && hostname -F /etc/hostname 2>/dev/null || true

# Fix home directory ownership for regular users (UID >= 1000) after -all-root SquashFS
awk -F: '$3 >= 1000 && $3 < 65000 { print $1, $3, $4, $6 }' /etc/passwd | while read -r u uid gid home; do
    mkdir -p "/run/user/${uid}" "$home" 2>/dev/null || true
    chown "${uid}:${gid}" "/run/user/${uid}" 2>/dev/null || true
    chmod 700 "/run/user/${uid}" 2>/dev/null || true
    chown -R "${uid}:${gid}" "$home" 2>/dev/null || true
done
chmod 4755 /usr/bin/sudo 2>/dev/null || true
chmod 0440 /etc/sudoers /etc/sudoers.d/wheel 2>/dev/null || true

# Probe hardware (GPU, USB HID, Wi-Fi, Ethernet)
if [ -x /usr/lib/systemd/systemd-udevd ]; then
    /usr/lib/systemd/systemd-udevd --daemon 2>/dev/null || true
    udevadm trigger --type=subsystems --action=add 2>/dev/null || true
    udevadm trigger --type=devices --action=add 2>/dev/null || true
    udevadm settle --timeout=5 2>/dev/null || true
fi

# Start D-Bus + wpa_supplicant + NetworkManager (with udhcpc fallback)
if [ -x /usr/bin/dbus-daemon ]; then
    dbus-daemon --system --fork 2>/dev/null || true
    i=0
    while [ ! -S /run/dbus/system_bus_socket ] && [ "$i" -lt 20 ]; do
        sleep 0.1
        i=$((i + 1))
    done
fi
ip link set lo up 2>/dev/null || true
modprobe virtio_net 2>/dev/null || true
if [ -x /usr/sbin/wpa_supplicant ] || [ -x /usr/bin/wpa_supplicant ]; then
    wpa_supplicant -u -s -O /run/wpa_supplicant >/var/log/wpa_supplicant.log 2>&1 &
fi
if [ -x /usr/sbin/NetworkManager ] || [ -x /usr/bin/NetworkManager ]; then
    NetworkManager >/var/log/NetworkManager.log 2>&1 &
else
    for iface in /sys/class/net/*; do
        dev=$(basename "$iface")
        [ "$dev" = "lo" ] && continue
        ip link set "$dev" up 2>/dev/null || true
        udhcpc -i "$dev" -n -q -s /etc/udhcpc.script >/dev/null 2>&1 &
    done
fi

# Start seatd for Wayland sessions
if [ -x /usr/bin/seatd ]; then
    seatd -g video >/var/log/seatd.log 2>&1 &
fi

echo ""
echo "Welcome to NotyLinux!"
echo ""
EOF
        chmod 755 "${ROOT_DIR}/etc/init.d/rcS"
    fi

    if [[ ! -f "${ROOT_DIR}/etc/udhcpc.script" ]]; then
        cat > "${ROOT_DIR}/etc/udhcpc.script" <<'EOF'
#!/usr/bin/sh
export PATH=/usr/bin
case "$1" in
    bound|renew)
        ip addr flush dev "$interface" 2>/dev/null || true
        ip addr add "${ip}/${mask:-24}" dev "$interface"
        [ -n "$router" ] && ip route replace default via "$router" dev "$interface"
        if [ -n "$dns" ]; then
            : > /etc/resolv.conf
            for d in $dns; do
                echo "nameserver $d" >> /etc/resolv.conf
            done
        fi
        ;;
esac
EOF
        chmod 755 "${ROOT_DIR}/etc/udhcpc.script"
    fi

    echo ">>> Rootfs skeleton initialized."
}

_sync_repo() {
    local repo_name="$1"
    local src_type src_url branch repo_file target_dir
    local locked_commit="" locked_sha="" actual_commit="" actual_sha=""

    src_type=$(r="$repo_name" yq -r '.repos[strenv(r)].source[0] // ""' "$CFG")
    src_url=$(r="$repo_name" yq -r '.repos[strenv(r)].source[1] // ""' "$CFG")
    branch=$(r="$repo_name" yq -r '.repos[strenv(r)].branch // ""' "$CFG")
    repo_file=$(r="$repo_name" yq -r '.repos[strenv(r)].file // ""' "$CFG")
    target_dir="${REPO_DIR}/${repo_name}"

    if [[ "$USE_LOCK" == "1" && -f "$LOCK_FILE" ]]; then
        locked_commit=$(r="$repo_name" yq -r '.repos[strenv(r)].commit // ""' "$LOCK_FILE" 2>/dev/null || true)
        locked_sha=$(r="$repo_name" yq -r '.repos[strenv(r)].sha256 // ""' "$LOCK_FILE" 2>/dev/null || true)
    fi

    mkdir -p "$target_dir"

    if [[ "$src_type" == "git" ]]; then
        command -v git >/dev/null 2>&1 || { echo "Error: 'git' is required to sync '$repo_name'."; exit 1; }
        local git_branch="${branch:-master}"
        if [[ -n "$locked_commit" ]]; then
            echo ">>> Syncing git repo '$repo_name' (locked @ ${locked_commit:0:12})..."
            if [[ ! -d "${target_dir}/.git" ]]; then
                rm -rf "$target_dir"
                git clone --single-branch --branch "$git_branch" "$src_url" "$target_dir"
            fi
            if ! git -C "$target_dir" cat-file -e "${locked_commit}^{commit}" 2>/dev/null; then
                git -C "$target_dir" fetch origin "$git_branch"
            fi
            git -C "$target_dir" checkout -q "$locked_commit"
        else
            echo ">>> Syncing git repo '$repo_name' ($git_branch)..."
            if [[ -d "${target_dir}/.git" ]]; then
                git -C "$target_dir" fetch --depth=1 origin "$git_branch"
                git -C "$target_dir" reset --hard "origin/${git_branch}"
            else
                rm -rf "$target_dir"
                git clone --depth=1 --single-branch --branch "$git_branch" "$src_url" "$target_dir"
            fi
        fi
        actual_commit=$(git -C "$target_dir" rev-parse HEAD)
        branch="$git_branch"
    elif [[ "$src_type" == "url" ]]; then
        local out_name="${repo_file:-$(basename "$src_url")}"
        if [[ "$USE_LOCK" == "1" && -n "$locked_sha" && -f "${target_dir}/${out_name}" ]]; then
            actual_sha=$(sha256sum "${target_dir}/${out_name}" | awk '{print $1}')
            if [[ "$actual_sha" == "$locked_sha" ]]; then
                echo ">>> Repo '$repo_name' matches locked sha256."
            else
                echo ">>> Downloading url repo '$repo_name'..."
                _download "$src_url" "${target_dir}/${out_name}"
                actual_sha=$(sha256sum "${target_dir}/${out_name}" | awk '{print $1}')
            fi
        else
            echo ">>> Downloading url repo '$repo_name'..."
            _download "$src_url" "${target_dir}/${out_name}"
            actual_sha=$(sha256sum "${target_dir}/${out_name}" | awk '{print $1}')
        fi
        if [[ "$LOCKED" == "1" && -n "$locked_sha" && "$actual_sha" != "$locked_sha" ]]; then
            echo "Error: --locked mode: repo '$repo_name' sha256 mismatch ($actual_sha != $locked_sha)."
            exit 1
        fi
    elif [[ "$src_type" == "local" ]]; then
        echo ">>> Syncing local repo '$repo_name' from '$src_url'..."
        cp -a "${src_url}/." "$target_dir/"
    else
        echo "Error: invalid source type '$src_type' for repo '$repo_name'."
        exit 1
    fi

    if [[ -n "$repo_file" && ! -f "${target_dir}/${repo_file}" ]]; then
        echo "Error: target package file '${target_dir}/${repo_file}' not found."
        exit 1
    fi
    if [[ -z "$actual_sha" && -n "$repo_file" && -f "${target_dir}/${repo_file}" ]]; then
        actual_sha=$(sha256sum "${target_dir}/${repo_file}" | awk '{print $1}')
    fi

    _record_lock_repo "$repo_name" "$src_type" "$src_url" "$branch" "$actual_commit" "$repo_file" "$actual_sha"
}

# Spec-compliant Debian/semver version comparator (works identically in GNU awk and BusyBox awk)
# Handles epochs ('1:...'), numeric chunks, and '~' sorting before everything (even end-of-string).
# Returns 0 if $1 >= $2
_ver_ge() {
    local a="$1" b="$2"
    [[ "$a" == "$b" ]] && return 0
    awk -v a="$a" -v b="$b" '
    function ord_char(c,    idx) {
        if (c == "~") return -1
        if (c == "")  return 0
        if (c ~ /^[A-Za-z]$/) {
            idx = index("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz", c)
            return idx
        }
        return 100 + index(" !\"#$%&'\''()*+,-./:;<=>?@[\\]^_`{|}", c)
    }
    function cmp_nonnum(sa, sb,    la, lb, i, ca, cb, oa, ob) {
        la = length(sa); lb = length(sb)
        for (i = 1; i <= la || i <= lb; i++) {
            ca = (i <= la ? substr(sa, i, 1) : "")
            cb = (i <= lb ? substr(sb, i, 1) : "")
            if (ca != cb) {
                oa = ord_char(ca); ob = ord_char(cb)
                return (oa > ob ? 1 : -1)
            }
        }
        return 0
    }
    function cmp_part(va, vb,    ia, ib, la, lb, na, nb, da, db, r) {
        ia = 1; ib = 1; la = length(va); lb = length(vb)
        while (ia <= la || ib <= lb) {
            na = ""
            while (ia <= la && substr(va, ia, 1) !~ /^[0-9]$/) { na = na substr(va, ia, 1); ia++ }
            nb = ""
            while (ib <= lb && substr(vb, ib, 1) !~ /^[0-9]$/) { nb = nb substr(vb, ib, 1); ib++ }
            r = cmp_nonnum(na, nb)
            if (r != 0) return r

            da = ""
            while (ia <= la && substr(va, ia, 1) ~ /^[0-9]$/) { da = da substr(va, ia, 1); ia++ }
            db = ""
            while (ib <= lb && substr(vb, ib, 1) ~ /^[0-9]$/) { db = db substr(vb, ib, 1); ib++ }
            if (da == "") da = "0"
            if (db == "") db = "0"
            if ((da + 0) != (db + 0)) return ((da + 0) > (db + 0) ? 1 : -1)
        }
        return 0
    }
    BEGIN {
        ea = 0; eb = 0
        if (index(a, ":") > 0) { ea = substr(a, 1, index(a, ":") - 1) + 0; a = substr(a, index(a, ":") + 1) }
        if (index(b, ":") > 0) { eb = substr(b, 1, index(b, ":") - 1) + 0; b = substr(b, index(b, ":") + 1) }
        if (ea != eb) exit (ea > eb ? 0 : 1)
        exit (cmp_part(a, b) >= 0 ? 0 : 1)
    }'
}

# Returns 0 if $1 > $2
_ver_gt() {
    [[ "$1" != "$2" ]] && _ver_ge "$1" "$2"
}

# Parse 'pkg', 'pkg@ver', or 'pkg>=ver' -> prints "name|op|ver"
_parse_spec() {
    local spec="$1"
    if [[ "$spec" == *@* ]]; then
        echo "${spec%%@*}|@|${spec#*@}"
    elif [[ "$spec" == *">="* ]]; then
        echo "${spec%%>=*}|>=|${spec#*>=}"
    else
        echo "${spec}||"
    fi
}

# Fast single-pass awk extractor for large YAML repos:
# Extracts 'pkg:' AND all 'pkg@*:' blocks under 'packages:' in ~23ms.
_fast_slice_family() {
    local cfile="$1"
    local pkg="$2"
    local out="$3"
    awk -v k="$pkg" '
    BEGIN {
        in_pkgs=0; cap=0; any=0
        k_plain = "  " k ":"
        k_quot  = "  \"" k "\":"
        k_at    = "  " k "@"
        k_qat   = "  \"" k "@"
        len_at  = length(k_at)
        len_qat = length(k_qat)
    }
    /^packages:[[:space:]]*$/ { in_pkgs=1; next }
    in_pkgs && /^[^[:space:]#]/ { in_pkgs=0; cap=0 }
    in_pkgs && /^  [^[:space:]#]/ {
        cap=0
        if ($0 == k_plain || $0 == k_quot || substr($0, 1, len_at) == k_at || substr($0, 1, len_qat) == k_qat) {
            if (!any) { print "packages:"; any=1 }
            cap=1
            print
            next
        }
    }
    cap && ($0 ~ /^    / || $0 ~ /^[[:space:]]*$/) { print }
    END { exit (any ? 0 : 1) }
    ' "$cfile" > "$out"
}

# Order-independent multi-version recipe resolver across config.yml and ALL connected repos.
# - Local packages in config.yml take priority if they satisfy the version constraint.
# - Across connected repos, repo order does not matter: picks the HIGHEST matching version.
# Prints: "<file_or_snippet>|<yq_prefix>|<matched_key>|<resolved_version>|<display_source>"
_resolve_recipe() {
    local spec="$1"
    local pkg_name op req_ver
    IFS='|' read -r pkg_name op req_ver <<< "$(_parse_spec "$spec")"

    local files_to_check=("${CFG}|.packages|1")
    local repos=()
    mapfile -t repos <<< "$(yq -r '.system.repos // [] | .[]' "$CFG")"
    for repo in "${repos[@]}"; do
        [[ -z "$repo" ]] && continue
        local r_file candidate
        r_file=$(r="$repo" yq -r '.repos[strenv(r)].file // ""' "$CFG")
        if [[ -n "$r_file" && -f "${REPO_DIR}/${repo}/${r_file}" ]]; then
            files_to_check+=("${REPO_DIR}/${repo}/${r_file}|.packages|0")
            grep -q '^packages:' "${REPO_DIR}/${repo}/${r_file}" 2>/dev/null || files_to_check+=("${REPO_DIR}/${repo}/${r_file}||0")
        fi
        for candidate in "${REPO_DIR}/${repo}"/*.yml "${REPO_DIR}/${repo}"/*.yaml; do
            [[ -f "$candidate" ]] || continue
            [[ -n "$r_file" && "$candidate" == "${REPO_DIR}/${repo}/${r_file}" ]] && continue
            files_to_check+=("${candidate}|.packages|0")
            grep -q '^packages:' "$candidate" 2>/dev/null || files_to_check+=("${candidate}||0")
        done
    done

    local best_file="" best_prefix="" best_key="" best_ver="" best_display=""
    local best_snippet="${BUILD_DIR}/.${pkg_name}.recipe.yml"
    local cand_snippet="${BUILD_DIR}/.${pkg_name}.cand.yml"

    local entry cfile cprefix is_local
    for entry in "${files_to_check[@]}"; do
        IFS='|' read -r cfile cprefix is_local <<< "$entry"
        local query_file="$cfile"
        local used_slice=0

        if [[ "$cprefix" == ".packages" ]] && [[ $(wc -c < "$cfile") -gt 65536 ]]; then
            if ! _fast_slice_family "$cfile" "$pkg_name" "$cand_snippet"; then
                rm -f "$cand_snippet"
                continue
            fi
            query_file="$cand_snippet"
            used_slice=1
        fi

        # Enumerate all matching keys (exact 'pkg' or 'pkg@*') and their versions
        local matches=() line
        if [[ -n "$cprefix" ]]; then
            mapfile -t matches <<< "$(p="$pkg_name" yq -r "${cprefix} // {} | to_entries | .[] | select(.key == strenv(p) or (.key | split(\"@\")[0] == strenv(p))) | .key + \"|\" + (.value.version // \"0.0\")" "$query_file" 2>/dev/null || true)"
        else
            mapfile -t matches <<< "$(p="$pkg_name" yq -r 'to_entries | .[] | select(.key == strenv(p) or (.key | split("@")[0] == strenv(p))) | .key + "|" + (.value.version // "0.0")' "$query_file" 2>/dev/null || true)"
        fi

        local found_in_local=0
        for line in "${matches[@]}"; do
            [[ -z "$line" ]] && continue
            local mkey="${line%%|*}"
            local mver="${line#*|}"
            if [[ "$mver" == "0.0" && "$mkey" == *@* ]]; then
                mver="${mkey#*@}"
            fi

            # Filter by version constraint
            if [[ "$op" == "@" && "$mver" != "$req_ver" ]]; then
                continue
            elif [[ "$op" == ">=" ]] && ! _ver_ge "$mver" "$req_ver"; then
                continue
            fi

            # First match in local config.yml wins as explicit override
            if [[ "$is_local" == "1" ]]; then
                best_file="$cfile"
                best_prefix="$cprefix"
                best_key="$mkey"
                best_ver="$mver"
                best_display="$cfile"
                found_in_local=1
                break
            fi

            # Across repos: pick the highest matching version (order-independent!)
            if [[ -z "$best_ver" ]] || _ver_gt "$mver" "$best_ver"; then
                if [[ "$used_slice" == "1" ]]; then
                    cp -f "$cand_snippet" "$best_snippet"
                    best_file="$best_snippet"
                else
                    best_file="$cfile"
                fi
                best_prefix="$cprefix"
                best_key="$mkey"
                best_ver="$mver"
                best_display="$cfile"
            fi
        done

        rm -f "$cand_snippet"
        [[ "$found_in_local" == "1" ]] && break
    done

    if [[ -n "$best_key" ]]; then
        echo "${best_file}|${best_prefix}|${best_key}|${best_ver}|${best_display}"
        return 0
    fi
    # Fallback for legacy Debian Provides epoch mismatches (e.g. libgcc1>=1:4.0 -> libgcc-s1)
    if [[ "$op" == ">=" ]]; then
        _resolve_recipe "$pkg_name"
        return $?
    fi
    return 1
}

_normalize_stage_usrmerge() {
    local stage="$1"
    local pair src dst
    for pair in "bin:usr/bin" "sbin:usr/bin" "lib:usr/lib" "lib64:usr/lib" "usr/sbin:usr/bin" "usr/lib64:usr/lib"; do
        src="${stage}/${pair%%:*}"
        dst="${stage}/${pair#*:}"
        if [[ -d "$src" && ! -L "$src" ]]; then
            mkdir -p "$dst"
            cp -a "${src}/." "$dst/"
            rm -rf "$src"
        fi
    done
}

# Check if a relative file path is owned by any installed package other than $1
_is_shared_file() {
    local exclude_pkg="$1"
    local rel_path="$2"
    local mf pkg
    for mf in "${STATE_DIR}"/*.files; do
        [[ -f "$mf" ]] || continue
        pkg="${mf##*/}"
        pkg="${pkg%.files}"
        [[ "$pkg" == "$exclude_pkg" ]] && continue
        if grep -Fxq "$rel_path" "$mf" 2>/dev/null; then
            return 0
        fi
    done
    return 1
}

_cleanup_obsolete_files() {
    local pkg="$1"
    local old_manifest="$2"
    local new_manifest="$3"
    [[ -f "$old_manifest" ]] || return 0

    local stale
    stale=$(comm -23 "$old_manifest" "$new_manifest" 2>/dev/null || true)
    [[ -z "$stale" ]] && return 0

    local rel full
    while IFS= read -r rel; do
        [[ -z "$rel" ]] && continue
        if _is_shared_file "$pkg" "$rel"; then
            continue
        fi
        full="${ROOT_DIR}/${rel}"
        if [[ -f "$full" || -L "$full" ]]; then
            rm -f "$full"
        fi
    done <<< "$stale"
}

_deploy_stage() {
    local pkg="$1"
    local version="$2"
    local stage="$3"
    local sha="${4:-}"
    local commit="${5:-}"
    local deps_csv="${6:-}"
    local manifest="${STATE_DIR}/${pkg}.files"
    local new_manifest="${STATE_DIR}/${pkg}.files.new"
    local meta="${STATE_DIR}/${pkg}.meta"
    local target="${ROOT_DIR:-/}"

    _normalize_stage_usrmerge "$stage"

    (
        cd "$stage"
        find . \( -type f -o -type l \) | sed 's|^\./||' | LC_ALL=C sort
    ) > "$new_manifest"

    if [[ -f "$manifest" ]]; then
        _cleanup_obsolete_files "$pkg" "$manifest" "$new_manifest"
    fi
    mv -f "$new_manifest" "$manifest"

    local file_count
    file_count=$(wc -l < "$manifest")

    if [[ "$file_count" -eq 0 ]]; then
        echo "  [WARN] Package '$pkg' installed 0 files into \$DESTDIR!"
    else
        if tar --version 2>&1 | grep -q "GNU tar"; then
            (cd "$stage" && tar -cf - .) | (cd "$target" && tar -xf - --no-overwrite-dir)
        else
            (cd "$stage" && tar -cf - .) | (cd "$target" && tar -xf -)
        fi
        if grep -q '\.so' "$manifest" 2>/dev/null; then
            NEED_LDCONFIG=1
        fi
    fi

    cat > "$meta" <<EOF
name=${pkg}
version=${version}
files=${file_count}
sha256=${sha}
commit=${commit}
deps=${deps_csv}
installed_at=$(date '+%Y-%m-%dT%H:%M:%S%z')
EOF
}

_install_pkg() {
    local spec="$1"
    local is_dep="${2:-0}"
    local target_pkg spec_op req_ver
    IFS='|' read -r target_pkg spec_op req_ver <<< "$(_parse_spec "$spec")"

    DESIRED_PKGS["$target_pkg"]=1

    if [[ -n "${VISITED_PKGS[$target_pkg]:-}" ]]; then
        # If a later dependency demands a higher >= version than what was just visited, allow upgrade
        if [[ "$spec_op" == ">=" && -f "${STATE_DIR}/${target_pkg}.meta" ]]; then
            local cur_v
            cur_v=$(grep '^version=' "${STATE_DIR}/${target_pkg}.meta" | cut -d= -f2- || true)
            _ver_ge "$cur_v" "$req_ver" && return 0
        else
            return 0
        fi
    fi

    if [[ -n "${RESOLVING[$target_pkg]:-}" ]]; then
        echo "  -> Skipping circular dependency '$target_pkg' (already resolving)"
        return 0
    fi
    RESOLVING["$target_pkg"]=1

    local has_lock_entry="false"
    local locked_ver="" locked_sha="" locked_commit="" locked_src_type="" locked_src_url=""
    if [[ "$USE_LOCK" == "1" && -f "$LOCK_FILE" ]]; then
        has_lock_entry=$(p="$target_pkg" yq -r '.packages | has(strenv(p))' "$LOCK_FILE" 2>/dev/null || echo false)
        if [[ "$has_lock_entry" == "true" ]]; then
            locked_ver=$(p="$target_pkg" yq -r '.packages[strenv(p)].version // ""' "$LOCK_FILE")
            locked_sha=$(p="$target_pkg" yq -r '.packages[strenv(p)].sha256 // ""' "$LOCK_FILE")
            locked_commit=$(p="$target_pkg" yq -r '.packages[strenv(p)].commit // ""' "$LOCK_FILE")
            locked_src_type=$(p="$target_pkg" yq -r '.packages[strenv(p)].source[0] // ""' "$LOCK_FILE")
            locked_src_url=$(p="$target_pkg" yq -r '.packages[strenv(p)].source[1] // ""' "$LOCK_FILE")

            if [[ "$LOCKED" == "1" && "$spec_op" == "@" && "$req_ver" != "$locked_ver" ]]; then
                echo "Error: --locked mode: '$spec' requests version '$req_ver', but noty.lock.yml pins '$locked_ver'."
                exit 1
            fi
            if [[ "$spec_op" == ">=" ]] && ! _ver_ge "$locked_ver" "$req_ver"; then
                if [[ "$LOCKED" == "1" ]]; then
                    echo "Error: --locked mode: '$spec' requires >=$req_ver, but noty.lock.yml pins '$locked_ver'."
                    exit 1
                fi
                # Allow upgrading past lockfile when a new package demands a newer version
                has_lock_entry="false"
                locked_ver="" locked_sha="" locked_commit=""
            elif [[ -z "$spec_op" && -n "$locked_ver" ]]; then
                spec="${target_pkg}@${locked_ver}"
            fi

            # Fast path: if already installed at exact locked version, walk deps from lockfile without scanning 20MB repos!
            if [[ ( "$FORCE" == "0" || "$is_dep" == "1" ) && -f "${STATE_DIR}/${target_pkg}.meta" ]]; then
                local cur_ver cur_sha cur_commit
                cur_ver=$(grep '^version=' "${STATE_DIR}/${target_pkg}.meta" | cut -d= -f2- || true)
                cur_sha=$(grep '^sha256=' "${STATE_DIR}/${target_pkg}.meta" | cut -d= -f2- || true)
                cur_commit=$(grep '^commit=' "${STATE_DIR}/${target_pkg}.meta" | cut -d= -f2- || true)
                if [[ "$cur_ver" == "$locked_ver" ]] \
                    && [[ -z "$locked_sha" || -z "$cur_sha" || "$cur_sha" == "$locked_sha" ]] \
                    && [[ -z "$locked_commit" || -z "$cur_commit" || "$cur_commit" == "$locked_commit" ]]; then
                    local lock_deps=() ldeps_csv="" ld
                    mapfile -t lock_deps <<< "$(p="$target_pkg" yq -r '.packages[strenv(p)].deps // [] | .[]' "$LOCK_FILE")"
                    for ld in "${lock_deps[@]}"; do
                        [[ -z "$ld" ]] && continue
                        [[ -n "${IGNORE_DEPS[$ld]:-}" ]] && continue
                        ldeps_csv="${ldeps_csv:+${ldeps_csv},}${ld}"
                        DESIRED_PKGS["$ld"]=1
                        if [[ -z "${VISITED_PKGS[$ld]:-}" && -z "${RESOLVING[$ld]:-}" ]]; then
                            _install_pkg "$ld" 1
                        fi
                    done
                    _record_lock_pkg "$target_pkg" "$locked_ver" "$locked_src_type" "$locked_src_url" "${cur_sha:-$locked_sha}" "${cur_commit:-$locked_commit}" "$ldeps_csv"
                    VISITED_PKGS["$target_pkg"]=1
                    unset 'RESOLVING[$target_pkg]'
                    return 0
                fi
            fi
        elif [[ "$LOCKED" == "1" ]]; then
            echo "Error: --locked mode: package '$target_pkg' is missing from '$LOCK_FILE'. Run 'noty update' first."
            exit 1
        fi
    fi

    local resolved target_repo_file yq_prefix matched_key pkg_ver display_repo_file
    if ! resolved=$(_resolve_recipe "$spec"); then
        if [[ "$LOCKED" == "0" && -n "$locked_ver" && -z "$req_ver" ]] && resolved=$(_resolve_recipe "$target_pkg"); then
            has_lock_entry="false"
            locked_ver="" locked_sha="" locked_commit=""
        else
            echo "Error: recipe for '$spec' not found in config or synced repos."
            exit 1
        fi
    fi
    IFS='|' read -r target_repo_file yq_prefix matched_key pkg_ver display_repo_file <<< "$resolved"
    local recipe_expr="${yq_prefix}[strenv(k)]"

    local installed_ver="" installed_sha="" installed_commit=""
    if [[ -f "${STATE_DIR}/${target_pkg}.meta" ]]; then
        installed_ver=$(grep '^version=' "${STATE_DIR}/${target_pkg}.meta" | cut -d= -f2- || true)
        installed_sha=$(grep '^sha256=' "${STATE_DIR}/${target_pkg}.meta" | cut -d= -f2- || true)
        installed_commit=$(grep '^commit=' "${STATE_DIR}/${target_pkg}.meta" | cut -d= -f2- || true)
    fi

    local pkg_deps=()
    local deps_csv=""
    mapfile -t pkg_deps <<< "$(k="$matched_key" yq -r "${recipe_expr}.deps // [] | .[]" "$target_repo_file")"
    for dep in "${pkg_deps[@]}"; do
        [[ -z "$dep" ]] && continue
        local dep_name dep_op dep_ver
        IFS='|' read -r dep_name dep_op dep_ver <<< "$(_parse_spec "$dep")"
        if [[ -n "${IGNORE_DEPS[$dep_name]:-}" ]]; then
            continue
        fi
        deps_csv="${deps_csv:+${deps_csv},}${dep_name}"
        DESIRED_PKGS["$dep_name"]=1
        if [[ ! -f "${STATE_DIR}/${dep_name}.meta" ]]; then
            echo "  -> Resolving dependency: $dep"
            _install_pkg "$dep" 1
        elif [[ -z "${RESOLVING[$dep_name]:-}" ]]; then
            _install_pkg "$dep" 1
        fi
    done

    local src_type src_url
    src_type=$(k="$matched_key" yq -r "${recipe_expr}.source[0] // \"none\"" "$target_repo_file")
    src_url=$(k="$matched_key" yq -r "${recipe_expr}.source[1] // \"\"" "$target_repo_file")
    if [[ "$has_lock_entry" == "true" && -n "$locked_src_type" && -n "$locked_src_url" ]]; then
        src_type="$locked_src_type"
        src_url="$locked_src_url"
    fi

    local up_to_date=0
    if [[ ( "$FORCE" == "0" || "$is_dep" == "1" ) && -n "$installed_ver" && "$installed_ver" == "$pkg_ver" ]]; then
        up_to_date=1
        if [[ "$has_lock_entry" == "true" && -n "$locked_sha" && -n "$installed_sha" && "$installed_sha" != "$locked_sha" ]]; then
            up_to_date=0
        fi
        if [[ "$has_lock_entry" == "true" && -n "$locked_commit" && -n "$installed_commit" && "$installed_commit" != "$locked_commit" ]]; then
            up_to_date=0
        fi
    fi

    if [[ "$up_to_date" == "1" ]]; then
        local rec_sha="${installed_sha:-$locked_sha}"
        local rec_commit="${installed_commit:-$locked_commit}"
        if [[ -z "$rec_sha" ]]; then
            local htype hval
            htype=$(k="$matched_key" yq -r "${recipe_expr}.hash[0] // \"none\"" "$target_repo_file")
            hval=$(k="$matched_key" yq -r "${recipe_expr}.hash[1] // \"\"" "$target_repo_file")
            [[ "$htype" == "sha256" || "$htype" == "sha256sum" ]] && rec_sha="$hval"
        fi
        # Backfill deps in .meta if upgrading from older noty state
        if ! grep -q '^deps=' "${STATE_DIR}/${target_pkg}.meta" 2>/dev/null; then
            echo "deps=${deps_csv}" >> "${STATE_DIR}/${target_pkg}.meta"
        fi
        _record_lock_pkg "$target_pkg" "$pkg_ver" "$src_type" "$src_url" "$rec_sha" "$rec_commit" "$deps_csv"
        rm -f "${BUILD_DIR}/.${target_pkg}.recipe.yml"
        VISITED_PKGS["$target_pkg"]=1
        unset 'RESOLVING[$target_pkg]'
        return 0
    fi

    if [[ -n "$installed_ver" && "$installed_ver" != "$pkg_ver" ]]; then
        echo ">>> Switching '${target_pkg}': ${installed_ver} -> ${pkg_ver} (from '${display_repo_file}')"
    else
        echo ">>> Installing '${target_pkg}' (${pkg_ver}) from '${display_repo_file}'"
    fi

    local pkg_build="${BUILD_DIR}/${target_pkg}"
    local pkg_stage="${STAGE_DIR}/${target_pkg}"
    rm -rf "$pkg_build" "$pkg_stage"
    mkdir -p "$pkg_build" "$pkg_stage"

    local final_sha="" final_commit=""

    case "$src_type" in
        git)
            command -v git >/dev/null 2>&1 || { echo "Error: 'git' is required for '$target_pkg'."; exit 1; }
            local commit_type commit_hash branch clone_dir
            commit_type=$(k="$matched_key" yq -r "${recipe_expr}.commit[0] // \"\"" "$target_repo_file")
            commit_hash=$(k="$matched_key" yq -r "${recipe_expr}.commit[1] // \"\"" "$target_repo_file")
            branch=$(k="$matched_key" yq -r "${recipe_expr}.branch // \"master\"" "$target_repo_file")
            clone_dir="${pkg_build}/${target_pkg}"

            if [[ "$has_lock_entry" == "true" && -n "$locked_commit" ]]; then
                commit_type="sha1"
                commit_hash="$locked_commit"
            fi

            git clone --single-branch --branch "$branch" "$src_url" "$clone_dir"
            if [[ "$commit_type" == "sha1" && -n "$commit_hash" ]]; then
                git -C "$clone_dir" checkout "$commit_hash"
            fi
            final_commit=$(git -C "$clone_dir" rev-parse HEAD)
            ;;
        url|deb)
            local hash_type hash_val hash_file dl_file actual_hash expected_sha=""
            hash_type=$(k="$matched_key" yq -r "${recipe_expr}.hash[0] // \"none\"" "$target_repo_file")
            hash_val=$(k="$matched_key" yq -r "${recipe_expr}.hash[1] // \"\"" "$target_repo_file")
            hash_file=$(k="$matched_key" yq -r "${recipe_expr}.hash[2] // \"\"" "$target_repo_file")

            if [[ "$has_lock_entry" == "true" && -n "$locked_sha" ]]; then
                hash_type="sha256"
                hash_val="$locked_sha"
            fi
            [[ "$hash_type" == "sha256" || "$hash_type" == "sha256sum" ]] && expected_sha="$hash_val"

            dl_file="${hash_file:-$(basename "$src_url")}"
            _fetch_cached "$src_url" "$dl_file" "${pkg_build}/${dl_file}" "$expected_sha"

            if command -v sha256sum >/dev/null 2>&1; then
                final_sha=$(sha256sum "${pkg_build}/${dl_file}" | awk '{print $1}')
            fi

            if [[ "$hash_type" == "sha256" || "$hash_type" == "sha256sum" ]]; then
                if [[ "$final_sha" != "$hash_val" ]]; then
                    echo "Error: sha256 mismatch for '$dl_file': got $final_sha, expected $hash_val"
                    exit 1
                fi
            elif [[ "$hash_type" == "sha1" || "$hash_type" == "sha1sum" ]]; then
                actual_hash=$(sha1sum "${pkg_build}/${dl_file}" | awk '{print $1}')
                if [[ "$actual_hash" != "$hash_val" ]]; then
                    echo "Error: sha1 mismatch for '$dl_file': got $actual_hash, expected $hash_val"
                    exit 1
                fi
            fi

            if [[ "$src_type" == "deb" ]]; then
                command -v ar >/dev/null 2>&1 || { echo "Error: 'ar' is required to unpack .deb packages."; exit 1; }
                echo "  -> Unpacking .deb into staging..."
                (
                    cd "$pkg_build"
                    ar x "$dl_file"
                    local data_tar=""
                    for f in data.tar.xz data.tar.zst data.tar.gz data.tar.bz2 data.tar; do
                        if [[ -f "$f" ]]; then
                            data_tar="$f"
                            break
                        fi
                    done
                    if [[ -z "$data_tar" ]]; then
                        echo "Error: no data.tar.* found inside '$dl_file'."
                        exit 1
                    fi
                    case "$data_tar" in
                        *.zst) zstd -dc "$data_tar" | tar -xf - -C "$pkg_stage" ;;
                        *.xz)  xz -dc "$data_tar" | tar -xf - -C "$pkg_stage" ;;
                        *.gz)  gzip -dc "$data_tar" | tar -xf - -C "$pkg_stage" ;;
                        *.bz2) bzip2 -dc "$data_tar" | tar -xf - -C "$pkg_stage" ;;
                        *)     tar -xf "$data_tar" -C "$pkg_stage" ;;
                    esac
                )
            fi
            ;;
        local)
            local resolved_src="$src_url"
            if [[ "$resolved_src" != /* ]]; then
                resolved_src="$(cd "$(dirname "$display_repo_file")" && pwd)/${resolved_src}"
            fi
            echo "  -> Copying local source: $resolved_src"
            cp -a "$resolved_src" "$pkg_build/"
            if [[ -f "$resolved_src" ]] && command -v sha256sum >/dev/null 2>&1; then
                final_sha=$(sha256sum "$resolved_src" | awk '{print $1}')
                if [[ "$LOCKED" == "1" && -n "$locked_sha" && "$final_sha" != "$locked_sha" ]]; then
                    echo "Error: --locked mode: local file '$resolved_src' sha256 mismatch ($final_sha != $locked_sha)."
                    exit 1
                fi
            fi
            ;;
        none|"")
            echo "  -> Meta/virtual package (no external source)"
            ;;
        *)
            echo "Error: unknown source type '$src_type' for '$target_pkg'."
            exit 1
            ;;
    esac

    local build_script="${pkg_build}/.build_steps.sh"
    {
        echo "#!/usr/bin/env bash"
        echo "set -euo pipefail"
        echo "cd \"$pkg_build\""
        echo "export PKG=\"$target_pkg\""
        echo "export PKGVER=\"$pkg_ver\""
        echo "export ROOT=\"$ROOT_DIR\""
        echo "export DESTDIR=\"$pkg_stage\""
        echo "export NPROC=\"$(nproc 2>/dev/null || echo 1)\""

        for stage in prepare build install; do
            local cmds
            cmds=$(k="$matched_key" stg="$stage" yq -r "${recipe_expr}[strenv(stg)] // [] | .[]" "$target_repo_file")
            if [[ -n "$cmds" ]]; then
                echo "echo '  -> Stage: $stage'"
                printf '%s\n' "$cmds"
            fi
        done
    } > "$build_script"

    if ! bash "$build_script"; then
        echo "Error: build/install failed for '$target_pkg'."
        exit 1
    fi

    _deploy_stage "$target_pkg" "$pkg_ver" "$pkg_stage" "$final_sha" "$final_commit" "$deps_csv"
    _record_lock_pkg "$target_pkg" "$pkg_ver" "$src_type" "$src_url" "$final_sha" "$final_commit" "$deps_csv"

    rm -rf "$pkg_stage" "$pkg_build" "${BUILD_DIR}/.${target_pkg}.recipe.yml"
    VISITED_PKGS["$target_pkg"]=1
    unset 'RESOLVING[$target_pkg]'
    echo ">>> '${target_pkg}' (${pkg_ver}) installed successfully."
}

_remove_pkg() {
    local target_pkg="$1"
    local skip_rdeps="${2:-0}"
    local manifest="${STATE_DIR}/${target_pkg}.files"
    local meta="${STATE_DIR}/${target_pkg}.meta"

    if [[ ! -f "$meta" ]]; then
        echo "Error: package '$target_pkg' is not installed."
        exit 1
    fi

    # Check reverse dependencies unless --force or called from declarative prune
    if [[ "$skip_rdeps" == "0" && "$FORCE" == "0" ]]; then
        local rdeps=() m other_name other_deps
        for m in "${STATE_DIR}"/*.meta; do
            [[ -f "$m" ]] || continue
            other_name=$(grep '^name=' "$m" | cut -d= -f2-)
            [[ "$other_name" == "$target_pkg" ]] && continue
            other_deps=$(grep '^deps=' "$m" | cut -d= -f2- || true)
            if [[ ",${other_deps}," == *",${target_pkg},"* ]]; then
                rdeps+=("$other_name")
            fi
        done
        if [[ "${#rdeps[@]}" -gt 0 ]]; then
            echo "Error: cannot remove '${target_pkg}' — required by: ${rdeps[*]} (use --force to override)"
            exit 1
        fi
    fi

    echo ">>> Removing '$target_pkg'..."
    if [[ -f "$manifest" ]]; then
        if grep -q '\.so' "$manifest" 2>/dev/null; then
            NEED_LDCONFIG=1
        fi
        local rel full dir
        while IFS= read -r rel; do
            [[ -z "$rel" ]] && continue
            if _is_shared_file "$target_pkg" "$rel"; then
                continue
            fi
            full="${ROOT_DIR}/${rel}"
            if [[ -f "$full" || -L "$full" ]]; then
                rm -f "$full"
            fi
        done < "$manifest"

        while IFS= read -r rel; do
            [[ -z "$rel" ]] && continue
            dir="$(dirname "${ROOT_DIR}/${rel}")"
            while [[ "$dir" != "${ROOT_DIR}" && "$dir" != "/" && "$dir" != "${ROOT_DIR}/usr" && "$dir" != "${ROOT_DIR}/usr/bin" && "$dir" != "${ROOT_DIR}/usr/lib" && "$dir" != "${ROOT_DIR}/etc" && "$dir" != "${ROOT_DIR}/boot" ]]; do
                rmdir "$dir" 2>/dev/null || break
                dir="$(dirname "$dir")"
            done
        done < "$manifest"
    fi

    rm -f "$manifest" "$meta"
    echo ">>> '$target_pkg' removed."
}

_prune_unlisted() {
    local pruned=0
    local meta pkg_name
    for meta in "${STATE_DIR}"/*.meta; do
        [[ -f "$meta" ]] || continue
        pkg_name=$(grep '^name=' "$meta" | cut -d= -f2-)
        if [[ -z "${DESIRED_PKGS[$pkg_name]:-}" ]]; then
            echo ">>> Pruning unlisted package: $pkg_name"
            _remove_pkg "$pkg_name" 1
            pruned=$((pruned + 1))
        fi
    done
    if [[ "$pruned" -gt 0 ]]; then
        echo ">>> Pruned $pruned unlisted package(s)."
    fi
}

_list_pkgs() {
    local found=0
    for meta in "${STATE_DIR}"/*.meta; do
        [[ -f "$meta" ]] || continue
        found=1
        local name version files
        name=$(grep '^name=' "$meta" | cut -d= -f2-)
        version=$(grep '^version=' "$meta" | cut -d= -f2-)
        files=$(grep '^files=' "$meta" | cut -d= -f2-)
        printf "%-22s %-20s (%s files)\n" "$name" "$version" "$files"
    done
    if [[ "$found" == "0" ]]; then
        echo "(no packages installed)"
    fi
}

_info_pkg() {
    local target_pkg="$1"
    local meta="${STATE_DIR}/${target_pkg}.meta"
    local manifest="${STATE_DIR}/${target_pkg}.files"

    if [[ ! -f "$meta" ]]; then
        echo "Error: package '$target_pkg' is not installed."
        exit 1
    fi
    cat "$meta"
    echo "--- files ---"
    cat "$manifest"
}

_list_generations() {
    local cur=""
    [[ -L "${GEN_DIR}/current" ]] && cur=$(readlink "${GEN_DIR}/current")
    local found=0 g base ts cnt mark
    for g in "${GEN_DIR}"/gen-*.lock.yml; do
        [[ -f "$g" ]] || continue
        found=1
        base="$(basename "$g")"
        ts=$(yq -r '.generated_at // "unknown"' "$g")
        cnt=$(yq -r '.packages // {} | length' "$g")
        mark=""
        [[ "$base" == "$cur" ]] && mark=" <- current"
        printf "%-10s %-26s (%s packages)%s\n" "${base%.lock.yml}" "$ts" "$cnt" "$mark"
    done
    if [[ "$found" == "0" ]]; then
        echo "(no generations saved yet — run 'noty apply' or 'noty update')"
    fi
}

_rollback_generation() {
    local target="${1:-}"
    local cur=""
    [[ -L "${GEN_DIR}/current" ]] && cur=$(readlink "${GEN_DIR}/current")

    local gens=() g
    for g in "${GEN_DIR}"/gen-*.lock.yml; do
        [[ -f "$g" ]] && gens+=("$(basename "$g")")
    done
    if [[ "${#gens[@]}" -eq 0 ]]; then
        echo "Error: no saved generations found in '$GEN_DIR'."
        exit 1
    fi

    local chosen=""
    if [[ -z "$target" ]]; then
        local prev=""
        for g in "${gens[@]}"; do
            if [[ "$g" == "$cur" ]]; then
                chosen="$prev"
                break
            fi
            prev="$g"
        done
        if [[ -z "$chosen" ]]; then
            echo "Error: no previous generation to rollback to (current: ${cur%.lock.yml})."
            exit 1
        fi
    else
        local num="${target#gen-}"
        num=$((10#$num))
        chosen=$(printf "gen-%04d.lock.yml" "$num")
        if [[ ! -f "${GEN_DIR}/${chosen}" ]]; then
            echo "Error: generation '${chosen%.lock.yml}' not found."
            exit 1
        fi
    fi

    echo ">>> Rolling back to ${chosen%.lock.yml}..."
    cp -f "${GEN_DIR}/${chosen}" "$LOCK_FILE"
    ln -sfn "$chosen" "${GEN_DIR}/current"

    USE_LOCK=1
    LOCKED=1
    DESIRED_PKGS=()
    VISITED_PKGS=()
    RESOLVING=()

    local sys_repos=()
    mapfile -t sys_repos <<< "$(yq -r '.repos // {} | keys | .[]' "$LOCK_FILE")"
    for repo in "${sys_repos[@]}"; do
        [[ -z "$repo" ]] && continue
        _sync_repo "$repo"
    done

    local lock_pkgs=()
    mapfile -t lock_pkgs <<< "$(yq -r '.packages // {} | keys | .[]' "$LOCK_FILE")"
    for pkg in "${lock_pkgs[@]}"; do
        [[ -z "$pkg" ]] && continue
        local ver
        ver=$(p="$pkg" yq -r '.packages[strenv(p)].version // ""' "$LOCK_FILE")
        _install_pkg "${pkg}@${ver}"
    done

    _prune_unlisted
    _run_ldconfig
    echo ">>> Rollback to ${chosen%.lock.yml} complete."
}

_ensure_group() {
    local grp="$1"
    local etc_group="${ROOT_DIR}/etc/group"
    grep -q "^${grp}:" "$etc_group" 2>/dev/null && return 0

    if [[ -z "$ROOT_DIR" ]] && command -v groupadd >/dev/null 2>&1; then
        groupadd "$grp"
    elif [[ -z "$ROOT_DIR" ]] && command -v addgroup >/dev/null 2>&1; then
        addgroup "$grp"
    else
        local max_gid
        max_gid=$(awk -F: '$3 >= 100 && $3 < 65000 && $3 > m { m = $3 } END { print (m ? m : 999) }' "$etc_group" 2>/dev/null || echo 999)
        echo "${grp}:x:$((max_gid + 1)):" >> "$etc_group"
    fi
}

_ensure_user() {
    local usr="$1"
    local etc_passwd="${ROOT_DIR}/etc/passwd"
    if grep -q "^${usr}:" "$etc_passwd" 2>/dev/null; then
        return 0
    fi

    if [[ -z "$ROOT_DIR" ]] && command -v useradd >/dev/null 2>&1; then
        useradd -m -d "/home/$usr" -s "/usr/bin/bash" "$usr"
    elif [[ -z "$ROOT_DIR" ]] && command -v adduser >/dev/null 2>&1; then
        adduser -D -h "/home/$usr" -s "/usr/bin/bash" "$usr"
    else
        local max_uid
        max_uid=$(awk -F: '$3 >= 1000 && $3 < 65000 && $3 > m { m = $3 } END { print (m ? m : 999) }' "$etc_passwd" 2>/dev/null || echo 999)
        local uid=$((max_uid + 1))
        _ensure_group "$usr"
        local gid
        gid=$(awk -F: -v g="$usr" '$1 == g { print $3; exit }' "${ROOT_DIR}/etc/group")
        echo "${usr}:x:${uid}:${gid}:${usr}:/home/${usr}:/usr/bin/bash" >> "$etc_passwd"
        if [[ -f "${ROOT_DIR}/etc/shadow" ]] && ! grep -q "^${usr}:" "${ROOT_DIR}/etc/shadow" 2>/dev/null; then
            echo "${usr}::0:0:99999:7:::" >> "${ROOT_DIR}/etc/shadow"
        fi
        mkdir -p "${ROOT_DIR}/home/${usr}"
        if [[ -f "${ROOT_DIR}/etc/skel/.xinitrc" && ! -f "${ROOT_DIR}/home/${usr}/.xinitrc" ]]; then
            cp -a "${ROOT_DIR}/etc/skel/.xinitrc" "${ROOT_DIR}/home/${usr}/.xinitrc"
        fi
        [[ -z "$ROOT_DIR" ]] && chown -R "${uid}:${gid}" "/home/${usr}" 2>/dev/null || true
    fi
}

_add_user_to_group() {
    local usr="$1"
    local grp="$2"
    local etc_group="${ROOT_DIR}/etc/group"
    _ensure_group "$grp"

    if [[ -z "$ROOT_DIR" ]] && command -v usermod >/dev/null 2>&1; then
        usermod -aG "$grp" "$usr"
    elif [[ -z "$ROOT_DIR" ]] && command -v addgroup >/dev/null 2>&1; then
        addgroup "$usr" "$grp"
    else
        # Append user to group member list in /etc/group if not already present
        awk -F: -v OFS=: -v g="$grp" -v u="$usr" '
            $1 == g {
                n = split($4, arr, ",")
                found = 0
                for (i = 1; i <= n; i++) if (arr[i] == u) found = 1
                if (!found) $4 = ($4 == "" ? u : $4 "," u)
            }
            { print }
        ' "$etc_group" > "${etc_group}.tmp" && mv -f "${etc_group}.tmp" "$etc_group"
    fi
}

_process_user() {
    local target_user="$1"
    echo ">>> Processing user: $target_user"

    local user_pkgs=() user_grps=()
    mapfile -t user_pkgs <<< "$(usr="$target_user" yq -r '.users[strenv(usr)].packages // [] | .[]' "$CFG")"
    mapfile -t user_grps <<< "$(usr="$target_user" yq -r '.users[strenv(usr)].groups // [] | .[]' "$CFG")"

    for grp in "${user_grps[@]}"; do
        [[ -z "$grp" ]] && continue
        _ensure_group "$grp"
    done
    _ensure_user "$target_user"
    for grp in "${user_grps[@]}"; do
        [[ -z "$grp" ]] && continue
        _add_user_to_group "$target_user" "$grp"
    done

    for pkg in "${user_pkgs[@]}"; do
        [[ -z "$pkg" ]] && continue
        _install_pkg "$pkg"
    done
}

_process_system() {
    local is_update="${1:-0}"

    if [[ "$is_update" == "1" ]]; then
        USE_LOCK=0
        LOCKED=0
        echo ">>> Updating system & regenerating lockfile: $LOCK_FILE"
    else
        if [[ -f "$LOCK_FILE" ]]; then
            USE_LOCK=1
            echo ">>> Using lockfile: $LOCK_FILE"
        elif [[ "$LOCKED" == "1" ]]; then
            echo "Error: --locked mode requested, but '$LOCK_FILE' does not exist."
            exit 1
        else
            USE_LOCK=0
            echo ">>> No lockfile found — resolving and generating: $LOCK_FILE"
        fi
    fi

    local sys_pkgs=() sys_repos=()
    mapfile -t sys_pkgs <<< "$(yq -r '.system.packages // [] | .[]' "$CFG")"
    mapfile -t sys_repos <<< "$(yq -r '.system.repos // [] | .[]' "$CFG")"

    local sys_user sys_hostname
    sys_user=$(yq -r '.system.user // ""' "$CFG")
    sys_hostname=$(yq -r '.system.hostname // .system.host.name // "notylinux"' "$CFG")
    LOCK_ARCH=$(yq -r '.system.arch // .system.host.arch // "x86_64"' "$CFG")

    echo ">>> Configuring system: $sys_hostname ($LOCK_ARCH)"
    mkdir -p "${ROOT_DIR}/etc"
    echo "$sys_hostname" > "${ROOT_DIR}/etc/hostname"
    cat > "${ROOT_DIR}/etc/hosts" <<EOF
127.0.0.1 localhost
127.0.1.1 ${sys_hostname}
::1       localhost
EOF

    for repo in "${sys_repos[@]}"; do
        [[ -z "$repo" ]] && continue
        _sync_repo "$repo"
    done

    for pkg in "${sys_pkgs[@]}"; do
        [[ -z "$pkg" ]] && continue
        _install_pkg "$pkg"
    done

    if [[ -n "$sys_user" && "$sys_user" != "null" ]]; then
        _process_user "$sys_user"
    fi

    if [[ "$PRUNE" == "1" ]]; then
        _prune_unlisted
    fi

    _run_ldconfig
    _write_lock_and_generation

    if [[ -n "$ROOT_DIR" ]]; then
        mkdir -p "${ROOT_DIR}/etc/noty"
        [[ -f "$CFG" && "$CFG" != "${ROOT_DIR}/etc/noty/config.yml" ]] && cp -f "$CFG" "${ROOT_DIR}/etc/noty/config.yml"
        [[ -f "$LOCK_FILE" && "$LOCK_FILE" != "${ROOT_DIR}/etc/noty/noty.lock.yml" ]] && cp -f "$LOCK_FILE" "${ROOT_DIR}/etc/noty/noty.lock.yml"
    fi
}

main() {
    case "$MODE" in
        "init")
            _check_deps 0
            _init_rootfs
            ;;
        "apply")
            _check_deps 1
            _process_system 0
            ;;
        "update")
            _check_deps 1
            _process_system 1
            ;;
        "sync")
            _check_deps 1
            local sys_repos=()
            mapfile -t sys_repos <<< "$(yq -r '.system.repos // [] | .[]' "$CFG")"
            for repo in "${sys_repos[@]}"; do
                [[ -z "$repo" ]] && continue
                _sync_repo "$repo"
            done
            ;;
        "install"|"build")
            _check_deps 1
            local target="${POS_ARGS[0]:-}"
            [[ -z "$target" ]] && { echo "Error: specify package name."; exit 1; }
            _install_pkg "$target"
            _run_ldconfig
            ;;
        "remove")
            _check_deps 0
            local target="${POS_ARGS[0]:-}"
            [[ -z "$target" ]] && { echo "Error: specify package name."; exit 1; }
            _remove_pkg "$target" 0
            _run_ldconfig
            ;;
        "list")
            _check_deps 0
            _list_pkgs
            ;;
        "info")
            _check_deps 0
            local target="${POS_ARGS[0]:-}"
            [[ -z "$target" ]] && { echo "Error: specify package name."; exit 1; }
            _info_pkg "$target"
            ;;
        "generations")
            _check_deps 0
            _list_generations
            ;;
        "rollback")
            _check_deps 1
            _rollback_generation "${POS_ARGS[0]:-}"
            ;;
        *)
            echo "Error: unknown command '$MODE'. Use 'noty help' for usage."
            exit 1
            ;;
    esac
}

main
