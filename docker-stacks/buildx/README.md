# Docker Swarm Buildx Stack

This stack deploys the Linux amd64 Jenkins agents that connect to the native
arm64 BuildKit daemons on the Apple Silicon Mac mini.

## Mac configuration synchronization

The environment values for each `buildx` replica must match the Mac Ansible
configuration:

```yaml
- "MACMINI_HOST=macmini.internal"
- "MACMINI_ARM64_LB_PORT=1235"
- "BUILDKIT_IMAGE=moby/buildkit:v0.35.1"
```

Update these values when the Mac configuration changes:

| Change | Update here |
| --- | --- |
| Mac hostname or IP | `MACMINI_HOST` |
| HAProxy arm64 listener | `MACMINI_ARM64_LB_PORT` |
| BuildKit release | `BUILDKIT_IMAGE` |

Also keep `ansible/macosx/buildx/vars/main.yml` synchronized with the daemon
names and ports. The Linux startup hook connects to HAProxy's listener, not
the individual daemon ports. The Linux startup hook is
`docker/buildslaves/util/hooks/buildx.sh`.

## Deploy

```sh
cd docker-stacks/buildx
./go
```

The stack deploy script targets `mega4.build.couchbase.com` and deploys the
`buildx` stack.

## Verify after redeployment

Inside a newly created Buildx agent container:

```sh
docker buildx ls
docker buildx inspect cbmultiarch --bootstrap
```

Use `docker service ps buildx_buildx` to confirm replicas restarted after
configuration changes. Check that both Mac endpoints are reachable:

```sh
nc -vz macmini.internal 1235
```
