#!/usr/bin/env bash
# Compose's command for every harness: agents/start.sh <harness>. Resumes the last conversation
# for the current folder (the workspace is mounted at its host path, so folders differ) or
# starts fresh, depending on the resume mode (ask, the default | yes | no | pick). Arguments for
# the harness go after the resume or picker arguments (claude --continue --model x).
# Never asks without a terminal or with AGENTS_NONINTERACTIVE (non-empty): resumes if there is a session.
#
# The launcher's choices arrive in the launch dir (agents/launch.sh writes it, mounted at
# $AGENTS_DIR/launch/$AGENTS_RUN_ID): args (NUL-separated), mode, noninteractive, exec. Without one
# (plain `docker compose run`) there are no arguments and AGENTS_AUTORESUME decides.
# Per-harness knowledge (find_session, picker) comes from the mounted agents/<harness>/harness.sh.
set -u
AGENTS_DIR=${AGENTS_DIR:-/opt/agent-workspace}
h=${1:?usage: start.sh <harness>}

# is_windows, native_cwd: Windows containers run this under Git Bash (agents/os.sh).
# shellcheck source=agents/os.sh
. "$AGENTS_DIR/agents/os.sh"
# docker_up / docker_down: Docker for the agent when AGENTS_DOCKER is set (agents/docker.sh).
# shellcheck source=agents/docker.sh
. "$AGENTS_DIR/agents/docker.sh"

# The harness's global instructions, generated: the environment notes, a line on Docker, then the
# user's own shared/instructions/AGENTS.md (ADR 25). Atomic, because concurrent starts write the same file.
# Nothing for a harness without an instructions path (hermes).
write_instructions() {
    [ -n "$instructions" ] || return 0
    local dir tmp user=${AGENTS_USER_INSTRUCTIONS:-$AGENTS_DIR/instructions/AGENTS.md}
    dir=$(dirname "$instructions")
    mkdir -p "$dir" || return 0
    tmp=$(mktemp "$dir/.instructions.XXXXXX") || return 0
    {
        cat "$AGENTS_DIR/agents/environment.md"
        if is_windows; then
            echo '- Windows container (Server Core), shell Git Bash; cline runs tools in PowerShell.'
        else
            # shellcheck disable=SC2016 # the backticks are markdown
            echo '- Linux container, user `agent`: no root, sudo or apt.'
        fi
        if [ -n "$docker_active" ]; then
            echo "- Docker: on. It is the user's daemon: you see their containers; remove only ones you started. Bind mounts work for the workspace and \`/tmp\` only; published ports are on localhost."
        else
            echo "- Docker: none."
        fi
        # The user's file, set apart by a blank line.
        if [ -f "$user" ] && [ -s "$user" ]; then
            echo
            cat "$user"
        fi
    } >"$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$instructions"
    rm -f "$tmp"
}

# Removes host-only git settings from the copied config (ADR 28): another TLS backend (schannel), host
# credential helpers (GCM, wincred, osxkeychain) and their selector state mean nothing here and break
# git. Idempotent.
strip_host_git() {
    local cfg=${XDG_CONFIG_HOME:-$HOME/.config}/git/config
    { [ -f "$cfg" ] && command -v git >/dev/null; } || return 0
    unset_keys "$cfg" '^(http\.(sslbackend|schannelcheckrevoke|schannelusesslcainfo)|credential\.helperselector\..*)$' &&
        unset_keys "$cfg" '^credential\.(.*\.)?helper$' '^(manager|manager-core|wincred|osxkeychain)$'
}
# unset_keys FILE KEY-REGEX [VALUE-REGEX]: removes the matching entries. Only listed keys are unset,
# because `git config --unset-all` exits 5 on a key that isn't there (--get-regexp exits 1: no match).
unset_keys() {
    local cfg=$1 keys rc=0 k
    keys=$(git config -f "$cfg" --name-only --get-regexp "${@:2}") || rc=$?
    [ "$rc" -le 1 ] || return 1
    while IFS= read -r k; do
        [ -z "$k" ] || git config -f "$cfg" --unset-all "$k" ${3:+"$3"} || return 1
    done < <(sort -u <<<"$keys")
}

# Starts the command in place of this script. With a Docker session it runs as a child instead, so the
# session and this container's key can be ended after it; SIGTERM (docker stop) is passed on.
launch_cmd() {
    # Stopped while waiting for the workspace: still remove the key.
    trap 'docker_down; exit 143' TERM HUP INT
    docker_up
    trap - TERM HUP INT
    # Made here, not in the image: a Windows volume can only be mounted on an empty directory.
    mkdir -p "$HOME/.cache/bin" 2>/dev/null || true
    # As root (a rootless engine, ADR 30) GNU tar keeps an archive's owners, which become foreign uids on the
    # host: pi's own fd download did. Files should belong to whoever unpacks them, as for any other user.
    [ "$(id -u)" != 0 ] || export TAR_OPTIONS="--no-same-owner${TAR_OPTIONS:+ $TAR_OPTIONS}"
    strip_host_git 2>/dev/null || echo "start.sh: could not remove host-only settings from the git config" >&2
    write_instructions
    [ -n "$docker_active" ] || exec "$@"
    "$@" <&0 &
    local child=$! status
    trap 'kill -TERM "$child" 2>/dev/null' TERM HUP
    trap : INT
    while true; do
        wait "$child"; status=$?
        kill -0 "$child" 2>/dev/null || break
    done
    docker_down
    exit "$status"
}

# dirs, picker, instructions and find_session for this harness (find_session needs sql() below).
# shellcheck source=agents/claude/harness.sh
. "$AGENTS_DIR/agents/$h/harness.sh"

# Optional prepare(): sets up the harness's config from the environment before it starts (cline).
# Not for launch.sh, which only sources harness.sh.
! declare -F prepare >/dev/null || prepare

launch=${AGENTS_LAUNCH_DIR:-$AGENTS_DIR/launch/${AGENTS_RUN_ID:-none}}
args=()
mode=${AGENTS_AUTORESUME:-}
if [ -d "$launch" ]; then
    [ ! -f "$launch/args" ] || while IFS= read -r -d '' a; do args+=("$a"); done <"$launch/args"
    # --exec: run the command instead of the harness (still inside compose's entrypoint).
    if [ -e "$launch/exec" ]; then launch_cmd "${args[@]}"; fi
    [ ! -f "$launch/mode" ] || mode=$(<"$launch/mode")
    [ ! -e "$launch/noninteractive" ] || AGENTS_NONINTERACTIVE=1
fi

# Rows of a SQLite query, columns tab-separated; fails on a missing db, no rows or any error.
# shellcheck disable=SC2317,SC2329 # (SC2317 on older shellcheck) called from the harness.sh files, which shellcheck cannot follow from here
sql() {
    local db=$1
    shift
    [ -f "$db" ] || return 1
    # Python is a Windows program there: it needs the path in Windows form. The other arguments
    # (the query, the folder) are passed literally; the folder is already in Windows form.
    ! command -v cygpath >/dev/null || db=$(cygpath -m "$db")
    "${PYTHON:-python3}" - "$db" "$@" <<'PY' 2>/dev/null
import pathlib, sqlite3, sys
db, query, *args = sys.argv[1:]
rows = sqlite3.connect(pathlib.Path(db).absolute().as_uri() + "?mode=ro", uri=True).execute(query, args).fetchall()
if not rows:
    sys.exit(1)
for row in rows:
    print("\t".join(map(str, row)))
PY
}

# choose(): arrow-key menu, shared with launch.sh.
# shellcheck source=agents/menu.sh
. "$AGENTS_DIR/agents/menu.sh"

raw=$mode
mode=$(tr '[:upper:]' '[:lower:]' <<<"$mode")
case $mode in
    '' | ask) mode=ask ;;
    yes | no | pick) ;;
    *) echo "AGENTS_AUTORESUME='$raw' is not ask, yes, no or pick; asking." >&2; mode=ask ;;
esac

cmd=("$h")
resume=()
if [ "$mode" = pick ]; then
    [ ${#picker[@]} -gt 0 ] || { echo "$h has no session picker at startup; use /sessions inside it." >&2; exit 1; }
    { [ -t 0 ] && [ -z "${AGENTS_NONINTERACTIVE:-}" ]; } || { echo "--sessions needs a terminal and can't be combined with -y." >&2; exit 1; }
    cmd=("${picker[@]}")
elif [ "$mode" != no ] && find_session; then
    # Without a terminal (CI, pipes) or non-interactive there is nobody to ask: resume.
    if [ "$mode" = yes ] || ! [ -t 0 ] || [ -n "${AGENTS_NONINTERACTIVE:-}" ]; then
        cmd=("${resume[@]}")
    else
        title="$h has an earlier conversation in $PWD"
        if [ ${#picker[@]} -gt 0 ]; then
            choose "$title" "Resume last conversation" "Choose another conversation" "Start new conversation"
        else
            choose "$title" "Resume last conversation" "Start new conversation"
        fi
        # The last item, new, keeps the plain command.
        case $sel in
            0) cmd=("${resume[@]}") ;;
            1) [ ${#picker[@]} -eq 0 ] || cmd=("${picker[@]}") ;;
        esac
    fi
fi
launch_cmd "${cmd[@]}" ${args[@]+"${args[@]}"}
