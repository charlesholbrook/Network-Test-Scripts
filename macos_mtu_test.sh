#!/bin/bash
# IPv4 Path MTU discovery for macOS (Bash 3.2+).
# Uses Don't Fragment probes and a binary search, not interface MTU changes.

PING_BIN=${PING_BIN:-/sbin/ping}
PING_TIMEOUT=${PING_TIMEOUT:-1}   # Seconds per attempt
RETRIES=${RETRIES:-2}             # Attempts on silent failures
MIN_MTU=68
MAX_MTU=65535
OVERHEAD=28                     # 20-byte IPv4 + 8-byte ICMP headers

ip_pattern='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
mtu_pattern='[Mm][Tt][Uu][[:space:]=:]+([0-9]+)'

if ! [[ $PING_TIMEOUT =~ ^[1-9][0-9]?$ && $RETRIES =~ ^[1-9]$ ]]; then
    echo "Invalid PING_TIMEOUT or RETRIES." >&2
    exit 2
fi
if [[ ! -x "$PING_BIN" ]]; then
    echo "macOS ping not found: $PING_BIN" >&2
    exit 2
fi

read -r -p "Enter the destination IPv4 address: " host
if ! [[ $host =~ $ip_pattern ]]; then
    echo "Please enter a valid IPv4 address." >&2
    exit 2
fi
IFS=. read -r -a octets <<< "$host"
for octet in "${octets[@]}"; do
    if (( 10#$octet > 255 )) || [[ $octet == 0[0-9]* ]]; then
        echo "Please enter a valid IPv4 address without leading zeros." >&2
        exit 2
    fi
done

# Start at the outgoing interface MTU when available; otherwise use 1500.
start_mtu=1500
iface=$(/sbin/route -n get "$host" 2>/dev/null |
    awk '/interface:/ { print $2; exit }')
if [[ -n $iface ]]; then
    interface_mtu=$(/sbin/ifconfig "$iface" 2>/dev/null |
        awk '{for (i=1; i<NF; i++) if ($i=="mtu") {print $(i+1); exit}}')
    if [[ $interface_mtu =~ ^[0-9]{1,5}$ ]] &&
        (( interface_mtu >= MIN_MTU && interface_mtu <= MAX_MTU )); then
        start_mtu=$interface_mtu
    fi
    printf 'Outgoing interface: %s\n' "$iface"
fi

printf '\nTesting %s using IPv4 Don\047t Fragment probes.\n' "$host"
printf 'Initial MTU: %s bytes | Timeout: %ss | Timeout attempts: %s\n\n' \
    "$start_mtu" "$PING_TIMEOUT" "$RETRIES"

probe_count=0
reported_mtu=0
failure_reason=""
trap 'printf "\nTest cancelled.\n"; exit 130' INT

# Return 0 for an echo response, 1 for an MTU error or repeated timeout.
# Abort on other ping errors rather than interpreting them as an MTU limit.
probe() {
    local mtu=$1 payload output rc attempt
    payload=$((mtu - OVERHEAD))
    reported_mtu=0
    failure_reason=""

    for ((attempt=1; attempt<=RETRIES; attempt++)); do
        probe_count=$((probe_count + 1))
        output=$(LC_ALL=C "$PING_BIN" -n -D -v -c 1 \
            -W "$((PING_TIMEOUT * 1000))" -t "$PING_TIMEOUT" \
            -s "$payload" "$host" 2>&1)
        rc=$?

        if (( rc == 0 )); then
            printf 'MTU %5d | payload %5d | PASS\n' "$mtu" "$payload"
            return 0
        fi

        if grep -Eiq 'message too long|frag(mentation)?[[:space:]]+(needed|required)|need(s)? to frag|packet too big|cannot fragment' <<< "$output"; then
            failure_reason="fragmentation required / packet too large"
            if [[ $output =~ $mtu_pattern ]]; then
                reported_mtu=${BASH_REMATCH[1]}
            fi
            printf 'MTU %5d | payload %5d | FAIL - %s' \
                "$mtu" "$payload" "$failure_reason"
            if (( reported_mtu > 0 )); then
                printf ' (reported MTU %s)' "$reported_mtu"
            fi
            printf '\n'
            return 1
        fi

        if grep -Eiq 'sendto:|sendmsg:|socket:|unreachable|no route|not permitted|permission denied' <<< "$output" ||
            { (( rc != 2 )) && ! grep -Eq '(^|[[:space:]])0 packets received' <<< "$output"; }; then
            printf '\nUnexpected ping error at MTU %d:\n%s\n' "$mtu" "$output" >&2
            exit 2
        fi
    done

    failure_reason="no reply after $RETRIES attempts"
    printf 'MTU %5d | payload %5d | FAIL - %s\n' \
        "$mtu" "$payload" "$failure_reason"
    return 1
}

# Find a passing size (low) and a failing size (high).
# Common Ethernet or tunnel MTUs require only two initial size tests.
low=0
high=0
hint=0

if probe "$start_mtu"; then
    low=$start_mtu
    # Check the very next byte first; this avoids unnecessary jumbo probes.
    while (( low < MAX_MTU )); do
        candidate=$((low + 1))
        if ! probe "$candidate"; then
            high=$candidate
            break
        fi
        low=$candidate
        if (( low == MAX_MTU )); then
            break
        fi
        # If the current size passes, expand to bracket a jumbo MTU.
        if (( low < 9000 )); then
            candidate=9000
        else
            candidate=$((low * 2))
        fi
        (( candidate > MAX_MTU )) && candidate=$MAX_MTU
        if probe "$candidate"; then
            low=$candidate
        else
            high=$candidate
            hint=$reported_mtu
            break
        fi
    done
else
    high=$start_mtu
    hint=$reported_mtu
    if (( high <= MIN_MTU )) || ! probe "$MIN_MTU"; then
        printf '\nNo usable baseline reply. Unable to establish an MTU.\n'
        printf 'Check reachability, ICMP filtering, or increase PING_TIMEOUT.\n'
        exit 1
    fi
    low=$MIN_MTU
fi

# Binary-search the bracket. A router-reported MTU can shortcut the search.
while (( high > 0 && high - low > 1 )); do
    from_hint=0
    if (( hint > low && hint < high )); then
        mid=$hint
        from_hint=1
    else
        mid=$((low + (high - low) / 2))
    fi
    hint=0
    if probe "$mid"; then
        low=$mid
        # Confirm a reported MTU by testing exactly one byte larger.
        if (( from_hint && low + 1 < high )); then
            candidate=$((low + 1))
            if probe "$candidate"; then
                low=$candidate
            else
                high=$candidate
                hint=$reported_mtu
            fi
        fi
    else
        high=$mid
        hint=$reported_mtu
    fi
done

# Re-test the boundary to reduce the chance of reporting transient packet loss.
printf '\nVerifying result...\n'
if ! probe "$low"; then
    echo "Inconclusive: previously successful size no longer replies."
    exit 1
fi
if (( high > 0 )); then
    if probe "$high"; then
        echo "Inconclusive: previously failing size now replies. Run again."
        exit 1
    fi
    boundary_reason=$failure_reason
fi

printf '\n========================================\n'
printf 'Destination:             %s\n' "$host"
printf 'Largest passing payload: %d bytes\n' "$((low - OVERHEAD))"
if (( high == 0 )); then
    printf 'Path MTU:                at least %d bytes (test ceiling)\n' "$low"
else
    printf 'Estimated IPv4 path MTU: %d bytes\n' "$low"
    printf 'First failing IP size:   %d bytes\n' "$high"
    printf 'Failure:                 %s\n' "$boundary_reason"
fi
printf 'Total ping attempts:     %d\n' "$probe_count"
printf '========================================\n'

if (( high > 0 )) && [[ $boundary_reason == no\ reply* ]]; then
    echo "Note: A timeout does not prove fragmentation; filtering, packet loss,"
    echo "or ICMP rate limiting can produce the same result."
fi
printf 'No interface MTU settings were changed.\n'
