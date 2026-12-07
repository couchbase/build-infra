#!/bin/bash -e

CONTAINER_ID="${HOSTNAME:-$(cat /etc/hostname 2>/dev/null || echo unknown)}"
MIN_FREE_GB=20
WORKSPACE=/home/couchbase/jenkins/workspace
NODE_OFFLINE_FILE=/home/couchbase/jenkins/workspace/node-offline
# Consecutive offline healthchecks before restarting, so a transient GC
# pause or a blip reaching the master doesn't kill an otherwise-healthy agent.
NODE_OFFLINE_MAX_STRIKES=5
HEALTH_LOG_DIR="${HEALTH_LOG_DIR:-/home/couchbase/healthcheck}"
HEALTH_LOG_FILE=${HEALTH_LOG_DIR}/health.log
# Written by the swarm-client's JAVA_OPTS (see analytics-jenkins-agents.yml),
# may not exist for agents that don't set GC logging up. Path must match
# whatever the -Xlog:gc*:file= argument in JAVA_OPTS uses; override via
# ENV in a given Dockerfile if that agent needs a different path.
GC_LOG_FILE="${GC_LOG_FILE:-/home/couchbase/jenkins/swarm-client-gc.log}"

# Rotates the health log on weekly basis, keeping 3 older copies.
HEALTH_LOG_ROTATE_INTERVAL_SECONDS=$((7 * 24 * 60 * 60))
HEALTH_LOG_ROTATE_CHECK_INTERVAL_SECONDS=$((60 * 60))
HEALTH_LOG_ROTATE_KEEP=3
HEALTH_LOG_ROTATE_STAMP_FILE=${HEALTH_LOG_DIR}/.health-log-last-rotate
HEALTH_LOG_ROTATE_CHECK_STAMP_FILE=${HEALTH_LOG_DIR}/.health-log-last-rotate-check
# Can't assume this directory already exists and is writable by couchbase:
# for agents whose fsroot is a bind-mounted host path, Docker creates that
# path as root:root if the host directory doesn't already exist, and this
# script is shared by images that don't otherwise set up that directory.
sudo mkdir -p "$(dirname "${HEALTH_LOG_FILE}")" 2>/dev/null || true
sudo chown couchbase:couchbase "$(dirname "${HEALTH_LOG_FILE}")" 2>/dev/null || true
[ -f "${GC_LOG_FILE}" ] && { sudo chown couchbase:couchbase "${GC_LOG_FILE}" 2>/dev/null || true; }
sudo chown couchbase:couchbase "${HEALTH_LOG_FILE}" "${HEALTH_LOG_ROTATE_STAMP_FILE}" \
    "${HEALTH_LOG_ROTATE_CHECK_STAMP_FILE}" 2>/dev/null || true

CURL_COMMON_OPTS=(
    --silent
    --fail
    --show-error
    --connect-timeout 3
    --max-time 10
    --retry 3
    --retry-delay 1
)

# Load some useful files (swarm mode only)
if [ -e /var/run/jenkins_agent_name ]; then
    SWARM_MODE=true
    JENKINS_URL=$(cat /var/run/jenkins_master_url)
    JENKINS_AGENT_NAME=$(cat /var/run/jenkins_agent_name)
    JENKINS_AGENT_PID=$(cat /var/run/jenkins_agent_pid)
    JENKINS_USERNAME=$(cat /run/secrets/jenkins_master_username)
    JENKINS_PASSWORD=$(cat /run/secrets/jenkins_master_password)
else
    SWARM_MODE=false
fi

DOCKER_PATHS=(
    "$(command -v docker 2>/dev/null || true)"
    "/usr/bin/docker"
    "/usr/local/bin/docker"
)
for docker_bin in "${DOCKER_PATHS[@]}"; do
    if [ -x "$docker_bin" ]; then
        DOCKER_CMD="$docker_bin"
    fi
done

function node_online {
    ${SWARM_MODE} || return 0

    curl "${CURL_COMMON_OPTS[@]}" \
        -u "${JENKINS_USERNAME}:${JENKINS_PASSWORD}" \
        "${JENKINS_URL}/computer/${JENKINS_AGENT_NAME}/api/xml?tree=offline" |
        grep -F -q 'offline>false<'
}

function node_busy {
    ${SWARM_MODE} || return 0

    curl "${CURL_COMMON_OPTS[@]}" \
        -u "${JENKINS_USERNAME}:${JENKINS_PASSWORD}" \
        "${JENKINS_URL}/computer/${JENKINS_AGENT_NAME}/api/xml?tree=executors%5Bidle%5D,oneOffExecutors%5Bidle%5D" |
        grep -F -q 'idle>false<'
}

function agent_process_alive {
    ${SWARM_MODE} || return 0
    [ -n "${JENKINS_AGENT_PID}" ] && [ -d "/proc/${JENKINS_AGENT_PID}" ]
}

function log_health_event {
    local message="$1"
    {
        echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] [${CONTAINER_ID}] [${JENKINS_AGENT_NAME:-unknown}] ${message}"
        echo "--- docker stats --no-stream --all ---"
        sudo ${DOCKER_CMD} stats --no-stream --all 2>/dev/null || true
    } 2>&1 | tee -a "${HEALTH_LOG_FILE}" || true
}

function rotate_health_log {
    # Weekly rotation, keeping HEALTH_LOG_ROTATE_KEEP older copies.
    # Whether to even check is itself throttled to once an hour (a
    # separate stamp from whether to actually rotate), so this doesn't
    # need to compare timestamps on every single 60s tick.
    [ -f "${HEALTH_LOG_FILE}" ] || return 0
    local now last_check last_rotate
    now=$(date +%s)
    last_check=$(cat "${HEALTH_LOG_ROTATE_CHECK_STAMP_FILE}" 2>/dev/null || echo 0)
    [ $((now - last_check)) -ge ${HEALTH_LOG_ROTATE_CHECK_INTERVAL_SECONDS} ] || return 0
    echo "${now}" >"${HEALTH_LOG_ROTATE_CHECK_STAMP_FILE}" 2>/dev/null || true
    sudo chown couchbase:couchbase "${HEALTH_LOG_ROTATE_CHECK_STAMP_FILE}" 2>/dev/null || true

    last_rotate=$(cat "${HEALTH_LOG_ROTATE_STAMP_FILE}" 2>/dev/null || echo 0)
    [ $((now - last_rotate)) -ge ${HEALTH_LOG_ROTATE_INTERVAL_SECONDS} ] || return 0

    local i
    for ((i = HEALTH_LOG_ROTATE_KEEP; i >= 1; i--)); do
        [ -f "${HEALTH_LOG_FILE}.${i}" ] || continue
        if [ "${i}" -eq "${HEALTH_LOG_ROTATE_KEEP}" ]; then
            rm -f "${HEALTH_LOG_FILE}.${i}"
        else
            mv -f "${HEALTH_LOG_FILE}.${i}" "${HEALTH_LOG_FILE}.$((i + 1))"
        fi
    done
    mv -f "${HEALTH_LOG_FILE}" "${HEALTH_LOG_FILE}.1"
    : >"${HEALTH_LOG_FILE}" 2>/dev/null || true
    sudo chown couchbase:couchbase "${HEALTH_LOG_FILE}" 2>/dev/null || true
    echo "${now}" >"${HEALTH_LOG_ROTATE_STAMP_FILE}" 2>/dev/null || true
    sudo chown couchbase:couchbase "${HEALTH_LOG_ROTATE_STAMP_FILE}" 2>/dev/null || true
}

function diagnose_node_down {
    # Best-effort snapshot of the usual suspects, taken right before we
    # actually take the node down, so the health log records *why* rather
    # than just *that*. Every check here is best-effort and must not abort
    # the script (it runs with -e), hence the liberal "|| true"/fallbacks.
    local reason="$1"
    {
        echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] [${CONTAINER_ID}] [${JENKINS_AGENT_NAME:-unknown}] === node down diagnostics: ${reason} ==="

        echo "-- cpu / load average --"
        echo "cpus: $(nproc 2>/dev/null || echo unknown)"
        cat /proc/loadavg 2>/dev/null || echo "loadavg unavailable"

        echo "-- memory (host-visible, not container-limited) --"
        free -h 2>/dev/null || echo "free unavailable"

        echo "-- disk --"
        df -h / "${WORKSPACE}" 2>/dev/null || true

        echo "-- network to jenkins master --"
        if [ -n "${JENKINS_URL}" ]; then
            master_host=$(echo "${JENKINS_URL}" | sed -E 's#^[a-zA-Z]+://##; s#[:/].*##')
            if getent hosts "${master_host}" >/dev/null 2>&1; then
                echo "DNS resolution for ${master_host}: OK"
            else
                echo "DNS resolution for ${master_host}: FAILED"
            fi
            curl --silent --show-error --connect-timeout 3 --max-time 5 \
                -o /dev/null -w "reachability: HTTP %{http_code}, %{time_total}s\n" \
                "${JENKINS_URL}" 2>&1 || echo "reachability: curl could not connect"
        else
            echo "not running in swarm mode; skipping"
        fi

        echo "-- recent GC activity --"
        if [ -f "${GC_LOG_FILE}" ]; then
            if grep -q "Pause Full" "${GC_LOG_FILE}" 2>/dev/null; then
                echo "Full GC pause(s) found, most recent:"
                grep "Pause Full" "${GC_LOG_FILE}" | tail -3
            else
                echo "no Full GC pause recorded"
            fi
            echo "last GC log lines:"
            tail -5 "${GC_LOG_FILE}" 2>/dev/null
        else
            echo "no GC log found at ${GC_LOG_FILE}"
        fi

        echo "-- swarm-client.log tail --"
        if [ -f /var/log/swarm-client.log ]; then
            tail -10 /var/log/swarm-client.log 2>/dev/null
        else
            echo "no swarm-client.log found"
        fi

        echo "=== end diagnostics ==="
    } 2>&1 | tee -a "${HEALTH_LOG_FILE}" || true
}

function workspace_free_space_ok {
    test -d "${WORKSPACE}" || return 0
    # 4th field is "Available"
    local free_kb=$(df -kP "${WORKSPACE}" | tail -1 | awk '{print $4}')
    local min_free_kb=$((MIN_FREE_GB * 1024 * 1024))

    if [ $free_kb -gt $min_free_kb ]; then
        return 0
    else
        return 1
    fi
}

function root_free_space_ok {
    # 4th field is "Available"
    local free_kb=$(df -kP / | tail -1 | awk '{print $4}')
    local min_free_kb=$((MIN_FREE_GB * 1024 * 1024))

    if [ $free_kb -gt $min_free_kb ]; then
        return 0
    else
        return 1
    fi
}
function memory_ok {
    local error_pattern='unable to create native thread: possibly out of memory or process/resource limits reached'

    if [ -f "/var/log/swarm-client.log" ]; then
        grep "$error_pattern" /var/log/swarm-client.log && return 1
    fi

    if [ -f "/home/couchbase/swarmclient0.log" ]; then
        grep "$error_pattern" /home/couchbase/swarmclient0.log && return 1
    fi

    return 0
}

function cleanup_docker_resources {
    if [[ -z ${DOCKER_CMD} ]]; then
        return 0
    fi

    # Remove stopped containers older than 8h. The status filter already
    # excludes active containers, and Docker refuses to remove running
    # containers without -f.
    log_health_event "Removing stopped docker containers older than 8h"
    check=$(date -u --date "-8 hours" +"%s")
    stopped_ids=$(sudo ${DOCKER_CMD} ps -a --filter 'status=exited' --filter 'status=created' --filter 'status=dead' --format '{{.ID}}')
    if [ -n "${stopped_ids}" ]; then
        for sid in ${stopped_ids}; do
            created=$(sudo ${DOCKER_CMD} inspect -f '{{.Created}}' "${sid}" 2>/dev/null || true)
            created_epoch=$(date --date="${created}" +'%s' 2>/dev/null || true)
            if [ -z "${created_epoch}" ] || [ ${check} -lt ${created_epoch} ]; then
                continue
            fi

            sudo ${DOCKER_CMD} rm "${sid}" >/dev/null 2>&1 || true
        done
    fi

    # Remove images with no container (running or stopped) referencing them.
    log_health_event "Removing unused docker images"
    all_images=$(sudo ${DOCKER_CMD} image ls -q | sort -u)
    if [ -n "${all_images}" ]; then
        for image_id in ${all_images}; do
            if sudo ${DOCKER_CMD} ps -a --filter "ancestor=${image_id}" -q | grep -q .; then
                continue
            fi
            sudo ${DOCKER_CMD} image rm "${image_id}" >/dev/null 2>&1 || true
        done
    fi

    # Remove dangling volumes (by definition unreferenced by any container).
    log_health_event "Removing dangling volumes"
    dangling_volumes=$(sudo ${DOCKER_CMD} volume ls -qf dangling=true | sort -u)
    if [ -n "${dangling_volumes}" ]; then
        for vol in ${dangling_volumes}; do
            sudo ${DOCKER_CMD} volume rm "${vol}" >/dev/null 2>&1 || true
        done
    fi
}

function restart_agent {
    if [[ "${JENKINS_AGENT_PID:-}" =~ ^[0-9]+$ ]] && [ -d "/proc/${JENKINS_AGENT_PID}" ]; then
        log_health_event "stopping swarm-client process ${JENKINS_AGENT_PID} to restart the agent container"
        sudo kill -KILL "${JENKINS_AGENT_PID}" 2>/dev/null || true
        return 0
    fi

    log_health_event "cannot restart agent: swarm-client PID ${JENKINS_AGENT_PID:-unknown} is not running"
    return 1
}

# Rotate health.log first, before anything below appends to it this run.
rotate_health_log

# This isn't really a "healthcheck": if the swarm-client process has
# actually died we restart right away, otherwise we tolerate a few
# consecutive "offline" readings (to ride out a GC pause or a transient
# blip talking to the master) before shooting ourselves in the head.
if node_online; then
    rm -f ${NODE_OFFLINE_FILE}
else
    log_health_event "node is offline"
    if ! agent_process_alive; then
        log_health_event "swarm-client process ${JENKINS_AGENT_PID} is gone; restarting agent"
        diagnose_node_down "swarm-client process exited unexpectedly"
        restart_agent
    else
        strikes=$(($(cat ${NODE_OFFLINE_FILE} 2>/dev/null || echo 0) + 1))
        if [ ${strikes} -ge ${NODE_OFFLINE_MAX_STRIKES} ]; then
            log_health_event "node offline for ${strikes} consecutive healthchecks; restarting agent"
            diagnose_node_down "node offline for ${strikes} consecutive healthchecks"
            restart_agent
        fi
        echo "${strikes}" >${NODE_OFFLINE_FILE}
    fi
fi

# Likewise, not a healthcheck. Shoot the agent in the head if we've been
# requested to shut down and we're not currently executing any jobs.
if [ -f /var/run/jenkins_agent_stop_requested ]; then
    if ! node_busy; then
        log_health_event "killing idle agent ${JENKINS_AGENT_NAME} per request"
        sudo kill -TERM ${JENKINS_AGENT_PID}
        exit
    fi
fi

# If root storage is low, reclaim unused Docker resources.
root_free_space_ok || cleanup_docker_resources

# Finally ensure all resources are OK, exit with failure if any check fails
if ! root_free_space_ok || ! workspace_free_space_ok || ! memory_ok; then
    log_health_event "resource checks failed; healthcheck exiting with status 1"
    diagnose_node_down "resource checks failed (disk space or memory)"
    exit 1
fi
