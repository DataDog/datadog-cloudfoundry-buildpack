#!/usr/bin/env bash

# Unless explicitly stated otherwise all files in this repository are licensed under the Apache 2.0 License.
# This product includes software developed at Datadog (https://www.datadoghq.com/).
# Copyright 2017-Present Datadog, Inc.

DATADOG_DIR="${DATADOG_DIR:-/home/vcap/app/.datadog}"
SUPPRESS_DD_AGENT_OUTPUT="${SUPPRESS_DD_AGENT_OUTPUT:-true}"
DD_ENABLE_CAPI_METADATA_COLLECTION="${DD_ENABLE_CAPI_METADATA_COLLECTION:-false}"
LOCKFILE="${DATADOG_DIR}/lock"
FIRST_RUN="${FIRST_RUN:-true}"
USER_TAGS="${DD_TAGS:-}"
DD_RUN_AGENT="${DD_RUN_AGENT:-true}"

. "${DATADOG_DIR}/scripts/utils.sh"

# source updated PATH
. "$DATADOG_DIR/.global_env"

export DD_TAGS=$(ruby "${DATADOG_DIR}/scripts/get_tags.rb")
echo "${DD_TAGS}" > "${DATADOG_DIR}/.dd_tags.txt"

MONIT_LOG="${DATADOG_DIR}/monit.log"
MONIT_MAX_RESTART_DELAY=300
MONIT_STABLE_PERIOD=600

# runs_core_agent mirrors the choice between the core agent and dogstatsd.
runs_core_agent() {
  [ -a "${DATADOG_DIR}/agent" ] && [ "${DD_RUN_AGENT}" != "false" ]
}

datadog_is_running() {
  if runs_core_agent; then
    check_if_running "${AGENT_PIDFILE}" "${AGENT_CMD}" > /dev/null
  else
    check_if_running "${DOGSTATSD_PIDFILE}" "${DOGSTATSD_CMD}" > /dev/null
  fi
}

# monit_log also writes monit_datadog's messages to a file, which outlives the
# app's log stream (cf logs --recent keeps little). Capped at about 1 MiB.
monit_log() {
  if [ -f "${MONIT_LOG}" ] && [ "$(wc -c < "${MONIT_LOG}")" -gt 1048576 ]; then
    mv -f "${MONIT_LOG}" "${MONIT_LOG}.1"
  fi
  echo "$(date +'%d-%m-%Y %H:%M:%S') - [monit_datadog] - $*" | tee -a "${MONIT_LOG}"
}

setup_datadog() {
  pushd "${DATADOG_DIR}"

    export DD_LOG_FILE="${DATADOG_DIR}/dogstatsd.log"
    export DD_API_KEY
    export DD_DD_URL
    export DD_ENABLE_CHECKS="${DD_ENABLE_CHECKS:-false}"
    export DOCKER_DD_AGENT=yes
    export LOGS_CONFIG_DIR="${DATADOG_DIR}/dist/conf.d/logs.d"
    export LOGS_CONFIG

    # create and configure set /conf.d if integrations are enabled
    if [ "${DD_ENABLE_CHECKS}" = "true" ] || [ -n "${LOGS_CONFIG:-}" ] ; then
      mkdir dist/conf.d
    fi

    # add checks configs
    if [ "${DD_ENABLE_CHECKS}" = "true" ]; then
      mv conf.d/* dist/conf.d
    fi

    # add logs configs
    if [ -n "${LOGS_CONFIG:-}" ]; then
      mkdir -p "${LOGS_CONFIG_DIR}"
      echo "creating logs config"
      ruby "${DATADOG_DIR}/scripts/create_logs_config.rb"
    fi

    # The yaml file requires the tags to be an array,
    # the conf file requires them to be comma separated only
    # so they must be grabbed separately
    sed -i "s~log_file: TRACE_LOG_FILE~log_file: ${DATADOG_DIR}/trace.log~" dist/datadog.yaml

    if [ -n "${DD_SKIP_SSL_VALIDATION:-}" ]; then
      sed -i "s~# skip_ssl_validation: no~skip_ssl_validation: yes~" dist/datadog.yaml
    fi

    # set logs, traces and metrics hostname to the VM hostname
    if [ "${DD_ENABLE_CHECKS}" != "true" ]; then
      sed -i "s~# enable_metadata_collection: true~enable_metadata_collection: false~" dist/datadog.yaml
      host "${CF_INSTANCE_IP:-}"
      if [ $? -eq 0 ]; then
          IFS=. read -a VM_HOSTNAME <<< $(host "${CF_INSTANCE_IP:-}" | awk '{print $5}')
          sed -i "s~# hostname: mymachine.mydomain~hostname: ${VM_HOSTNAME}~" dist/datadog.yaml
      fi
    else
      sed -i "s~# hostname: mymachine.mydomain~hostname: $(hostname)~" dist/datadog.yaml
    fi

    if [ -n "${DD_HTTP_PROXY:-}" ]; then
      sed -i "s~# proxy:~proxy:~" dist/datadog.yaml
      sed -i "s~#   http: HTTP_PROXY~  http: ${DD_HTTP_PROXY}~" dist/datadog.yaml
    else
      if [ -n "${HTTP_PROXY:-}" ]; then
        sed -i "s~# proxy:~proxy:~" dist/datadog.yaml
        sed -i "s~#   http: HTTP_PROXY~  http: ${HTTP_PROXY}~" dist/datadog.yaml
      fi
    fi
    if [ -n "${DD_HTTPS_PROXY:-}" ]; then
      sed -i "s~# proxy:~proxy:~" dist/datadog.yaml
      sed -i "s~#   https: HTTPS_PROXY~  https: ${DD_HTTPS_PROXY}~" dist/datadog.yaml
    else
      if [ -n "${HTTPS_PROXY:-}" ]; then
        sed -i "s~# proxy:~proxy:~" dist/datadog.yaml
        sed -i "s~#   https: HTTPS_PROXY~  https: ${HTTPS_PROXY}~" dist/datadog.yaml
      fi
    fi

    #Override default EXPVAR Port
    if [ -n "${DD_EXPVAR_PORT:-}" ]; then
      sed -i "s~# expvar_port: 5000~expvar_port: ${DD_EXPVAR_PORT}~" dist/datadog.yaml
    fi
    #Override default CMD Port
    if [ -n "${DD_CMD_PORT:-}" ]; then
      sed -i "s~# cmd_port: 5001~cmd_port: ${DD_CMD_PORT}~" dist/datadog.yaml
    fi

    # Create folder for storing PID files
    mkdir run

    if runs_core_agent; then
      export DD_LOG_FILE=${DATADOG_DIR}/agent.log
      export DD_IOT_HOST=false
      sed -i "s~log_file: AGENT_LOG_FILE~log_file: ${DD_LOG_FILE}~" dist/datadog.yaml
    else
      export DD_LOG_FILE=${DATADOG_DIR}/dogstatsd.log
      sed -i "s~log_file: AGENT_LOG_FILE~log_file: ${DD_LOG_FILE}~" dist/datadog.yaml
    fi
  popd

  # update datadog config
  ruby "${DATADOG_DIR}/scripts/update_datadog_config.rb"

  # mark the script as finished, useful to sync the update_agent_config script
  touch "${DATADOG_DIR}/.setup_completed"

}

start_datadog() {
  export DD_TAGS=$(ruby "${DATADOG_DIR}/scripts/get_tags.rb")

  pushd "${DATADOG_DIR}"
    export DD_LOG_FILE="${DATADOG_DIR}/dogstatsd.log"
    export DD_API_KEY
    export DD_DD_URL
    export DD_ENABLE_CHECKS="${DD_ENABLE_CHECKS:-false}"
    export DOCKER_DD_AGENT=yes
    export LOGS_CONFIG_DIR="${DATADOG_DIR}/dist/conf.d/logs.d"
    export LOGS_CONFIG

    if [ "${FIRST_RUN}" = "true" ]; then
      date +%s > "${DATADOG_DIR}/startup_time"
      echo "setting up datadog"
      setup_datadog
    else
      if [ -f  "${DATADOG_DIR}/.sourced_datadog_env" ]; then
        echo "sourcing .sourced_datadog_env file"
        safe_source "${DATADOG_DIR}/.sourced_datadog_env"
      elif [ -f  "${DATADOG_DIR}/.datadog_env" ]; then
        echo "sourcing .datadog_env file"
        safe_source "${DATADOG_DIR}/.datadog_env"
      fi
    fi

    if runs_core_agent; then
      if [ "${DD_LOGS_ENABLED:-}" = "true" ] && [ "${DD_LOGS_VALID_ENDPOINT:-}" = "false" ]; then
        echo "Log endpoint not valid"
      fi

      export DD_LOG_FILE="${DATADOG_DIR}/agent.log"
      export DD_IOT_HOST=false

      echo "Starting Datadog agent"
      if [ "${SUPPRESS_DD_AGENT_OUTPUT}" = "true" ]; then
        env -u DD_TAGS ./agent run --cfgpath dist/ --pidfile run/agent.pid > /dev/null 2>&1 &
      else
        env -u DD_TAGS ./agent run --cfgpath dist/ --pidfile run/agent.pid &
      fi
    else
      echo "Starting dogstatsd agent"
      export DD_LOG_FILE="${DATADOG_DIR}/dogstatsd.log"
      if [ "${SUPPRESS_DD_AGENT_OUTPUT}" = "true" ]; then
        env -u DD_TAGS ./dogstatsd start --cfgpath dist/datadog.yaml > /dev/null 2>&1 &
      else
        env -u DD_TAGS ./dogstatsd start --cfgpath dist/datadog.yaml &
      fi
      echo $! > run/dogstatsd.pid
    fi
    if [ "${FIRST_RUN}" = "true" ]; then
      echo "Starting trace agent"
      if [ "${SUPPRESS_DD_AGENT_OUTPUT}" = "true" ]; then
        env -u DD_TAGS ./trace-agent run --config dist/datadog.yaml --pidfile run/trace-agent.pid > /dev/null 2>&1 &
      else
        env -u DD_TAGS ./trace-agent run --config dist/datadog.yaml --pidfile run/trace-agent.pid &
      fi
      FIRST_RUN=false
    fi
  popd
}

stop_datadog() {
  pushd "${DATADOG_DIR}"
    if check_if_running "${AGENT_PIDFILE}" "${AGENT_CMD}"; then
      echo "Stopping agent process, pid: $(cat "${AGENT_PIDFILE}")"
      # first try to stop the agent so we don't lose data and then force it
      (./agent stop --cfgpath dist/) || true
      find_pid_kill_and_wait "${AGENT_CMD}" "${AGENT_PIDFILE}" 5 1 || true
      kill_and_wait "${AGENT_PIDFILE}" 5 1
    fi

    if check_if_running "${DOGSTATSD_PIDFILE}" "${DOGSTATSD_CMD}"; then
      echo "Stopping dogstatsd agent process, pid: $(cat "${DOGSTATSD_PIDFILE}")"
      kill_and_wait "${DOGSTATSD_PIDFILE}" 5 1
      find_pid_kill_and_wait "${DOGSTATSD_CMD}" "${DOGSTATSD_PIDFILE}" 5 1
    fi

    # Remove pidfiles even when the process was already dead: a crashed agent
    # leaves its pidfile behind, and while it is a zombie /proc/<pid> exists,
    # so the agent's WritePID refuses to start a new one.
    rm -f "${AGENT_PIDFILE}" "${DOGSTATSD_PIDFILE}"
  popd
}

monit_datadog() {
  trap 'monit_log "exiting with status $?"' EXIT
  local restart_delay=1
  local next_restart=0
  local last_restart=0

  while true; do
    # Sleep first: an agent backgrounded just before monit starts may not have
    # exec'd yet, and checking it then would start a duplicate.
    sleep 1
    if ! kill -0 $$ 2>/dev/null; then
      monit_log "main process exited, stopping agent"
      for pidfile in "${DATADOG_DIR}"/run/*; do
        kill "$(cat "${pidfile}")"
      done
      # A stale pidfile makes the last kill fail; that is not a monit failure.
      exit 0
    elif [ -f "${DATADOG_DIR}"/tags_updated ]; then
      monit_log "tags_updated found, stopping datadog agents"
      stop_datadog
      monit_log "tags_updated found, starting datadog agents"
      start_datadog
      monit_log "deleting tags_updated"
      rm -f "${DATADOG_DIR}"/tags_updated # TODO: check for race conditions
    elif ! datadog_is_running; then
      # Back off exponentially so an agent that keeps dying is not restarted
      # every second; reset once it has stayed up for MONIT_STABLE_PERIOD.
      if [ "$(date +%s)" -ge "${next_restart}" ]; then
        monit_log "datadog agent is not running, restarting it"
        stop_datadog
        start_datadog
        # Count the backoff from the end of the restart, so a slow
        # start_datadog does not shorten it.
        last_restart=$(date +%s)
        next_restart=$(( last_restart + restart_delay ))
        restart_delay=$(( restart_delay * 2 ))
        if [ "${restart_delay}" -gt "${MONIT_MAX_RESTART_DELAY}" ]; then
          restart_delay="${MONIT_MAX_RESTART_DELAY}"
        fi
      fi
    elif [ "${restart_delay}" -gt 1 ] && [ $(( $(date +%s) - last_restart )) -ge "${MONIT_STABLE_PERIOD}" ]; then
      restart_delay=1
    fi
  done
}

enable_apm_ssi() {
  echo "Enabling Single Step APM Instrumentation"

  PIP_CMD=""
  PYTHON_BUILDPACK_DIR=""
  NODEJS_BUILDPACK_DETECTED=""
  RUBY_BUILDPACK_DETECTED=""
  PHP_BUILDPACK_DETECTED=""

  # add all language buildpack bin folders to the PATH
  for dir in "${DEPS_DIR:-}"/*/; do
    dir="${dir%/}" # remove trailing slash
    if grep -q -E "name: (python|ruby|go|nodejs|java|php)" "$dir/config.yml" >/dev/null 2>&1; then
      buildpack_name=$(grep 'name:' $dir/config.yml | sed 's/name: //g')
      echo "Detected buildpack: $buildpack_name"

      if [ "$buildpack_name" = "python" ]; then
        PYTHON_BUILDPACK_DIR="$dir"
        # find the pip binary (pip, pip3, pip3.8, ...)
        if ls $dir/bin/pip* > /dev/null 2>&1; then
          PIP_CMD=$(basename $(ls $dir/bin/pip* | head -1))
        fi

      elif [ "$buildpack_name" = "nodejs" ]; then
        NODEJS_BUILDPACK_DETECTED="true"
      elif [ "$buildpack_name" = "ruby" ]; then
        RUBY_BUILDPACK_DETECTED="true"
      elif [ "$buildpack_name" = "php" ]; then
        PHP_BUILDPACK_DETECTED="true"
      fi
      export PATH=$PATH:$dir/bin
    fi
  done

  # python
  if [ "$PIP_CMD" != "" ]; then
    echo "detected pip command: $PIP_CMD"
    $PIP_CMD install ddtrace
    SITE_CUSTOMIZE_PATH=$(python -c "import ddtrace.bootstrap.sitecustomize as sc, os.path as op; print(op.abspath(op.dirname(sc.__file__)))")
    echo "copying sitecustomize.py"
    cp $SITE_CUSTOMIZE_PATH/sitecustomize.py $PYTHON_BUILDPACK_DIR
  fi

  # nodejs
  # Gate on the nodejs buildpack being detected, not just the presence of npm:
  # this buildpack installs its own Ruby (and may pick up other interpreters)
  # which leaves npm/gem on PATH for apps that don't use that language.
  if [ -n "$NODEJS_BUILDPACK_DETECTED" ] && which npm > /dev/null; then
    # nodejs version is <= 12
    if [ "$(node -v | cut -d '.' -f 1 | sed 's/v//g')" -le 12 ]; then
      npm install dd-trace@latest-node12
    else
      npm install dd-trace --save
    fi

    export NODE_OPTIONS=--require=dd-trace/init
  fi

  # ruby
  # Same gating rationale as nodejs above — `which gem` is always true on
  # cflinuxfs4 because this buildpack installs its own Ruby in bin/supply.
  if [ -n "$RUBY_BUILDPACK_DETECTED" ] && which gem > /dev/null; then
    gem install ddtrace
  fi

  # php
  # PHP lives at $HOME/php/bin/php once php_buildpack has staged the app — it
  # is not under DEPS_DIR. Install via datadog-setup.php in a subshell so a
  # network or installer failure cannot abort the rest of enable_apm_ssi /
  # main (matches the best-effort behavior of the other tracers above).
  if [ -n "$PHP_BUILDPACK_DETECTED" ]; then
    PHP_BIN=""
    # Prefer the php_buildpack-staged binary over PATH so PHPRC derivation
    # (below) lands at the runtime ini dir rather than a system PHP's.
    if [ -x "${HOME}/php/bin/php" ]; then
      PHP_BIN="${HOME}/php/bin/php"
    elif command -v php > /dev/null 2>&1; then
      PHP_BIN=$(command -v php)
    fi

    if [ -z "${PHP_BIN}" ]; then
      echo "PHP buildpack detected but no php binary found; skipping PHP SSI install"
    else
      echo "detected php binary: $PHP_BIN"
      DD_TRACE_PHP_VERSION="${DD_TRACE_PHP_VERSION:-1.19.2}"
      # .profile.d is sourced once per process (web + each sidecar). The web
      # process and any sidecars race here. We need three states, not two:
      #   - installing (lock dir held by the winner for the install duration)
      #   - installed  (success marker; the winner sets this when done)
      #   - failed     (no success marker after lock release)
      # Losers MUST block until the winner finishes, otherwise PHP-FPM in the
      # losing process exec()s before ddtrace.so is in place and runs without
      # the extension loaded.
      mkdir -p "${HOME}/.datadog"
      PHP_SSI_LOCK_DIR="${HOME}/.datadog/php-ssi.installing"
      PHP_SSI_DONE="${HOME}/.datadog/php-ssi.installed"
      PHP_SSI_WAIT_TIMEOUT=120

      if [ -f "${PHP_SSI_DONE}" ]; then
        echo "PHP SSI: tracer already installed; skipping"
      elif mkdir "${PHP_SSI_LOCK_DIR}" 2>/dev/null; then
        echo "Installing dd-library-php ${DD_TRACE_PHP_VERSION} via datadog-setup.php (php=${PHP_BIN})"
        if (
          set -e
          tmp=$(mktemp -d)
          trap 'rm -rf "$tmp"' EXIT
          # php_buildpack ships php.ini with @{HOME}/@{TMPDIR} placeholders that
          # its finalize_rewrite.sh substitutes at app start. We source before
          # that script, so run the rewrite ourselves; the later run is a no-op
          # once placeholders are gone.
          if [ -x "${HOME}/.bp/bin/rewrite" ] && command -v python3 > /dev/null 2>&1; then
            PYTHONPATH="${HOME}/.bp/lib" python3 "${HOME}/.bp/bin/rewrite" "${HOME}/php/etc"
          fi
          DD_SETUP_URL="https://github.com/DataDog/dd-trace-php/releases/download/${DD_TRACE_PHP_VERSION}/datadog-setup.php"
          echo "PHP SSI: fetching $DD_SETUP_URL"
          curl -fL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 60 \
            -o "$tmp/datadog-setup.php" \
            "$DD_SETUP_URL"
          PROFILING_FLAG=""
          if [ "${DD_PROFILING_ENABLED:-}" = "true" ]; then
            PROFILING_FLAG="--enable-profiling"
          fi
          # PHPRC points at the runtime php.ini so datadog-setup.php's `php -i`
          # discovery succeeds (php_buildpack bakes a build-time path into the
          # binary and leaves PHPRC unset). --install-dir picks a writable path
          # under the app home; the default /opt/datadog isn't writable as vcap.
          PHPRC="$(dirname "${PHP_BIN}")/../etc" \
            "${PHP_BIN}" "$tmp/datadog-setup.php" \
              --php-bin="${PHP_BIN}" \
              --install-dir="${HOME}/.datadog/dd-library-php" \
              $PROFILING_FLAG
        ); then
          touch "${PHP_SSI_DONE}"
        else
          echo "PHP SSI: install failed, app will start uninstrumented"
        fi
        rmdir "${PHP_SSI_LOCK_DIR}" 2>/dev/null
      else
        echo "PHP SSI: install in progress on another process; waiting up to ${PHP_SSI_WAIT_TIMEOUT}s"
        WAITED=0
        while [ -d "${PHP_SSI_LOCK_DIR}" ] && [ "${WAITED}" -lt "${PHP_SSI_WAIT_TIMEOUT}" ]; do
          sleep 1
          WAITED=$((WAITED + 1))
        done
        if [ -f "${PHP_SSI_DONE}" ]; then
          echo "PHP SSI: install completed by another process"
        else
          echo "PHP SSI: install did not complete within ${PHP_SSI_WAIT_TIMEOUT}s; app may start uninstrumented"
        fi
      fi
    fi
  fi
}

main() {
  if [ "${DD_APM_INSTRUMENTATION_ENABLED:-}" != "" ] && [ "${DD_APM_INSTRUMENTATION_ENABLED:-}" != "false" ]; then
    enable_apm_ssi
  fi

  if [ -z "${DD_API_KEY:-}" ]; then
    echo "Datadog API Key not set, not starting Datadog"
  else
    exec 9> "${LOCKFILE}" || exit 1
    if flock -x -n 9; then
      echo "starting datadog"
      start_datadog
      monit_datadog &
      exec 9>&-
    fi
  fi

  # wait for the trace agent startup
  if [ "${DD_WAIT_TRACE_AGENT:-}" = "true" ]; then
    timeout=120
    while ! nc -z localhost 8126 && [ $timeout -ge 0 ]; do
      echo "Waiting for the trace agent to start on 8126..."
      sleep 1
      timeout=$((timeout - 1))
    done
    if [ $timeout -ge 0 ]; then
        echo "Trace agent is listening for traces"
    else
        echo "Timed out waiting for the trace agent"
    fi
  fi
}
main "$@"
