#!/usr/bin/env bash

set -euxo pipefail

SRCDIR=$(pwd)

DOWNLOAD_BASE_URL="https://s3.amazonaws.com/apt.datadoghq.com/pool/d/da/datadog-"
TRACEAGENT_DOWNLOAD_URL=${DOWNLOAD_BASE_URL}"agent_"
IOT_AGENT_DOWNLOAD_URL=${DOWNLOAD_BASE_URL}"iot-agent_"
DOGSTATSD_DOWNLOAD_URL=${DOWNLOAD_BASE_URL}"dogstatsd_"
DOWNLOAD_URL_TAIL="-1_amd64.deb"

AGENT_DEFAULT_VERSION="7.80.4"
VERSION=${VERSION:-${AGENT_DEFAULT_VERSION}}

# Cloud Foundry's cflinuxfs4 build; also runs on cflinuxfs5. Only installed on
# stacks without a system Ruby. Values from cloudfoundry/ruby-buildpack manifest.yml.
RUBY_VERSION="3.4.13"
RUBY_DOWNLOAD_URL="https://buildpacks.cloudfoundry.org/dependencies/ruby/ruby_${RUBY_VERSION}_linux_x64_cflinuxfs4_afbd80f4.tgz"
RUBY_SHA256="afbd80f4bae47eb4bfc696cfd9caa4f27616d7dcaeb044e7dd32f6e8a774582d"
RUBY_TARBALL="${SRCDIR}/lib/ruby_${RUBY_VERSION}.tgz"

TMPDIR=$(mktemp -d)


function download_trace_agent() {
  local trace_version="${1:-${AGENT_DEFAULT_VERSION}}"
  local trace_agent_download_url="${TRACEAGENT_DOWNLOAD_URL}${trace_version}${DOWNLOAD_URL_TAIL}"

  curl -L ${trace_agent_download_url} -o $TMPDIR/datadog-agent.deb
  pushd ${TMPDIR}
    dpkg -x datadog-agent.deb .
  popd
  cp ${TMPDIR}/opt/datadog-agent/embedded/bin/trace-agent ${SRCDIR}/lib/trace-agent
}

function download_iot_agent() {
  local iot_version="${1:-${AGENT_DEFAULT_VERSION}}"
  local iot_agent_download_url="${IOT_AGENT_DOWNLOAD_URL}${iot_version}${DOWNLOAD_URL_TAIL}"

  curl -L ${iot_agent_download_url} -o $TMPDIR/datadog-iot-agent.deb
  pushd ${TMPDIR}
    dpkg -x datadog-iot-agent.deb .
  popd
  cp ${TMPDIR}/opt/datadog-agent/bin/agent/agent ${SRCDIR}/lib/agent
}

function download_dogstatsd() {
  local dogstatsd_version="${1:-${AGENT_DEFAULT_VERSION}}"
  local dogstatsd_download_url="${DOGSTATSD_DOWNLOAD_URL}${dogstatsd_version}${DOWNLOAD_URL_TAIL}"

  mkdir -p ${TMPDIR}
  curl -L ${dogstatsd_download_url} -o $TMPDIR/dogstatsd.deb
  pushd ${TMPDIR}
    dpkg -x dogstatsd.deb .
  popd
  cp ${TMPDIR}/opt/datadog-dogstatsd/bin/dogstatsd ${SRCDIR}/lib/dogstatsd
}

function download_ruby() {
  # Verify before moving into lib/, so build.sh can never zip a bad tarball.
  local tarball="${TMPDIR}/ruby.tgz"
  curl -fLS "${RUBY_DOWNLOAD_URL}" -o "${tarball}"
  echo "${RUBY_SHA256}  ${tarball}" | shasum -a 256 -c -
  mv "${tarball}" "${RUBY_TARBALL}"
}

function cleanup() {
  rm -rf ${TMPDIR}
}

function main() {
  trap cleanup EXIT

  DOWNLOAD=${REFRESH_ASSETS:-"false"}

  if [ ! -f ${SRCDIR}/lib/dogstatsd ] || [ ! -f ${SRCDIR}/lib/trace-agent ]; then
    DOWNLOAD="true"
  elif [ ! -f ${SRCDIR}/lib/agent ]; then
    DOWNLOAD="true"
  fi

  if [ -n "${DOWNLOAD}" ]; then
    # Delete the old ones
    rm -f ${SRCDIR}/lib/agent
    rm -f ${SRCDIR}/lib/dogstatsd
    rm -f ${SRCDIR}/lib/trace-agent
    rm -f ${SRCDIR}/lib/ruby_*.tgz

    # Download the new ones
    download_trace_agent ${VERSION}
    chmod +x ${SRCDIR}/lib/trace-agent

    download_iot_agent ${VERSION}
    chmod +x ${SRCDIR}/lib/agent

    download_dogstatsd ${VERSION}
    chmod +x ${SRCDIR}/lib/dogstatsd

    download_ruby
  fi
}


main
