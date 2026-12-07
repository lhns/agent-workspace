# 30. On a rootless engine the agent runs as uid 0

Status: Accepted. Supersedes the rootless Docker bullet of [ADR 29](0029-host-uid-remap.md).

## Context
A rootless engine (rootless Docker, rootless Podman, podman-portable) maps the host user to root in the container: the user's files show as `0:0`, root creates files the user owns, and every other uid, including the image's 1000, cannot write the bind mounts. ADR 29 kept uid 1000 there, which fails the same way. `run.sh` also found rootless engines only through `docker info`'s `SecurityOptions`, which Podman's info lacks, so on Podman the agent was remapped to the host uid and failed too (`.claude not writable`).

## Decision
- A non-empty `AGENTS_UID` (shell or `.env`) is taken literally and wins over detection: no `SecurityOptions` look, no probe. `1000` stays "no remap"; `0` remaps to 0:0, the escape hatch if detection is wrong.
- Only with `AGENTS_UID` empty, on a Linux host whose uid is not 0, is the engine checked: `name=rootless` in `SecurityOptions`, else a probe: one `docker run` of the base image with a read-only `--mount` bind of `shared/` (which the user owns) that prints `stat -c %u`. Owner 0 means rootless. `--mount` rather than `-v` so that a missing source (a remote daemon without our folder) fails the probe instead of being created as root and read as owner 0. No info field is trusted, so it also covers engines that report `Rootless: false` while running inside a sandbox. That includes host uid 1000, the common case, where rootless used to mean an unwritable mount too. Any failure (no output, non-numeric) keeps today's behaviour: remap to the host uid, or no remap for uid 1000.
- A definite answer is cached per engine in `shared/.rootless-probe` (ignored, next to `.last-harness`), keyed on `DOCKER_HOST` and the engine id from the one `docker info` call that also reports `SecurityOptions`; without it (Podman) the docker context and host name. The key changing or the file missing re-probes; failures are never cached. So the cost is one short container run per engine, not per launch.
- On a rootless engine the agent is remapped to uid 0:0 with the same derived image as any other uid (`agent-workspace-<name>:uid-0-0`), and the launcher says so once when it builds it ("Adapting base image to uid 0 (rootless engine)"); no per-launch warning, since this is the correct behaviour. Root's home is pointed at `/home/agent` so lookups by uid find the agent's home.
- Claude Code refuses `--dangerously-skip-permissions` as root unless `IS_SANDBOX=1`; the claude harness sets it when it starts as uid 0.
- As root GNU tar keeps the owners stored in an archive, which show up as foreign uids on the host (pi's own `fd` download did); `start.sh` sets `TAR_OPTIONS=--no-same-owner` when it runs as uid 0.

## Consequences
- Files agents create belong to the host user on rootless engines too; CI checks it on stock rootless Podman.
- The agent is root inside a user namespace there, not on the host. ADR 29's "nothing runs as root at runtime" holds for the host's view only.
- A cache entry outlives an engine that is replaced under the same id and host name; delete `shared/.rootless-probe` to re-probe.
