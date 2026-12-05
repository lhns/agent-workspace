# 30. On a rootless engine the agent runs as uid 0

Status: Accepted. Supersedes the rootless Docker bullet of [ADR 29](0029-host-uid-remap.md).

## Context
A rootless engine (rootless Docker, rootless Podman, podman-portable) maps the host user to root in the container: the user's files show as `0:0`, root creates files the user owns, and every other uid, including the image's 1000, cannot write the bind mounts. ADR 29 kept uid 1000 there, which fails the same way. `run.sh` also found rootless engines only through `docker info`'s `SecurityOptions`, which Podman's info lacks, so on Podman the agent was remapped to the host uid and failed too (`.claude not writable`).

## Decision
- A rootless engine is recognised by `name=rootless` in `SecurityOptions` (as before) or, when a remap would otherwise happen, by a probe: one `docker run` of the base image with a read-only bind of `shared/` (which the user owns) that prints `stat -c %u`. Owner 0 means rootless. No info field is trusted, so it also covers engines that report `Rootless: false` while running inside a sandbox.
- The probe runs after the base image is ensured, whenever the host uid is not 0 and `AGENTS_UID` is not set to 1000 (which stays the opt-out). That includes host uid 1000, the common case, where rootless used to mean an unwritable mount too. Any failure (no output, non-numeric) keeps today's behaviour: remap to the host uid, or no remap for uid 1000.
- A definite answer is cached per engine in `${XDG_CACHE_HOME:-~/.cache}/agent-workspace/rootless-probe`, keyed on `DOCKER_HOST`, the docker context, the engine id and the host name from `docker info`. The key changing or the file missing re-probes; failures are never cached. So the cost is one short container run per engine, not per launch.
- On a rootless engine the agent is remapped to uid 0:0 with the same derived image as any other uid (`agent-workspace-<name>:uid-0-0`). Root's home is pointed at `/home/agent` so lookups by uid find the agent's home.

## Consequences
- Files agents create belong to the host user on rootless engines too; CI checks it on stock rootless Podman.
- The agent is root inside a user namespace there, not on the host. ADR 29's "nothing runs as root at runtime" holds for the host's view only.
- A cache entry outlives an engine that is replaced under the same id and host name; delete the file to re-probe.
