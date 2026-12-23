#!/usr/bin/env bash
# © Broadcom. All Rights Reserved.
# The term "Broadcom" refers to Broadcom Inc. and/or its subsidiaries.
# SPDX-License-Identifier: Apache-2.0
#
# Registry of Nimbus testbeds authorized for E2E runs. Debug testbeds are
# never registered; only testbeds that are explicitly registered here may be
# locked for E2E, renewed automatically, or deployed to.
#
# State lives OUTSIDE the repo (per user, per machine):
#   ${VMOP_NIMBUS_HOME:-~/.config/vmop-nimbus}/testbeds/<name>.json  registry entry
#   ${VMOP_NIMBUS_HOME:-~/.config/vmop-nimbus}/locks/<name>/owner.json  lock
#
# Commands:
#   register <name> [--pod P] [--location L] [--testbed-info FILE] [--capability C]...
#                   [--force]         Authorize a testbed for E2E (validates it
#                                     exists in Nimbus and caches its expiry)
#   unregister <name>                 Remove a testbed from the registry
#   list                              Registered testbeds, expiry, lock holder
#   info <name>                       Full cached entry as JSON
#   refresh [<name>]                  Re-read expiry from Nimbus for one/all
#   lock <name> [--owner LABEL] [--ttl-hours N]
#                                     Take the lock, or extend it if this
#                                     session already holds it. Refusals show
#                                     the holder's owner, worktree, and age.
#   lock-info <name>                  Who holds the lock, from where, and since
#   unlock <name> [--force]           Release (owner only). --force resets an
#                                     abandoned lock and prints the displaced
#                                     holder. Expired locks are also reclaimed
#                                     automatically by the next lock.
#   set-version <name> KEY=VALUE...   Record deployed versions, e.g.
#                                     vm_operator_image=..., crds=...
#   renew-due [--dry-run]             Extend leases of testbeds inside the
#                                     renewal window (cron/launchd target)
#
# Renewal policy (Nimbus constraint: a lease can only be extended when it is
# within 1 week of expiring, and can be pushed out to at most 2 weeks from
# now). Tunables:
#   VMOP_NIMBUS_RENEW_WINDOW_DAYS  default 7   renew when remaining < this
#   VMOP_NIMBUS_RENEW_LEASE_DAYS   default 14  lease length requested, from now
#   VMOP_NIMBUS_LOCK_TTL_HOURS     default 4   default lock lifetime
#   VMOP_NIMBUS_SESSION            lock owner id (default: CLAUDE_CODE_SESSION_ID, else pid)
#   NIMBUS_CTL                     path to nimbus-ctl wrapper (default: sibling script)
#
# Expiry is read from the `lease` field of `nimbus-ctl --testbed list -F json`.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NIMBUS_HOME="${VMOP_NIMBUS_HOME:-${HOME}/.config/vmop-nimbus}"
TESTBEDS_DIR="${NIMBUS_HOME}/testbeds"
LOCKS_DIR="${NIMBUS_HOME}/locks"
RENEW_WINDOW_DAYS="${VMOP_NIMBUS_RENEW_WINDOW_DAYS:-7}"
RENEW_LEASE_DAYS="${VMOP_NIMBUS_RENEW_LEASE_DAYS:-14}"
DEFAULT_LOCK_TTL_HOURS="${VMOP_NIMBUS_LOCK_TTL_HOURS:-4}"
NIMBUS_CTL="${NIMBUS_CTL:-${SCRIPT_DIR}/nimbus-ctl.sh}"

_die()  { printf 'Error: %s\n' "$*" >&2; exit 1; }
_warn() { printf 'Warning: %s\n' "$*" >&2; }

# Owner identity must be stable across separate registry invocations, so
# lock and unlock from one agent session match. Claude Code exposes
# CLAUDE_CODE_SESSION_ID. A bare shell falls back to its pid, which only
# matches within that shell; set VMOP_NIMBUS_SESSION to pin it.
_session() {
    printf '%s' "${VMOP_NIMBUS_SESSION:-${CLAUDE_CODE_SESSION_ID:-pid$$}}"
}

_now() { date +%s; }

# Accepts epoch seconds or an ISO-8601 timestamp; prints epoch seconds.
_to_epoch() {
    local v="$1"
    if [[ "${v}" =~ ^[0-9]+$ ]]; then
        printf '%s' "${v}"
        return
    fi
    date -d "${v}" +%s 2>/dev/null \
        || python3 -c 'import datetime,sys
print(int(datetime.datetime.fromisoformat(sys.argv[1].replace("Z","+00:00")).timestamp()))' "${v}" \
        || _die "cannot parse timestamp: ${v}"
}

_fmt_epoch() { date -r "$1" '+%Y-%m-%d %H:%M %Z' 2>/dev/null || date -d "@$1" '+%Y-%m-%d %H:%M %Z'; }

_entry_file() { printf '%s/%s.json' "${TESTBEDS_DIR}" "$1"; }

_require_registered() {
    [[ -f "$(_entry_file "$1")" ]] || _die "testbed '$1' is not registered; run: testbed-registry.sh register $1"
}

# Reads a testbedInfo.json from a local path or an HTTP(S) URL. URL responses
# are cached under the registry home so later runs can read them offline.
_read_testbed_info() {
    local src="$1"
    if [[ "${src}" == http://* || "${src}" == https://* ]]; then
        local key cache
        key="$(printf '%s' "${src}" | shasum -a 256 | cut -c1-16)"
        cache="${NIMBUS_HOME}/info/${key}.json"
        mkdir -p "${NIMBUS_HOME}/info"
        curl -fsS -o "${cache}" "${src}" || _die "cannot fetch testbedInfo from ${src}"
        src="${cache}"
    fi
    jq -c . "${src}" || _die "testbedInfo is not valid JSON: ${src}"
}

# Pull the testbed's JSON object out of `nimbus-ctl --testbed list -F json`.
# Always scoped with --nimbus <pod>: an unscoped list scans every pod and is
# much slower.
_nimbus_testbed_json() {
    local name="$1" pod="$2" listing
    [[ -n "${pod}" ]] || _die "no pod recorded for '${name}'; register it with --pod or --testbed-info"
    listing="$("${NIMBUS_CTL}" --nimbus "${pod}" --testbed list -F json)" \
        || _die "nimbus-ctl --testbed list failed (is Okta auth valid?)"
    # nimbus-ctl prints a banner before the JSON; keep only the JSON part.
    listing="$(sed -n '/^{/,$p' <<< "${listing}")"
    # Shape: json_info -> <pod> -> <testbedID> -> {name, lease, ...}
    jq -c --arg n "${name}" '
        [.json_info // {} | .. | objects | select(has("name") and has("lease"))]
        | map(select(.name == $n))
        | first // empty' <<< "${listing}"
}

# Lease expiry, e.g. "2026-12-24 06:29:08 +0000" (verified against live output).
_extract_expiry() {
    jq -r '.lease // empty' <<< "$1"
}

_extract_expiry_epoch() {
    local raw
    raw="$(_extract_expiry "$1")"
    [[ -n "${raw}" ]] || _die "no lease expiry field found in nimbus output; check _extract_expiry"
    _to_epoch "${raw}"
}

cmd_register() {
    local name="${1:-}"; shift || true
    [[ -n "${name}" ]] || _die "usage: register <name> [--location L] [--testbed-info FILE] [--capability C]... [--force]"
    local location="" info_file="" force=false pod=""
    local -a caps=()
    while (($#)); do
        case "$1" in
            --pod)          pod="$2"; shift 2 ;;
            --location)     location="$2"; shift 2 ;;
            --testbed-info) info_file="$2"; shift 2 ;;
            --capability)   caps+=("$2"); shift 2 ;;
            --force)        force=true; shift ;;
            *) _die "unknown option: $1" ;;
        esac
    done

    local entry_file; entry_file="$(_entry_file "${name}")"
    if [[ -f "${entry_file}" && "${force}" != true ]]; then
        _die "'${name}' already registered (use --force to overwrite)"
    fi

    # Pod, location, and testbed ID come from testbedInfo.json when provided.
    # --pod overrides the pod from testbedInfo.
    local testbed_id="" info_name=""
    if [[ -n "${info_file}" ]]; then
        local info; info="$(_read_testbed_info "${info_file}")"
        info_name="$(jq -r '.name // empty' <<< "${info}")"
        [[ -z "${location}" ]] && location="$(jq -r '.nimbusLocation // empty' <<< "${info}")"
        [[ -z "${pod}" ]] && pod="$(jq -r '.podname // empty' <<< "${info}")"
        testbed_id="$(jq -r '.testbedID // empty' <<< "${info}")"
        if [[ -n "${info_name}" && "${info_name}" != "${name}" ]]; then
            _warn "testbedInfo name '${info_name}' differs from registered name '${name}'"
        fi
    fi

    local json; json="$(_nimbus_testbed_json "${name}" "${pod}")"
    [[ -n "${json}" ]] || _die "testbed '${name}' not found in pod '${pod}'; refusing to register a non-existent testbed"

    local expiry; expiry="$(_extract_expiry_epoch "${json}")"
    local caps_json; caps_json="$(printf '%s\n' "${caps[@]:-}" | jq -R . | jq -sc 'map(select(. != ""))')"

    mkdir -p "${TESTBEDS_DIR}"
    local tmp; tmp="$(mktemp "${TESTBEDS_DIR}/.tmp.XXXXXX")"
    jq -n \
        --arg name "${name}" \
        --arg location "${location}" \
        --arg pod "${pod}" \
        --arg testbed_id "${testbed_id}" \
        --arg info "${info_file}" \
        --argjson expires "${expiry}" \
        --argjson caps "${caps_json}" \
        --argjson registered "$(_now)" \
        '{name:$name, location:$location, pod:$pod, testbed_id:$testbed_id,
          testbed_info:$info, expires_at:$expires, capabilities:$caps,
          versions:{}, registered_at:$registered, authorized:true}' > "${tmp}"
    mv "${tmp}" "${entry_file}"
    printf 'Registered %s (expires %s)\n' "${name}" "$(_fmt_epoch "${expiry}")"
}

cmd_unregister() {
    local name="$1"
    _require_registered "${name}"
    [[ -d "${LOCKS_DIR}/${name}" ]] && _die "'${name}' is locked; unlock it first"
    rm -f "$(_entry_file "${name}")"
    printf 'Unregistered %s\n' "${name}"
}

cmd_list() {
    mkdir -p "${TESTBEDS_DIR}"
    local f name exp lock_note
    printf '%-28s %-18s %-10s %s\n' NAME EXPIRES LOCK CAPABILITIES
    for f in "${TESTBEDS_DIR}"/*.json; do
        [[ -e "${f}" ]] || { echo "(no testbeds registered)"; return 0; }
        name="$(jq -r .name "${f}")"
        exp="$(_fmt_epoch "$(jq -r .expires_at "${f}")")"
        lock_note="free"
        if [[ -f "${LOCKS_DIR}/${name}/owner.json" ]]; then
            lock_note="$(jq -r '.session' "${LOCKS_DIR}/${name}/owner.json")"
        fi
        printf '%-28s %-18s %-10s %s\n' "${name}" "${exp}" "${lock_note}" \
            "$(jq -r '.capabilities | join(",")' "${f}")"
    done
}

cmd_info() {
    _require_registered "$1"
    jq . "$(_entry_file "$1")"
}

cmd_refresh() {
    local target="${1:-}" f name json
    for f in "${TESTBEDS_DIR}"/*.json; do
        [[ -e "${f}" ]] || return 0
        name="$(jq -r .name "${f}")"
        if [[ -n "${target}" && "${target}" != "${name}" ]]; then
            continue
        fi
        json="$(_nimbus_testbed_json "${name}" "$(jq -r '.pod // empty' "${f}")")"
        if [[ -z "${json}" ]]; then
            _warn "${name} no longer exists in Nimbus"
            continue
        fi
        jq --argjson e "$(_extract_expiry_epoch "${json}")" '.expires_at=$e' "${f}" > "${f}.tmp" && mv "${f}.tmp" "${f}"
        printf '%s expires %s\n' "${name}" "$(_fmt_epoch "$(jq -r .expires_at "${f}")")"
    done
}

# Who is asking: a label for the service or task, plus where it runs. Stored
# in the lock so anyone who finds it locked knows whom to ask.
_owner_context() {
    local top branch
    top="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
    branch="$(git branch --show-current 2>/dev/null || true)"
    jq -n --arg wt "${top}" --arg br "${branch}" --arg host "$(hostname -s)" \
        '{worktree:$wt, branch:$br, host:$host}'
}

# Human-readable description of a lock file.
_describe_lock() {
    local f="$1" now; now="$(_now)"
    jq -r --argjson now "${now}" '
        "owner:    \(.owner // "unknown")",
        "session:  \(.session)",
        "worktree: \(.worktree // "unknown") (\(.branch // "no branch"))",
        "host:     \(.host // "unknown")",
        "acquired: \(.acquired_at)",
        "expires:  \(.expires_at)",
        "age:      \((($now - .acquired_at) / 60) | floor) min"' "${f}" \
    | while IFS= read -r line; do
        case "${line}" in
            acquired:*|expires:*) printf '%s %s\n' "${line%%:*}:" "$(_fmt_epoch "${line##* }")" ;;
            *) printf '%s\n' "${line}" ;;
        esac
      done
}

cmd_lock() {
    local name="$1"; shift
    local ttl_hours="${DEFAULT_LOCK_TTL_HOURS}" owner=""
    while (($#)); do
        case "$1" in
            --ttl-hours) ttl_hours="$2"; shift 2 ;;
            --owner)     owner="$2"; shift 2 ;;
            *) _die "unknown option: $1" ;;
        esac
    done
    _require_registered "${name}"
    mkdir -p "${LOCKS_DIR}"

    local dir="${LOCKS_DIR}/${name}" now session ctx
    now="$(_now)"; session="$(_session)"
    [[ -n "${owner}" ]] || owner="$(basename "$(git rev-parse --show-toplevel 2>/dev/null || pwd)")"
    ctx="$(_owner_context)"

    if ! mkdir "${dir}" 2>/dev/null; then
        local holder expires
        holder="$(jq -r .session "${dir}/owner.json" 2>/dev/null || echo unknown)"
        expires="$(jq -r .expires_at "${dir}/owner.json" 2>/dev/null || echo 0)"
        if [[ "${holder}" == "${session}" ]]; then
            # Same session asking again: extend the lease instead of failing.
            jq --argjson exp "$((now + ttl_hours * 3600))" '.expires_at=$exp' \
                "${dir}/owner.json" > "${dir}/owner.json.tmp" && mv "${dir}/owner.json.tmp" "${dir}/owner.json"
            printf 'Lock held by this session; extended until %s\n' "$(_fmt_epoch "$((now + ttl_hours * 3600))")"
            return 0
        fi
        if (( now < expires )); then
            _warn "'${name}' is locked:"
            _describe_lock "${dir}/owner.json" >&2
            _die "wait for release, or ask the owner. Reset only if it is abandoned: unlock ${name} --force"
        fi
        _warn "stale lock held by ${holder} (expired $(_fmt_epoch "${expires}")); taking over"
        rm -rf "${dir}"
        mkdir "${dir}" 2>/dev/null || _die "lost lock race for '${name}'; retry"
    fi

    jq -n --arg s "${session}" --arg o "${owner}" --argjson ctx "${ctx}" \
        --argjson now "${now}" --argjson exp "$((now + ttl_hours * 3600))" \
        '{session:$s, owner:$o, worktree:$ctx.worktree, branch:$ctx.branch, host:$ctx.host,
          acquired_at:$now, expires_at:$exp}' > "${dir}/owner.json"
    printf 'Locked %s as "%s" until %s\n' "${name}" "${owner}" "$(_fmt_epoch "$((now + ttl_hours * 3600))")"
}

cmd_lock_info() {
    local name="$1"
    if [[ ! -f "${LOCKS_DIR}/${name}/owner.json" ]]; then
        echo "'${name}' is not locked"
        return 0
    fi
    _describe_lock "${LOCKS_DIR}/${name}/owner.json"
}

cmd_unlock() {
    local name="$1" force="${2:-}"
    local dir="${LOCKS_DIR}/${name}"
    [[ -d "${dir}" ]] || { echo "'${name}' is not locked"; return 0; }
    local holder; holder="$(jq -r .session "${dir}/owner.json" 2>/dev/null || echo unknown)"
    if [[ "${holder}" != "$(_session)" && "${force}" != "--force" ]]; then
        _die "'${name}' is held by ${holder}; use --force to release anyway"
    fi
    if [[ "${holder}" != "$(_session)" ]]; then
        # Forced release: record who was displaced so it is visible in the log.
        _warn "force-releasing lock held by:"
        _describe_lock "${dir}/owner.json" >&2
    fi
    rm -rf "${dir}"
    printf 'Unlocked %s\n' "${name}"
}

cmd_set_version() {
    local name="$1"; shift
    _require_registered "${name}"
    local f; f="$(_entry_file "${name}")"
    local kv key val
    for kv in "$@"; do
        key="${kv%%=*}"; val="${kv#*=}"
        [[ "${key}" != "${kv}" ]] || _die "expected KEY=VALUE, got: ${kv}"
        jq --arg k "${key}" --arg v "${val}" '.versions[$k]=$v' "${f}" > "${f}.tmp" && mv "${f}.tmp" "${f}"
    done
    jq -c .versions "${f}"
}

# Extends leases for testbeds inside the renewal window. Safe to run often:
# a testbed outside the window is left alone, and a failed extension is
# reported and retried on the next run.
cmd_renew_due() {
    local dry_run=false
    [[ "${1:-}" == "--dry-run" ]] && dry_run=true
    mkdir -p "${TESTBEDS_DIR}"
    local f name pod json now remaining_days rc=0
    now="$(_now)"
    for f in "${TESTBEDS_DIR}"/*.json; do
        [[ -e "${f}" ]] || { echo "No registered testbeds"; return 0; }
        name="$(jq -r .name "${f}")"
        pod="$(jq -r '.pod // empty' "${f}")"
        json="$(_nimbus_testbed_json "${name}" "${pod}")"
        if [[ -z "${json}" ]]; then
            _warn "${name} not found in Nimbus; skipping"
            rc=1
            continue
        fi
        local exp; exp="$(_extract_expiry_epoch "${json}")"
        jq --argjson e "${exp}" '.expires_at=$e' "${f}" > "${f}.tmp" && mv "${f}.tmp" "${f}"
        remaining_days=$(( (exp - now) / 86400 ))
        if (( exp - now >= RENEW_WINDOW_DAYS * 86400 )); then
            printf '%s: %s days left, outside %s-day window; skip\n' "${name}" "${remaining_days}" "${RENEW_WINDOW_DAYS}"
            continue
        fi
        if [[ "${dry_run}" == true ]]; then
            printf '%s: %s days left; would extend to %s days from now\n' "${name}" "${remaining_days}" "${RENEW_LEASE_DAYS}"
            continue
        fi
        if "${NIMBUS_CTL}" --nimbus "${pod}" --lease "${RENEW_LEASE_DAYS}" --fromNow --testbed extend-lease "${name}"; then
            printf '%s: extended to %s days from now\n' "${name}" "${RENEW_LEASE_DAYS}"
        else
            _warn "${name}: lease extension failed; will retry on next run"
            rc=1
        fi
    done
    return "${rc}"
}

usage() {
    sed -n '/^# Commands:/,/^# Renewal policy/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

main() {
    local cmd="${1:-}"; shift || true
    case "${cmd}" in
        register)    cmd_register "$@" ;;
        unregister)  cmd_unregister "${1:?name required}" ;;
        list)        cmd_list ;;
        info)        cmd_info "${1:?name required}" ;;
        refresh)     cmd_refresh "${1:-}" ;;
        lock)        cmd_lock "${1:?name required}" "${@:2}" ;;
        lock-info)   cmd_lock_info "${1:?name required}" ;;
        unlock)      cmd_unlock "${1:?name required}" "${2:-}" ;;
        set-version) cmd_set_version "${1:?name required}" "${@:2}" ;;
        renew-due)   cmd_renew_due "${1:-}" ;;
        ""|-h|--help|help) usage ;;
        *) _die "unknown command: ${cmd} (see --help)" ;;
    esac
}

main "$@"
