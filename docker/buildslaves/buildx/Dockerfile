FROM couchbasebuild/zzz-lightweight:20260507
LABEL maintainer=build-team@couchbase.com

RUN apt-get update && apt-get install -y \
    gettext-base \
    python3 \
    libxml2-utils \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir /var/run/sshd

# Install repo command
RUN curl -f https://storage.googleapis.com/git-repo-downloads/repo -o /usr/local/bin/repo && \
    chmod a+x /usr/local/bin/repo

# Install cbdep
RUN curl -Lf https://packages.couchbase.com/cbdep/cbdep-linux-$(uname -m) -o /usr/local/bin/cbdep && \
    chmod a+x /usr/local/bin/cbdep

USER root

# Use cbdep to install cmake
ARG CMAKE_VERSION
RUN cbdep install -d /usr/local cmake ${CMAKE_VERSION} \
    && ln -s /usr/local/cmake-${CMAKE_VERSION}/bin/cmake /usr/local/bin/cmake

ARG CONTAINER_TAG_ARG
ENV CONTAINER_TAG=${CONTAINER_TAG_ARG}

COPY build/couchbuilder_start.sh /usr/sbin/
COPY build/swarm*.properties /
COPY build/buildx.sh /usr/sbin/couchhook.d/

# Enable disk-checking healthcheck
COPY build/healthcheck.sh /usr/sbin/healthcheck.sh
HEALTHCHECK --interval=90s --retries=10 --timeout=120s --start-period=60s CMD /usr/sbin/healthcheck.sh

USER couchbase
RUN mkdir -p /home/couchbase/jenkins/workspace /home/couchbase/.cbdepscache /home/couchbase/.cbdepcache/ /home/couchbase/.ccache
