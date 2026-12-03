#!/bin/bash
# klipper.sh — Klipper Ecosystem. Discovered values are validated by
# identity and constrained under $HOME; env overrides bypass validation
# (trusted, same class as $repo_url in git.sh) — see spec.

moonraker_query() {
    local endpoint="$1"
    if [ -n "${MOONRAKER_API_KEY:-}" ]; then
        # The key goes through curl's stdin, so it stays out of the process list.
        printf 'header = "X-Api-Key: %s"\n' "$MOONRAKER_API_KEY" |
            curl -fsS --max-time 8 --max-filesize 1048576 -K - "${MOONRAKER_HOST:-http://localhost:7125}${endpoint}"
    else
        curl -fsS --max-time 8 --max-filesize 1048576 "${MOONRAKER_HOST:-http://localhost:7125}${endpoint}"
    fi
}

_kpi_klipper_home() {
    if [ -z "${HOME:-}" ]; then
        die "discover_klipper_env: \$HOME is unset"
    fi
    # GNU realpath accepts a missing last component, so check existence first.
    if [ ! -d "$HOME" ]; then
        die "discover_klipper_env: \$HOME does not resolve to a real directory: $HOME"
    fi
    realpath "$HOME" 2>/dev/null || die "discover_klipper_env: \$HOME does not resolve to a real directory: $HOME"
}

_kpi_under_home() {
    # $1: candidate path, $2: canonical $HOME
    local candidate="$1" home="$2" resolved
    resolved="$(realpath "$candidate" 2>/dev/null)" || return 1
    case "$resolved/" in
        "$home/"*) return 0 ;;
        *) return 1 ;;
    esac
}

discover_klipper_env() {
    local home
    # _kpi_klipper_home's own die() only exits the command-substitution
    # subshell it runs in — an unguarded assignment here would let
    # discover_klipper_env continue with an empty $home instead of
    # actually stopping, defeating the "invalid $HOME is a hard stop"
    # contract from the spec.
    home="$(_kpi_klipper_home)" || die "discover_klipper_env: cannot determine \$HOME"

    local host_was_set=0
    [ -n "${MOONRAKER_HOST:-}" ] && host_was_set=1
    : "${MOONRAKER_HOST:=http://localhost:7125}"
    if [ "$host_was_set" -eq 1 ] && [ "$MOONRAKER_HOST" != "http://localhost:7125" ]; then
        log "MOONRAKER_HOST overridden to a non-default host — discovery will trust that host's response"
    fi

    local info=""
    local query_err=""
    # curl -fsS prints nothing on success, so the captured text is the
    # response body on success and curl's error message on failure.
    if ! info="$(moonraker_query /printer/info 2>&1)"; then
        query_err="$info"
        log "discover_klipper_env: could not query ${MOONRAKER_HOST}/printer/info (${query_err}); Moonraker may be down, or Klippy may not be running. Falling back to hardcoded defaults"
        info=""
    fi

    if [ -z "${KLIPPER_PATH:-}" ]; then
        local candidate
        # `|| true`: this is a plain assignment, not part of an if/&&/||
        # list, so under a consumer's `set -e` a nonzero json_get (missing
        # key — the normal case when Moonraker has no klipper_path) would
        # otherwise abort the whole installer instead of falling back.
        candidate="$(printf '%s' "$info" | json_get result klipper_path 2>/dev/null)" || true
        if [ -n "$candidate" ] && _kpi_under_home "$candidate" "$home" && [ -f "$candidate/klippy/klippy.py" ]; then
            KLIPPER_PATH="$candidate"
        else
            log "discover_klipper_env: no usable klipper_path from Moonraker, falling back to default"
            KLIPPER_PATH="${HOME}/klipper"
        fi
    fi

    if [ -z "${KLIPPY_PYTHON:-}" ]; then
        local candidate
        candidate="$(printf '%s' "$info" | json_get result python_path 2>/dev/null)" || true
        if [ -n "$candidate" ] && _kpi_under_home "$candidate" "$home" \
            && [ -x "$candidate" ] \
            && [ "$("$candidate" -c 'import sys; print(sys.version_info[0])' 2>/dev/null)" = "3" ]; then
            KLIPPY_PYTHON="$candidate"
        else
            log "discover_klipper_env: no usable python_path from Moonraker, falling back to default"
            KLIPPY_PYTHON="${HOME}/klippy-env/bin/python"
        fi
    fi

    if [ -z "${KLIPPER_PLUGINS_PATH:-}" ]; then
        if [ -d "${KLIPPER_PATH}/klippy/plugins" ]; then
            KLIPPER_PLUGINS_PATH="${KLIPPER_PATH}/klippy/plugins"
        else
            KLIPPER_PLUGINS_PATH="${KLIPPER_PATH}/klippy/extras"
        fi
    fi

    if [ -z "${MOONRAKER_CONFIG:-}" ]; then
        if [ -f "${HOME}/printer_data/config/moonraker.conf" ]; then
            MOONRAKER_CONFIG="${HOME}/printer_data/config/moonraker.conf"
        else
            MOONRAKER_CONFIG="${HOME}/klipper_config/moonraker.conf"
        fi
    fi
}

# Returns 0 when Klipper reports standby, complete, cancelled or error.
# Returns 2 when Moonraker answers but Klippy is not ready, so no
# print can be running; the reason is logged. Returns 1 in every other
# case (printing, paused, unknown state, Moonraker unreachable), so a
# caller that only tests for success stays fail-closed.
check_no_active_print() {
    local state
    # `|| true`: a plain assignment, not part of an if/&&/|| list — an
    # unreachable Moonraker or a missing field must not abort a
    # consumer's set -e script here (the documented "unreachable -> 1"
    # outcome needs to be reached, not skipped by an early script exit).
    state="$(moonraker_query "/printer/objects/query?print_stats=state" 2>/dev/null | json_get result status print_stats state 2>/dev/null)" || true
    case "$state" in
        standby | complete | cancelled | error) return 0 ;;
        "") ;;
        *) return 1 ;;
    esac

    # No state: find out why. /server/info answers even while Klippy is
    # down, unlike the printer endpoints, which return 503.
    local info rc=0 connected klippy_state
    info="$(moonraker_query /server/info 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ]; then
        log "check_no_active_print: Moonraker did not answer at ${MOONRAKER_HOST:-http://localhost:7125}/server/info: ${info}"
        return 1
    fi
    connected="$(printf '%s' "$info" | json_get result klippy_connected 2>/dev/null)" || true
    klippy_state="$(printf '%s' "$info" | json_get result klippy_state 2>/dev/null)" || true
    # print_stats only exists once Klippy is ready, so any other state
    # (disconnected, startup, error, shutdown) means nothing is printing.
    if [ "$connected" = "false" ] || { [ -n "$klippy_state" ] && [ "$klippy_state" != "ready" ]; }; then
        log "check_no_active_print: Moonraker is up but Klippy is not ready (klippy_state: ${klippy_state:-unknown}), so no print can be running"
        return 2
    fi
    log "check_no_active_print: could not read the print state (klippy_state: ${klippy_state:-unknown})"
    return 1
}
