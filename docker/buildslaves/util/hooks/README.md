# Buildx Linux Agent Hook

`buildx.sh` runs inside each Linux amd64 Jenkins Buildx agent. It creates a
`cbmultiarch` builder containing:

- `amd64`: a local privileged BuildKit container
- `arm64-lb`: the Mac mini HAProxy frontend, which balances TCP connections
  across the individual Mac BuildKit daemons

## Configuration update checklist

When the Mac mini changes, update and redeploy the Docker Stack before using
new Mac endpoint settings:

- `MACMINI_HOST`: DNS name or IP address of the Mac mini
- `MACMINI_ARM64_LB_PORT`: HAProxy listener port, normally `1235`
- `BUILDKIT_IMAGE`: BuildKit image for the local amd64 daemon

The Docker Stack file is `docker-stacks/buildx/buildx.yml`. The environment
values are passed into the agent container and read by this hook.
The individual daemon ports are configured on the Mac; Linux agents connect
only to the HAProxy listener.

Mac-side daemon names and ports must match
`ansible/macosx/buildx/vars/main.yml` and
`ansible/macosx/buildx/files/start-buildkitd-arm64.sh.j2`.

## Builder verification

```sh
docker buildx inspect cbmultiarch --bootstrap
docker buildx ls
```

The amd64 node must advertise `linux/amd64*`, and the `arm64-lb` node must
advertise `linux/arm64*` and report `Status: running`.

## Test native platforms

```sh
docker buildx build --builder cbmultiarch \
  --platform linux/amd64,linux/arm64 --progress plain --no-cache .
```

HAProxy balances TCP connections, not BuildKit jobs directly. Existing
connections are not moved if a backend fails, and a build on a failed
connection must be retried. Confirm via HAProxy logs that concurrent Buildx
invocations reach both healthy backends.
