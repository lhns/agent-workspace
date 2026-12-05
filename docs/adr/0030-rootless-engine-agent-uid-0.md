# 30. On a rootless engine the agent runs as uid 0

Status: Accepted. Supersedes the rootless Docker bullet of [ADR 29](0029-host-uid-remap.md).

## Context
A rootless engine (rootless Docker, rootless Podman, podman-portable) maps the host user to root in the container: the user's files show as `0:0`, root creates files the user owns, and every other uid, including the image's 1000, cannot write the bind mounts. ADR 29 kept uid 1000 there, which fails the same way. `run.sh` also found rootless engines only through `docker info`'s `SecurityOptions`, which Podman's info lacks, so on Podman the agent was remapped to the host uid and failed too (`.claude not writable`).

## Decision
- A rootless engine is recognised by `name=rootless` in `SecurityOptions` (as before) or, when a remap would otherwise happen, by a probe: one `docker run` of the base image with a read-only bind of `shared/` (which the user owns) that prints `stat -c %u`. Owner 0 means rootless. No info field is trusted, so it also covers engines that report `Rootless: false` while running inside a sandbox.
- The probe runs once per launch, after the base image is ensured, and only when the host uid is not 1000 or 0 (nothing else would be remapped). Any failure (no output, non-numeric, not 0) keeps today's behaviour: remap to the host uid.
- On a rootless engine the agent is remapped to uid 0:0 with the same derived image as any other uid (`agent-workspace-<name>:uid-0-0`). Root's home is pointed at `/home/agent` so lookups by uid find the agent's home.

## Consequences
- Files agents create belong to the host user on rootless engines too; CI checks it on stock rootless Podman.
- The agent is root inside a user namespace there, not on the host. ADR 29's "nothing runs as root at runtime" holds for the host's view only.
- A rootless engine with a host user of uid 1000 is still not probed (no remap, so no extra run) and keeps the image's uid 1000; probing every launch for the common case was left out for its cost.
