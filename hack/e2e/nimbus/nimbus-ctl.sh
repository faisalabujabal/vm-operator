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
#   NIMBUS_JWT_ACCESS_TOKEN  Access token for Nimbus. If unset, it is fetched
#                        from NIMBUS_TOKEN_URL using NIMBUS_BEARER_TOKEN and
#                        NIMBUS_REFRESH_TOKEN (the refresh-token grant).
#
# The image is run without -t unless stdin is a terminal; `docker run -it`
# fails in non-interactive shells (agents, CI, background jobs).

set -euo pipefail

IMAGE="${NIMBUS_CTL_IMAGE:-vmlib-docker-dev-local.packages.vcfd.broadcom.net/nimbus-core/nimbus-worker/nimbus-worker-ruby3:latest}"

if ! command -v docker >/dev/null 2>&1; then
    echo "Error: docker is required to run nimbus-ctl" >&2
    exit 1
fi

# nimbus-ctl needs NIMBUS_JWT_ACCESS_TOKEN. If it is not already set, exchange
# the refresh token for one. The bearer and refresh tokens are passed to curl
# through a config fd and a form body, so they never appear in argv. The
# access token is exported and passed to docker by name only.
ensure_jwt() {
    if [[ -n "${NIMBUS_JWT_ACCESS_TOKEN:-}" ]]; then
        return 0
    fi
    if [[ -z "${NIMBUS_BEARER_TOKEN:-}" || -z "${NIMBUS_REFRESH_TOKEN:-}" ]]; then
        echo "Error: set NIMBUS_JWT_ACCESS_TOKEN, or NIMBUS_BEARER_TOKEN and NIMBUS_REFRESH_TOKEN" >&2
        exit 1
    fi
    local body token
    body="$(curl -sS -X POST "${NIMBUS_TOKEN_URL:-https://mylogin.broadcom.com/default/oauth2/v1/token}" \
        -H 'accept: application/json' \
        -H 'content-type: application/x-www-form-urlencoded' \
        -K <(printf 'header = "authorization: Basic %s"\n' "${NIMBUS_BEARER_TOKEN}") \
        --data-urlencode 'grant_type=refresh_token' \
        --data-urlencode "refresh_token=${NIMBUS_REFRESH_TOKEN}")" \
        || { echo "Error: token request failed (network or TLS)" >&2; exit 1; }
    token="$(jq -r '.access_token // empty' <<< "${body}" 2>/dev/null || true)"
    if [[ -z "${token}" ]]; then
        # Print only the error fields; never the body, which may echo tokens.
        echo "Error: no access_token in response: $(jq -r '.error // "unknown"' <<< "${body}" 2>/dev/null || echo unparseable)" >&2
        exit 1
    fi
    NIMBUS_JWT_ACCESS_TOKEN="${token}"
    export NIMBUS_JWT_ACCESS_TOKEN
}
ensure_jwt

if [[ -n "${NIMBUS_CTL_BIN:-}" ]]; then
    exec "${NIMBUS_CTL_BIN}" "$@"
fi

tty_flag="-i"
if [[ -t 0 ]]; then
    tty_flag="-it"
fi

args=(run --rm --platform linux/amd64 "${tty_flag}")
args+=(-e "USER=${OKTA_USER:-${USER:-}}" -e NIMBUS_JWT_ACCESS_TOKEN)
[[ -n "${NIMBUS:-}" ]] && args+=(-e "NIMBUS=${NIMBUS}")
[[ -n "${NIMBUS_LOCATION:-}" ]] && args+=(-e "NIMBUS_LOCATION=${NIMBUS_LOCATION}")
[[ -n "${NIMBUS_CONFIG_FILE:-}" ]] && args+=(-e "NIMBUS_CONFIG_FILE=${NIMBUS_CONFIG_FILE}")
if [[ -n "${LOCAL:-}" ]]; then
    args+=(-v /mts/git/nimbus-configs:/mts/git/nimbus-configs
           -v /mts/git/nimbus:/mts/git/nimbus)
fi
args+=("${IMAGE}" nimbus-ctl "$@")

exec docker "${args[@]}"
