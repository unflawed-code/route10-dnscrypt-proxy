#!/bin/ash
# Route10 DNSCrypt-Proxy watchdog.
# Repairs the proxy and dnsmasq cutover after a crash or a firmware reset.

set -u

SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ -n "${WATCHDOG_PROJECT_DIR:-}" ]; then
    PROJECT_DIR="$WATCHDOG_PROJECT_DIR"
elif [ "$(basename "$SELF_DIR")" = "scripts" ]; then
    PROJECT_DIR="$(dirname "$SELF_DIR")"
else
    PROJECT_DIR="$SELF_DIR"
fi
SCRIPT_DIR="$PROJECT_DIR"
ASH_BIN="${WATCHDOG_ASH_BIN:-/bin/ash}"
PORT="${WATCHDOG_PORT:-5059}"
WATCHDOG_LOG="${WATCHDOG_LOG:-/var/log/dnscrypt-proxy-watchdog.log}"
START_LOCK_PID_FILE="${WATCHDOG_START_LOCK_PID_FILE:-/tmp/dnscrypt-proxy/start.lock/pid}"
WATCHDOG_LOCK_DIR="${WATCHDOG_LOCK_DIR:-/tmp/dnscrypt-proxy/watchdog.lock}"
STATE_DIR="${WATCHDOG_STATE_DIR:-/tmp/dnscrypt-proxy/watchdog-state}"
DNS_CHECK_INTERVAL="${WATCHDOG_DNS_CHECK_INTERVAL:-300}"
DNS_RETRY_INTERVAL="${WATCHDOG_DNS_RETRY_INTERVAL:-60}"
ACTION_COOLDOWN="${WATCHDOG_ACTION_COOLDOWN:-300}"
LAST_DNS_CHECK_FILE="$STATE_DIR/last-dns-check"
DNS_FAILURES_FILE="$STATE_DIR/dns-failures"
LAST_ACTION_FILE="$STATE_DIR/last-action"

now_epoch() {
    date '+%s' 2>/dev/null || echo 0
}

read_number() {
    local file="$1"
    local default="${2:-0}"
    local value

    value="$(cat "$file" 2>/dev/null || true)"
    case "$value" in
        ''|*[!0-9]*) printf '%s' "$default" ;;
        *) printf '%s' "$value" ;;
    esac
}

write_number() {
    printf '%s\n' "$2" > "$1" 2>/dev/null || true
}

log_watchdog() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] watchdog: $*"
    echo "$msg"
    echo "$msg" >> "$WATCHDOG_LOG" 2>/dev/null || true
    logger -t dnscrypt-watchdog "$*" 2>/dev/null || true
}

release_watchdog_lock() {
    if [ -d "$WATCHDOG_LOCK_DIR" ] && [ "$(cat "$WATCHDOG_LOCK_DIR/pid" 2>/dev/null || true)" = "$$" ]; then
        rm -rf "$WATCHDOG_LOCK_DIR" 2>/dev/null || true
    fi
}

acquire_watchdog_lock() {
    mkdir -p "$(dirname "$WATCHDOG_LOCK_DIR")" 2>/dev/null || true
    if mkdir "$WATCHDOG_LOCK_DIR" 2>/dev/null; then
        echo "$$" > "$WATCHDOG_LOCK_DIR/pid" 2>/dev/null || true
        trap 'release_watchdog_lock' EXIT INT TERM
        return 0
    fi

    local lock_pid
    lock_pid="$(cat "$WATCHDOG_LOCK_DIR/pid" 2>/dev/null || true)"
    if [ -n "$lock_pid" ] && kill -0 "$lock_pid" 2>/dev/null; then
        return 1
    fi

    rm -rf "$WATCHDOG_LOCK_DIR" 2>/dev/null || true
    if mkdir "$WATCHDOG_LOCK_DIR" 2>/dev/null; then
        echo "$$" > "$WATCHDOG_LOCK_DIR/pid" 2>/dev/null || true
        trap 'release_watchdog_lock' EXIT INT TERM
        return 0
    fi
    return 1
}

dnscrypt_running() {
    ps | grep -q "[d]nscrypt-proxy -config"
}

dnscrypt_port_listening() {
    netstat -ln 2>/dev/null | grep -Eq "127\.0\.0\.1:$PORT|0\.0\.0\.0:$PORT|\[::1\]:$PORT|:::$PORT"
}

dnsmasq_cutover_ok() {
    local servers count
    servers="$(uci -q get dhcp.@dnsmasq[0].server 2>/dev/null || true)"
    count="$(printf '%s\n' "$servers" | sed '/^$/d' | wc -l | tr -d ' ')"
    [ "${count:-0}" = "1" ] || return 1
    printf '%s\n' "$servers" | grep -Fx "127.0.0.1#$PORT" >/dev/null 2>&1 || return 1
    [ "$(uci -q get dhcp.@dnsmasq[0].noresolv 2>/dev/null || true)" = "1" ] || return 1
    [ "$(uci -q get dhcp.@dnsmasq[0].allservers 2>/dev/null || true)" != "1" ] || return 1
    return 0
}

dns_query_ok() {
    if command -v drill >/dev/null 2>&1; then
        timeout 5 drill @127.0.0.1 -p "$PORT" example.com 2>/dev/null | grep -q "rcode: NOERROR"
    elif command -v timeout >/dev/null 2>&1; then
        timeout 5 nslookup openwrt.org 127.0.0.1 >/dev/null 2>&1
    else
        nslookup openwrt.org 127.0.0.1 >/dev/null 2>&1
    fi
}

dns_check_due() {
    local now last failures interval
    now="$(now_epoch)"
    last="$(read_number "$LAST_DNS_CHECK_FILE" 0)"
    failures="$(read_number "$DNS_FAILURES_FILE" 0)"

    [ "$last" -eq 0 ] && return 0
    [ "$now" -lt "$last" ] && return 0

    if [ "$failures" -gt 0 ]; then
        interval="$DNS_RETRY_INTERVAL"
    else
        interval="$DNS_CHECK_INTERVAL"
    fi
    [ $((now - last)) -ge "$interval" ]
}

record_dns_success() {
    write_number "$LAST_DNS_CHECK_FILE" "$(now_epoch)"
    write_number "$DNS_FAILURES_FILE" "0"
}

record_dns_failure() {
    local failures
    write_number "$LAST_DNS_CHECK_FILE" "$(now_epoch)"
    failures="$(read_number "$DNS_FAILURES_FILE" 0)"
    failures=$((failures + 1))
    write_number "$DNS_FAILURES_FILE" "$failures"
}

action_allowed() {
    local now last
    now="$(now_epoch)"
    last="$(read_number "$LAST_ACTION_FILE" 0)"
    [ "$last" -eq 0 ] && return 0
    [ "$now" -lt "$last" ] && return 0
    [ $((now - last)) -ge "$ACTION_COOLDOWN" ]
}

record_action() {
    write_number "$LAST_ACTION_FILE" "$(now_epoch)"
}

run_proxy_action() {
    local flag="$1"
    local message="$2"

    if ! action_allowed; then
        return 1
    fi
    record_action
    log_watchdog "$message"
    if [ -n "$flag" ]; then
        "$ASH_BIN" "$PROJECT_DIR/proxy.sh" start "$flag" >> "$WATCHDOG_LOG" 2>&1 || true
    else
        "$ASH_BIN" "$PROJECT_DIR/proxy.sh" start >> "$WATCHDOG_LOG" 2>&1 || true
    fi
    return 0
}

watchdog_main() {
    local failures

    # Do nothing while start.sh is already running.
    if [ -f "$START_LOCK_PID_FILE" ]; then
        local start_pid
        start_pid="$(cat "$START_LOCK_PID_FILE" 2>/dev/null || true)"
        if [ -n "$start_pid" ] && kill -0 "$start_pid" 2>/dev/null; then
            return 0
        fi
    fi

    if ! acquire_watchdog_lock; then
        return 0
    fi
    mkdir -p "$STATE_DIR" 2>/dev/null || true

    if ! dnscrypt_running; then
        run_proxy_action "" "dnscrypt-proxy is not running; starting it."
        release_watchdog_lock
        return 0
    fi

    if ! dnscrypt_port_listening; then
        run_proxy_action "-f" "dnscrypt-proxy is not listening on port $PORT; restarting it."
        release_watchdog_lock
        return 0
    fi

    if ! dnsmasq_cutover_ok; then
        run_proxy_action "" "dnsmasq is not using DNSCrypt; repairing DNS cutover."
        release_watchdog_lock
        return 0
    fi

    if dns_check_due; then
        if dns_query_ok; then
            record_dns_success
        else
            record_dns_failure
            failures="$(read_number "$DNS_FAILURES_FILE" 0)"
            if [ "$failures" -ge 2 ]; then
                if run_proxy_action "-f" "DNS query through dnscrypt-proxy failed $failures times; restarting it."; then
                    write_number "$DNS_FAILURES_FILE" "0"
                fi
            fi
        fi
    fi

    release_watchdog_lock
    return 0
}

if [ "${WATCHDOG_LIB_ONLY:-0}" != "1" ]; then
    watchdog_main "$@"
    exit $?
fi
