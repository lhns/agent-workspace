#!/usr/bin/env bash
# Host side of the launcher: agents/run.sh [--workdir DIR] [options] [harness] [harness args...]. It does what must
# run on the host (.env, workspace path, image pull/build, docker compose); the options, the
# harness menu and shared/.last-harness are agents/launch.sh, run in the base image with the
# arguments untouched. Its result comes back in shared/.launch/<id>. Writes only gitignored paths.
# With a Windows Docker daemon (or AGENTS_PLATFORM=windows) it uses the Windows images, see ADR 26.
set -eu
# A leading --workdir DIR is the workspace (beats the shell and .env). It is resolved against the
# caller's folder, so before the cd below. The arguments stay untouched: the core skips it.
if [ "${1:-}" = --workdir ]; then
    [ $# -ge 2 ] || { echo "--workdir needs a folder" >&2; exit 1; }
    [ -d "$2" ] || { echo "--workdir '$2' does not exist" >&2; exit 1; }
    WORKSPACE_DIR=$(cd "$2" && pwd -P)
    export WORKSPACE_DIR # compose reads it for the mount source
fi
cd "$(dirname "$0")/.."

# .env: created from the example, and refused until the user has edited it.
[ -f .env ] || cp .env.example .env
if cmp -s .env.example .env; then echo "Edit .env first" >&2; exit 1; fi
sed -n 's/^\([A-Z_]*\)=.*/\1/p' .env.example | while read -r k; do
    grep -q "^$k=" .env || echo "Warning: $k is missing in .env (see .env.example)" >&2
done

# Settings: a non-empty shell variable wins over .env, like compose's own interpolation.
envval() { sed -n "s/^$1=//p" .env | tail -n1 | tr -d '\r"'; }
ws=${WORKSPACE_DIR:-$(envval WORKSPACE_DIR)}
if [ -z "$ws" ]; then
    mkdir -p workspace
elif [ ! -d "$ws" ]; then
    echo "WORKSPACE_DIR '$ws' does not exist" >&2; exit 1
fi

# Linux or Windows containers: whatever the daemon runs, unless AGENTS_PLATFORM says otherwise.
# Windows containers use their own images, names and paths (ADR 26); the Linux ones stay as they were.
platform=${AGENTS_PLATFORM:-$(envval AGENTS_PLATFORM)}
[ -n "$platform" ] || platform=$(docker info -f '{{.OSType}}' 2>/dev/null) || platform=
case $platform in windows) ;; *) platform=linux ;; esac
export AGENTS_PLATFORM=$platform

# The workspace is mounted at its host path (the container side guards it, see launch.sh).
if [ "$platform" = windows ]; then
    export AGENTS_IMAGE_SUFFIX=-windows AGENTS_DOCKERFILE=Dockerfile.windows
    export AGENTS_DIR=C:/agent-workspace AGENTS_HOME=C:/Users/ContainerAdministrator
    # Where hermes' state folder is mounted: a profile of the image's hermes root (ADR 27).
    export AGENTS_HERMES_STATE=C:/Users/ContainerAdministrator/AppData/Local/hermes/profiles/agent
    # In Windows form. Only C: can be mounted at its own path; any other drive goes to C:\workspace.
    AGENTS_WORKSPACE_TARGET=$(cygpath -aw "${ws:-workspace}" 2>/dev/null) || AGENTS_WORKSPACE_TARGET=
    case $AGENTS_WORKSPACE_TARGET in [Cc]:\\*) ;; *) AGENTS_WORKSPACE_TARGET='C:\workspace' ;; esac
else
    AGENTS_WORKSPACE_TARGET=$(cd "${ws:-workspace}" && pwd -P)
fi
export AGENTS_WORKSPACE_TARGET
# Git Bash on Windows would hand docker C:/... instead: these variables are container paths, and
# the arguments (/init, /c/x) go to the container untouched.
export MSYS2_ENV_CONV_EXCL="AGENTS_WORKSPACE_TARGET;AGENTS_DIR;AGENTS_HOME;AGENTS_HERMES_STATE${MSYS2_ENV_CONV_EXCL:+;$MSYS2_ENV_CONV_EXCL}"
export MSYS2_ARG_CONV_EXCL='*'

# Prebuilt images come from ghcr.io unless AGENTS_LOCAL_BUILD is non-empty.
local_build=${AGENTS_LOCAL_BUILD:-$(envval AGENTS_LOCAL_BUILD)}
# Prebuilt images are <prefix>-<harness>:<hash>; the base image is <prefix>-base:<hash>.
prefix=${AGENTS_IMAGE_PREFIX:-$(envval AGENTS_IMAGE_PREFIX)}
prefix=${prefix:-ghcr.io/lhns/agent-workspace}

# A rootless engine shows the user's files as 0:0 and root in the container is the user: only uid 0 writes
# the bind mounts, so the agent becomes uid 0 (ADR 30). The derived image does it, like any other uid;
# remap_image says why when it builds it.
rootless=
rootless_root() {
    rootless=1; uid=0; gid=0; uidtag=:uid-0-0
}

# Is this engine rootless? For engines whose info lacks SecurityOptions (Podman) by behaviour: a bind of a folder
# we own shows owner 0 on a rootless engine. One short container run, remembered per engine in shared/ (key:
# DOCKER_HOST and the engine's info, which names its id) so later launches skip it. A failed probe is not
# remembered and counts as "not rootless". The bind is --mount, which fails on a missing source (a remote daemon
# without our folder) where -v would create it as root and read owner 0.
rootless_engine() {
    local f=shared/.rootless-probe key cached owner res
    key="${DOCKER_HOST:-}|$engine_info"
    if [ -z "$engine_info" ]; then # no SecurityOptions (Podman): its context and host name tell engines apart
        key="$key|$(docker context show 2>/dev/null || true)|$(docker info -f '{{.Host.Hostname}}' 2>/dev/null || true)"
    fi
    if cached=$(cat "$f" 2>/dev/null) && [ "${cached#* }" = "$key" ]; then
        [ "${cached%% *}" = rootless ]
        return
    fi
    [ -O shared ] || return 1
    owner=$(docker run --rm --entrypoint stat --mount "type=bind,source=$PWD/shared,target=/probe,readonly" agent-workspace-base -c %u /probe 2>/dev/null) || return 1
    case $owner in
        ''|*[!0-9]*) return 1 ;;
        0) res=rootless ;;
        *) res=normal ;;
    esac
    printf '%s %s\n' "$res" "$key" > "$f" 2>/dev/null || true
    [ "$res" = rootless ]
}

# Linux containers on a Linux host: the container user takes the host's uid so the bind mounts stay writable (ADR 29).
# A non-empty AGENTS_UID=<uid>[:<gid>] is taken literally (1000 = no remap, 0 = root; no look at the engine);
# empty means the host user's on Linux only, unless the engine is rootless (ADR 30).
# A derived image per uid is built on the image below (remap_image); uidtag is its tag, empty = the plain image.
uid=; gid=; uidtag=; probe=; engine_info=
export AGENTS_IMAGE_TAG= # set only on the run calls, so `compose build` keeps building the plain images
if [ "$platform" = linux ]; then
    want=${AGENTS_UID:-$(envval AGENTS_UID)}
    if [ -n "$want" ]; then
        uid=${want%%:*}
        case $want in *:*) gid=${want#*:} ;; *) gid= ;; esac
        if [ -z "$gid" ]; then
            if [ "$uid" = 0 ]; then gid=0
            elif [ "$(uname -s)" = Linux ]; then gid=$(id -g)
            else gid=$uid; fi
        fi
        case $uid$gid in
            *[!0-9]*) echo "AGENTS_UID must be <uid>[:<gid>] with numbers, not '$want'" >&2; exit 1 ;;
        esac
        if [ "$uid" = 1000 ]; then uid=; else uidtag=:uid-$uid-$gid; fi
    elif [ "$(uname -s)" = Linux ]; then
        uid=$(id -u); gid=$(id -g)
        # One info call gives the rootless flag and the engine id (the probe's cache key); Podman's has neither.
        engine_info=$(docker info -f '{{json .SecurityOptions}}|{{.ID}}' 2>/dev/null) || engine_info=
        if [ "$uid" = 0 ]; then
            echo "Warning: the host user is root, so the agents keep uid 1000 and may not write your files (AGENTS_UID=<uid> sets another)." >&2
            uid=
        elif case $engine_info in *name=rootless*) true ;; *) false ;; esac; then
            rootless_root
        else
            probe=1 # Podman has no SecurityOptions, so rootless_engine asks the engine by behaviour
            if [ "$uid" = 1000 ]; then uid=; else uidtag=:uid-$uid-$gid; fi
        fi
    fi
fi

# Without a terminal (CI, pipes) compose can't allocate a tty and fails; -T skips it.
tty=; [ -t 0 ] || tty=-T

# What makes up an image: its Dockerfiles, and on Windows the base's install script. A harness
# image includes the base's files, so it is rebuilt with the base.
image_files() { # base|harness
    if [ "$platform" = windows ]; then
        cat agents/base/Dockerfile.windows agents/base/install.ps1
        [ "$1" = base ] || cat "agents/$1/Dockerfile.windows"
    else
        cat agents/base/Dockerfile
        [ "$1" = base ] || cat "agents/$1/Dockerfile"
    fi
}

# Update an image (base or a harness) only when its Dockerfiles changed since the last time
# (much faster than asking docker). The hash is also the ghcr tag (plus -windows on Windows), so a
# pull gets exactly this checkout's image; an edited Dockerfile misses the registry and builds
# locally. Docker's layer cache keeps a local rebuild short. Usage: ensure_image <base|harness>
ensure_image() {
    local name=$1 suffix="" hashfile new ref image pulled=
    [ "$platform" != windows ] || suffix=-windows
    image=agent-workspace-$name$suffix
    hashfile=agents/$name/.build$suffix.sha256
    new=$(image_files "$name" | sha256sum | cut -d' ' -f1)
    # A matching hash with the image gone (pruned) counts as changed.
    if [ "$new" = "$(cat "$hashfile" 2>/dev/null)" ] && docker image inspect "$image" >/dev/null 2>&1; then
        return
    fi
    ref=$prefix-$name:$new$suffix
    if [ -z "$local_build" ]; then
        echo "Pulling $name image..."
        if docker pull "$ref"; then
            docker tag "$ref" "$image"
            docker rmi "$ref" >/dev/null || true
            pulled=1
        else
            echo "No prebuilt $name image available, building locally."
        fi
    fi
    if [ -z "$pulled" ]; then
        echo "Building $name image..."
        if [ "$name" = base ]; then
            docker compose build base
        else
            # Build on the published (or already local) base so the layers are shared.
            ensure_image base
            docker compose build "$name"
        fi
    fi
    echo "$new" > "$hashfile"
}

# Thin local image on top of agent-workspace-<name> whose agent user has the host's uid:gid; the plain
# image stays 1000 for everyone else. Rebuilt only when the source image changed (it is labelled with
# its id). A rebuilt base also gives the existing cache volume the new owner (skipped when it already has it). No-op without a remap.
# Usage: remap_image <base|harness>
remap_image() {
    [ -n "$uidtag" ] || return 0
    local src=agent-workspace-$1 label=agent-workspace.uid-source id cur
    id=$(docker image inspect -f '{{.Id}}' "$src") || return 1
    cur=$(docker image inspect -f "{{index .Config.Labels \"$label\"}}" "$src$uidtag" 2>/dev/null) || cur=
    [ "$cur" != "$id" ] || return 0
    echo "Adapting $1 image to uid $uid${rootless:+ (rootless engine)}..."
    (
        export HTTP_PROXY=${HTTP_PROXY:-${http_proxy:-}} HTTPS_PROXY=${HTTPS_PROXY:-${https_proxy:-}} NO_PROXY=${NO_PROXY:-${no_proxy:-}}
        export http_proxy=${http_proxy:-$HTTP_PROXY} https_proxy=${https_proxy:-$HTTPS_PROXY} no_proxy=${no_proxy:-$NO_PROXY}
        docker build -t "$src$uidtag" --label "$label=$id" \
            --build-arg HTTP_PROXY --build-arg HTTPS_PROXY --build-arg NO_PROXY \
            --build-arg http_proxy --build-arg https_proxy --build-arg no_proxy - <<DOCKERFILE
FROM $src
USER root
RUN groupmod -o -g $gid agent && usermod -o -u $uid -g $gid agent \
 && { [ $uid != 0 ] || sed -i '/^root:/s#:/root:#:/home/agent:#' /etc/passwd; } \
 && find / -xdev \( -uid 1000 -o -gid 1000 \) -exec chown -h $uid:$gid {} +
USER agent
DOCKERFILE
    ) || return 1
    # The cache volume keeps the owner of whatever filled it first.
    if [ "$1" = base ] && docker volume inspect agent-workspace_cache >/dev/null 2>&1; then
        docker run --rm -u 0 -v agent-workspace_cache:/c "$src$uidtag" sh -c '[ "$(stat -c %u:%g /c)" = "$1" ] || chown -R "$1" /c' sh "$uid:$gid"
    fi
}

# State dirs, so docker doesn't create them as root. The launch dir is made here (not in the
# container) so this script can delete it afterwards.
AGENTS_RUN_ID=$RANDOM$RANDOM$$
export AGENTS_RUN_ID
launch=shared/.launch/$AGENTS_RUN_ID
mkdir -p shared/git shared/remote-docker shared/instructions "$launch"
# The container user (uid 1000, or the host's, see above) writes here, whoever the host user is.
chmod 777 "$launch"
# Leftovers of a killed launcher.
find shared/.launch -mindepth 1 -maxdepth 1 -mmin +1440 -exec rm -rf {} + 2>/dev/null || true
# Your instructions live in a directory (a single file can't be mounted on Windows containers);
# an older shared/AGENTS.md moves there once.
if [ ! -e shared/instructions/AGENTS.md ]; then
    if [ -f shared/AGENTS.md ]; then mv shared/AGENTS.md shared/instructions/AGENTS.md; else : > shared/instructions/AGENTS.md; fi
fi
trap 'rm -rf "$launch"' EXIT
trap 'exit 130' INT TERM

# Seed git config from the host once; delete shared/git/config to re-seed.
if [ ! -e shared/git/config ]; then
    : > shared/git/config
    for src in "$HOME/.gitconfig" "${XDG_CONFIG_HOME:-$HOME/.config}/git/config"; do
        if [ -f "$src" ]; then cp "$src" shared/git/config; break; fi
    done
    # Git Bash on a Windows host (like run.bat): drop values with Windows paths (drive letter, not "https:/").
    if [ "$(uname -o 2>/dev/null)" = Msys ] && command -v git >/dev/null; then
        win='(^|[^A-Za-z])[A-Za-z]:[\/]'
        git config -f shared/git/config --name-only --get-regexp . "$win" | sort -u | while IFS= read -r k; do
            git config -f shared/git/config --unset-all "$k" "$win" || true
        done
    fi
fi

# AGENTS_GIT_CREDENTIALS=host: copy the login for the workspace's https origin from the host's own credential
# helper into shared/git/credentials (ADR 28). Never prompts, prints nothing, writes nothing without a login.
if [ "${AGENTS_GIT_CREDENTIALS:-$(envval AGENTS_GIT_CREDENTIALS)}" = host ] && command -v git >/dev/null; then
    # Git Bash: the path is converted for this host program (the MSYS2_ARG_CONV_EXCL above is for docker's arguments).
    origin=$(MSYS2_ARG_CONV_EXCL='' git -C "${ws:-workspace}" remote get-url origin 2>/dev/null) || origin=
    case $origin in
        https://*)
            printf 'url=%s\n\n' "$origin" |
                GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never GIT_ASKPASS='' SSH_ASKPASS='' git credential fill 2>/dev/null |
                git credential-store --file shared/git/credentials store 2>/dev/null || true
            ;;
    esac
fi

# The core (options, harness menu, last-harness) runs in the base image, with every argument
# untouched.
ensure_image base
if [ -n "$probe" ] && rootless_engine; then rootless_root; fi
remap_image base
# Without a terminal the core must not swallow stdin meant for the harness (echo hi | run-agent claude -p).
if [ -n "$tty" ]; then
    AGENTS_IMAGE_TAG=$uidtag docker compose run --rm -T base "$@" </dev/null || exit $?
else
    AGENTS_IMAGE_TAG=$uidtag docker compose run --rm base "$@" || exit $?
fi
result=$(cat "$launch/result" 2>/dev/null || true)
case $result in
    launch) ;;
    done) exit 0 ;; # --help
    *) echo "Launcher core produced no result" >&2; exit 1 ;;
esac

h=$(cat "$launch/harness")
# The workspace path after the core's guard list.
AGENTS_WORKSPACE_TARGET=$(cat "$launch/target")
dirs=$(sed -n 's/^dirs="\(.*\)"$/\1/p' "agents/$h/harness.sh")
for d in $dirs; do mkdir -p "agents/$h/$d"; done
ensure_image "$h"
remap_image "$h"

# Recorded only now, so a failed pull or build isn't (mv is atomic; the core only computed the content).
mv -f "$launch/last-harness" shared/.last-harness
# Not exec'd: the launch dir is removed afterwards. The harness reads its arguments from it.
rc=0
AGENTS_IMAGE_TAG=$uidtag docker compose run --rm ${tty:+"$tty"} "$h" || rc=$?
exit "$rc"
