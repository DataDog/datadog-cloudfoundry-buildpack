#!/usr/bin/env bash
# Unless explicitly stated otherwise all files in this repository are licensed under the Apache 2.0 License.
# This product includes software developed at Datadog (https://www.datadoghq.com/).
# Copyright 2022-Present Datadog, Inc.

# Stages a fake app with bin/supply inside a Cloud Foundry stack image, then runs
# the runtime script tests with the Ruby that bin/supply installed. Requires
# scripts/prepare.sh to have run so lib/ holds the embedded Ruby tarball.
#
# Usage: docker run --rm -v "$PWD:/buildpack:ro" cloudfoundry/cflinuxfs4 /buildpack/test/stack_test.sh

set -euo pipefail

BUILDPACK_DIR=$(cd "$(dirname "$0")/.." && pwd)
# Same layout as Cloud Foundry staging.
BUILD_DIR=/tmp/app
CACHE_DIR=/tmp/cache
DEPS_DIR=/home/vcap/deps
DEPS_IDX=0
RUBY="${DEPS_DIR}/${DEPS_IDX}/bin/ruby"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

if command -v ruby > /dev/null; then
  fail "stack has a system Ruby, so bin/supply would not install the embedded one"
fi

mkdir -p "${BUILD_DIR}" "${CACHE_DIR}" "${DEPS_DIR}/${DEPS_IDX}"

# bin/supply does not use `set -e` and exits 0 on most errors, so check its
# results explicitly instead of trusting its exit code.
DD_API_KEY=dummy DD_TAGS="env:ci,service:stack test" \
  "${BUILDPACK_DIR}/bin/supply" "${BUILD_DIR}" "${CACHE_DIR}" "${DEPS_DIR}" "${DEPS_IDX}"

[ -x "${RUBY}" ] || fail "bin/supply did not install the embedded Ruby at ${RUBY}"
"${RUBY}" -v

# The runtime scripts only need json, yaml and socket today. Load the native
# extensions too, so a Ruby built against libraries the stack lacks fails here.
"${RUBY}" -ropenssl -rfiddle -rpsych -rjson -rsocket -rzlib -e 'puts "native extensions: OK"'

grep -q "^export DD_TAGS='env:ci,service:stack test'$" "${BUILD_DIR}/.datadog/.datadog_env" \
  || fail "parse_env_vars.rb did not write DD_TAGS to .datadog_env"

"${RUBY}" "${BUILDPACK_DIR}/test/scripts_test.rb"
