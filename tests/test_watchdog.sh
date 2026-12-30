#!/bin/bash
# Hermetic tests for scripts/watchdog.sh

set -u

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PROJECT_ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"

RED='\033[0;31m'
GREEN='\033[0;32m'
NC='\033[0m'

PASS=0
FAIL=0
FAKE_NOW=1000
PS_RUNNING=1
PORT_LISTENING=1
DNS_OK=1
UCI_SERVERS="127.0.0.1#5059"
UCI_NORESOLV="1"
UCI_ALLSERVERS="0"

say_pass() {
    echo -e "${GREEN}[PASS]${NC} $1"
    PASS=$((PASS + 1))
}

say_fail() {
    echo -e "${RED}[FAIL]${NC} $1"
    FAIL=$((FAIL + 1))
}

assert_eq() {
    local expected="$1"
    local actual="$2"
    local msg="$3"
    if [ "$expected" = "$actual" ]; then
        say_pass "$msg"
    else
        say_fail "$msg"
        echo "  expected: $expected"
        echo "  actual:   $actual"
    fi
}

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

mkdir -p "$TMP_DIR/project"
cat > "$TMP_DIR/project/proxy.sh" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$PROXY_CALL_LOG"
exit 0
EOF

export WATCHDOG_LIB_ONLY=1
export WATCHDOG_PROJECT_DIR="$TMP_DIR/project"
export WATCHDOG_ASH_BIN=sh
export WATCHDOG_PORT=5059
export WATCHDOG_LOG="$TMP_DIR/watchdog.log"
export WATCHDOG_START_LOCK_PID_FILE="$TMP_DIR/start.lock.pid"
export WATCHDOG_LOCK_DIR="$TMP_DIR/watchdog.lock"
export WATCHDOG_STATE_DIR="$TMP_DIR/state"
export WATCHDOG_DNS_CHECK_INTERVAL=300
export WATCHDOG_DNS_RETRY_INTERVAL=60
export WATCHDOG_ACTION_COOLDOWN=300
export PROXY_CALL_LOG="$TMP_DIR/proxy-calls"

# shellcheck source=/dev/null
. "$PROJECT_ROOT/scripts/watchdog.sh"

date() {
    if [ "${1:-}" = "+%s" ]; then
        printf '%s\n' "$FAKE_NOW"
        return 0
    fi
    printf '%s\n' "2026-12-30 00:00:00"
}

logger() {
    return 0
}

ps() {
    if [ "$PS_RUNNING" = "1" ]; then
        echo "123 root dnscrypt-proxy -config /tmp/dnscrypt-proxy/dnscrypt-proxy.run.toml"
    fi
    return 0
}

netstat() {
    if [ "$PORT_LISTENING" = "1" ]; then
        echo "tcp 0 0 127.0.0.1:5059 0.0.0.0:* LISTEN"
    fi
    return 0
}

uci() {
    if [ "${1:-}" = "-q" ]; then
        shift
    fi
    if [ "${1:-}" = "get" ]; then
        case "${2:-}" in
            dhcp.@dnsmasq\[0\].server) printf '%s\n' "$UCI_SERVERS" ;;
            dhcp.@dnsmasq\[0\].noresolv) printf '%s\n' "$UCI_NORESOLV" ;;
            dhcp.@dnsmasq\[0\].allservers) printf '%s\n' "$UCI_ALLSERVERS" ;;
            *) return 1 ;;
        esac
        return 0
    fi
    return 1
}

dns_query_ok() {
    [ "$DNS_OK" = "1" ]
}

reset_watchdog_state() {
    rm -rf "$WATCHDOG_STATE_DIR" "$WATCHDOG_LOCK_DIR"
    rm -f "$WATCHDOG_START_LOCK_PID_FILE" "$PROXY_CALL_LOG"
    mkdir -p "$WATCHDOG_STATE_DIR"
    PS_RUNNING=1
    PORT_LISTENING=1
    DNS_OK=1
    UCI_SERVERS="127.0.0.1#5059"
    UCI_NORESOLV="1"
    UCI_ALLSERVERS="0"
}

proxy_calls() {
    if [ -f "$PROXY_CALL_LOG" ]; then
        wc -l < "$PROXY_CALL_LOG" | tr -d ' '
    else
        echo "0"
    fi
}

echo "=== Running watchdog tests ==="

# DNS check timing: healthy checks use 300s, failed checks retry after 60s.
reset_watchdog_state
FAKE_NOW=1000
if dns_check_due; then say_pass "DNS check is due when no timestamp exists"; else say_fail "first DNS check should be due"; fi
record_dns_success
FAKE_NOW=1299
if dns_check_due; then say_fail "DNS check should not be due before 300s"; else say_pass "DNS check waits 300s after success"; fi
FAKE_NOW=1300
if dns_check_due; then say_pass "DNS check is due after 300s"; else say_fail "DNS check should be due after 300s"; fi
record_dns_failure
FAKE_NOW=1359
if dns_check_due; then say_fail "failed DNS check should not retry before 60s"; else say_pass "failed DNS check waits 60s to retry"; fi
FAKE_NOW=1360
if dns_check_due; then say_pass "failed DNS check retries after 60s"; else say_fail "failed DNS check should retry after 60s"; fi

# Healthy path: no action and failure counter resets.
reset_watchdog_state
FAKE_NOW=2000
write_number "$DNS_FAILURES_FILE" "1"
watchdog_main
assert_eq "0" "$(proxy_calls)" "healthy watchdog makes no proxy calls"
assert_eq "0" "$(read_number "$DNS_FAILURES_FILE" 9)" "successful DNS check resets failures"
assert_eq "2000" "$(read_number "$LAST_DNS_CHECK_FILE" 0)" "successful DNS check records its time"

# Missing process triggers one start, with a cooldown before another action.
reset_watchdog_state
PS_RUNNING=0
FAKE_NOW=3000
watchdog_main
assert_eq "1" "$(proxy_calls)" "missing process triggers one proxy start"
assert_eq "start" "$(cat "$PROXY_CALL_LOG" 2>/dev/null)" "missing process uses normal start"
FAKE_NOW=3060
watchdog_main
assert_eq "1" "$(proxy_calls)" "action cooldown blocks a quick second start"
FAKE_NOW=3300
watchdog_main
assert_eq "2" "$(proxy_calls)" "action runs again after the cooldown"

# A single failed DNS check does not restart; the second one forces a restart.
reset_watchdog_state
DNS_OK=0
FAKE_NOW=4000
watchdog_main
assert_eq "0" "$(proxy_calls)" "single failed DNS check does not restart"
assert_eq "1" "$(read_number "$DNS_FAILURES_FILE" 0)" "failed DNS check increments the counter"
FAKE_NOW=4059
watchdog_main
assert_eq "0" "$(proxy_calls)" "failed DNS check waits 60s before retrying"
FAKE_NOW=4060
watchdog_main
assert_eq "1" "$(proxy_calls)" "two failed DNS checks force one restart"
assert_eq "start -f" "$(cat "$PROXY_CALL_LOG" 2>/dev/null)" "DNS failure uses force restart"
assert_eq "0" "$(read_number "$DNS_FAILURES_FILE" 9)" "restart resets the DNS failure counter"

# A failed successful-after-failure check clears the counter without restart.
reset_watchdog_state
DNS_OK=0
FAKE_NOW=4200
watchdog_main
DNS_OK=1
FAKE_NOW=4260
watchdog_main
assert_eq "0" "$(proxy_calls)" "recovered DNS check makes no restart"
assert_eq "0" "$(read_number "$DNS_FAILURES_FILE" 9)" "recovered DNS check resets failures"

# Firmware reset style dnsmasq config is repaired with normal start.
reset_watchdog_state
UCI_SERVERS="127.0.0.1#5053 127.0.0.1#5054 127.0.0.1#5055"
UCI_NORESOLV=""
UCI_ALLSERVERS="1"
FAKE_NOW=5000
watchdog_main
assert_eq "1" "$(proxy_calls)" "wrong dnsmasq upstreams trigger a repair"
assert_eq "start" "$(cat "$PROXY_CALL_LOG" 2>/dev/null)" "cutover repair uses normal start"

# Active watchdog lock or start lock skips the run.
reset_watchdog_state
mkdir -p "$WATCHDOG_LOCK_DIR"
echo "$$" > "$WATCHDOG_LOCK_DIR/pid"
PS_RUNNING=0
FAKE_NOW=6000
watchdog_main
assert_eq "0" "$(proxy_calls)" "active watchdog lock skips the run"
rm -rf "$WATCHDOG_LOCK_DIR"
echo "$$" > "$WATCHDOG_START_LOCK_PID_FILE"
watchdog_main
assert_eq "0" "$(proxy_calls)" "active start lock skips the run"
rm -f "$WATCHDOG_START_LOCK_PID_FILE"

if [ "$FAIL" -eq 0 ]; then
    echo -e "\n${GREEN}=== ALL TESTS PASSED ===${NC}"
    exit 0
fi

echo -e "\n${RED}=== TESTS FAILED ===${NC}"
exit 1
