#!/usr/bin/env bash
# © Broadcom. All Rights Reserved.
# The term "Broadcom" refers to Broadcom Inc. and/or its subsidiaries.
# SPDX-License-Identifier: Apache-2.0
#
# Run nimbus-ctl from the Nimbus worker image so no local install is needed.
#
#   ./hack/e2e/nimbus/nimbus-ctl.sh --testbed list -F json
#   ./hack/e2e/nimbus/nimbus-ctl.sh --lease 14 --fromNow --testbed extend-lease <name>
#
# Environment (all optional):
#   OKTA_USER            Nimbus user; exported as USER inside the container.
#   NIMBUS               Pod name, passed as NIMBUS.
#   NIMBUS_LOCATION      Datacenter (sc|wdc), passed as NIMBUS_LOCATION.
#   NIMBUS_CONFIG_FILE   Pod config file path (inside the container).
#   LOCAL                If set, mount /mts/git/nimbus{,-configs} from the host.
#   NIMBUS_CTL_IMAGE     Override the worker image.
#   NIMBUS_CTL_BIN       Bypass docker and exec this binary (used by tests).
#
# The image is run without -t unless stdin is a terminal; `docker run -it`
# fails in non-interactive shells (agents, CI, background jobs).

set -euo pipefail

IMAGE="${NIMBUS_CTL_IMAGE:-vmlib-docker-dev-local.packages.vcfd.broadcom.net/nimbus-core/nimbus-worker/nimbus-worker-ruby3:latest}"

if [[ -n "${NIMBUS_CTL_BIN:-}" ]]; then
    exec "${NIMBUS_CTL_BIN}" "$@"
fi

if ! command -v docker >/dev/null 2>&1; then
    echo "Error: docker is required to run nimbus-ctl" >&2
    exit 1
fi

tty_flag="-i"
if [[ -t 0 ]]; then
    tty_flag="-it"
fi

args=(run --rm --platform linux/amd64 "${tty_flag}")
args+=(-e "USER=${OKTA_USER:-${USER:-}}")
[[ -n "${NIMBUS:-}" ]] && args+=(-e "NIMBUS=${NIMBUS}")
[[ -n "${NIMBUS_LOCATION:-}" ]] && args+=(-e "NIMBUS_LOCATION=${NIMBUS_LOCATION}")
[[ -n "${NIMBUS_CONFIG_FILE:-}" ]] && args+=(-e "NIMBUS_CONFIG_FILE=${NIMBUS_CONFIG_FILE}")
if [[ -n "${LOCAL:-}" ]]; then
    args+=(-v /mts/git/nimbus-configs:/mts/git/nimbus-configs
           -v /mts/git/nimbus:/mts/git/nimbus)
fi
args+=("${IMAGE}" nimbus-ctl "$@")

exec docker "${args[@]}"
