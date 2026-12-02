# macOS Buildx Host

This playbook provisions one Apple Silicon Mac mini for native Linux/arm64
BuildKit workloads.

## Change checklist

Whenever the Mac hostname/IP, Colima configuration, daemon names, ports,
cache settings, or BuildKit version changes, update these synchronized locations:

| Setting | This directory |
| --- | --- |
| Hostname and ports | `vars/main.yml`, `files/start-buildkitd-arm64.sh.j2`, `files/haproxy.cfg.j2` |
| Colima CPU, memory, disk | `vars/main.yml` |
| Cache and parallelism | `files/buildkitd.toml.j2` |
| HAProxy frontend/backend | `files/haproxy.cfg.j2` |
| Linux agent remote endpoint | `docker/buildslaves/util/hooks/buildx.sh` |
| Docker Stack environment | `docker-stacks/buildx/buildx.yml` |

The source of truth for the two daemon definitions is `vars/main.yml`:

```yaml
buildkit_daemons:
  - name: buildkitd-arm64-1
    port: 1234
  - name: buildkitd-arm64-2
    port: 6789
```

For the M1 host (8 cores, 16 GB RAM, about 200 GB free disk), Colima is
configured with 6 CPUs, 12 GB RAM, and a 160 GB disk. This leaves resources
for macOS and disk headroom on the host. Each BuildKit daemon has a 60 GB cache
limit and max parallelism 2, for a combined cache ceiling of 120 GB and up to
four concurrent BuildKit solve steps across the shared VM. Monitor host
memory/disk before increasing these limits.

After changing a daemon port, update the matching entry in `vars/main.yml` and
the generated HAProxy backend configuration. The Linux Stack needs only the
HAProxy listener port in `MACMINI_ARM64_LB_PORT`.
After changing the BuildKit version, update `BUILDKIT_IMAGE` in both the Linux
hook and Docker Stack, and run the matching Mac daemon image update.

## Prerequisites

- macOS, Remote Login enabled, and an SSH user with a login session
- Apple's Xcode Command Line Tools installed (`xcode-select --install`); the
  playbook installs Homebrew noninteractively if `/opt/homebrew/bin/brew` is
  absent
- A reachable hostname for the Mac host (for example, `macmini.internal`)

## Configure

Edit `inventory` and `vars/main.yml` for the target host, CPU/memory/disk,
daemon names, and ports.

The BuildKit daemons listen without TLS. Restrict access to trusted Jenkins
agent networks with the macOS firewall. HAProxy listens on
`buildkit_load_balancer_port` (default `1235`) and balances TCP connections
across the daemon ports using `leastconn` and TCP health checks. The Linux
agents connect only to this frontend.

This is TCP-connection balancing, not guaranteed per-build scheduling. It
works best when each Buildx invocation opens a separate connection for the
duration of the build; existing connections are not moved if a backend fails.

## Run

```sh
cd ansible/macosx/buildx
ansible-playbook -i inventory playbook.yml \
  -e ansible_ssh_pass=<password> --ask-become-pass
```

The playbook:

- installs Homebrew if it is missing
- disables system sleep and enables automatic restart after power loss
- installs Colima and Docker CLI with Homebrew
- installs HAProxy with Homebrew
- starts Colima with the configured resources
- deploys `~/buildkit/buildkitd.toml` and the startup script
- starts or restarts `buildkitd-arm64-1` and `buildkitd-arm64-2`

Verify from the Mac:

```sh
colima status
docker context use colima
docker ps
docker info | grep -i arch
lsof -nP -iTCP:1234 -sTCP:LISTEN
lsof -nP -iTCP:6789 -sTCP:LISTEN
lsof -nP -iTCP:1235 -sTCP:LISTEN
```

Verify the HAProxy frontend from every Jenkins amd64 agent:

```sh
nc -vz macmini.internal 1235
```
