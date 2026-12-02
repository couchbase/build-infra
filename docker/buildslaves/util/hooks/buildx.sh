#!/bin/bash -ex

# Ensure the host Docker socket is available to the couchbase user.
if ! sudo -u couchbase find /var/run/docker.sock -writable ; then exit 0; fi

export MACMINI_HOST="${MACMINI_HOST:-buildx-arm64-01.build.couchbase.com}"
export MACMINI_ARM64_LB_PORT="${MACMINI_ARM64_LB_PORT:-1235}"
export BUILDKIT_IMAGE="${BUILDKIT_IMAGE:-moby/buildkit:v0.35.1}"

sudo -u couchbase --set-home --preserve-env bash -c '
  set -ex

  if ! docker inspect buildkitd >/dev/null 2>&1; then
    docker run -d --name buildkitd --restart=always --privileged \
      -v buildkit:/var/lib/buildkit \
      "${BUILDKIT_IMAGE}"
  fi

  if docker buildx ls | awk "{print $1}" | tail -n +1 | grep cbmultiarch; then
    docker buildx rm cbmultiarch
  fi

  docker buildx create --name cbmultiarch --driver remote \
    --node amd64 --platform linux/amd64 \
    docker-container://buildkitd

  docker buildx create --name cbmultiarch --append \
    --node arm64-lb --platform linux/arm64 \
    "tcp://${MACMINI_HOST}:${MACMINI_ARM64_LB_PORT}"

  docker buildx use cbmultiarch
  docker buildx inspect cbmultiarch --bootstrap
'
