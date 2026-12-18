#!/bin/bash
# macOS IPv4 path MTU checker. No interface settings are changed.
PING_BIN=${PING_BIN:-/sbin/ping}
TIMEOUT=${PING_TIMEOUT:-1}
RETRIES=${RETRIES:-2}
MAX_MTU=65535
MIN_MTU=68

printf 'Enter the destination IPv4 address: '
read -r host
if ! printf '%s\n' "$host" | awk -F. 'NF==4 {for(i=1;i<=4;i++) if($i !~ /^[0-9]+$/ || length($i)>3 || $i>255 || $i ~ /^0[0-9]/) exit 1; valid=1} END {if(!valid) exit 1}'; then
    echo "Invalid IPv4 address."
    exit 2
fi

start=1500
iface=$(/sbin/route -n get "$host" 2>/dev/null | awk '/interface:/ {print $2; exit}')
if [ -n "$iface" ]; then
    mtu=$(/sbin/ifconfig "$iface" 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="mtu") {print $(i+1); exit}}')
    case "$mtu" in
        ''|*[!0-9]*) ;;
        *) if [ "$mtu" -ge "$MIN_MTU" ] && [ "$mtu" -le "$MAX_MTU" ]; then start=$mtu; fi ;;
    esac
    echo "Outgoing interface: $iface"
fi
echo "Starting MTU: $start bytes"
echo

count=0
probe() {
    local size=$1 payload attempt output rc
    payload=$((size - 28))
    reason=""
    reported=0
    attempt=1
    while [ "$attempt" -le "$RETRIES" ]; do
        count=$((count + 1))
        output=$(LC_ALL=C "$PING_BIN" -n -D -v -c 1 -W "$((TIMEOUT * 1000))" -t "$TIMEOUT" -s "$payload" "$host" 2>&1)
        rc=$?
        if [ "$rc" -eq 0 ]; then
            printf 'MTU %5d | Payload %5d | PASS\n' "$size" "$payload"
            return 0
        fi
        if printf '%s\n' "$output" | grep -Eiq 'message too long|frag(mentation)? (needed|required)|need(s)? to frag|packet too big|cannot fragment'; then
            reason="Fragmentation required / packet too large"
            reported=$(printf '%s\n' "$output" | sed -nE 's/.*[Mm][Tt][Uu][[:space:]=:]+([0-9]+).*/\1/p' | head -n 1)
            reported=${reported:-0}
            printf 'MTU %5d | Payload %5d | FAIL - %s\n' "$size" "$payload" "$reason"
            return 1
        fi
        if printf '%s\n' "$output" | grep -Eiq 'sendto:|sendmsg:|socket:|unreachable|no route|not permitted|permission denied' || { [ "$rc" -ne 2 ] && ! printf '%s\n' "$output" | grep -Eq '(^|[[:space:]])0 packets received'; }; then
            printf 'Unexpected ping error:\n%s\n' "$output" >&2
            exit 2
        fi
        attempt=$((attempt + 1))
    done
    reason="No reply after $RETRIES attempts"
    printf 'MTU %5d | Payload %5d | FAIL - %s\n' "$size" "$payload" "$reason"
    return 1
}

low=0
high=0
hint=0

if probe "$start"; then
    low=$start
    while [ "$low" -lt "$MAX_MTU" ]; do
        next=$((low + 1))
        if ! probe "$next"; then
            high=$next
            break
        fi
        low=$next
        [ "$low" -eq "$MAX_MTU" ] && break
        if [ "$low" -lt 9000 ]; then next=9000; else next=$((low * 2)); fi
        [ "$next" -gt "$MAX_MTU" ] && next=$MAX_MTU
        if probe "$next"; then
            low=$next
        else
            high=$next
            hint=$reported
            break
        fi
    done
else
    high=$start
    hint=$reported
    if [ "$high" -le "$MIN_MTU" ] || ! probe "$MIN_MTU"; then
        echo "No baseline reply. Check reachability or ICMP filtering."
        exit 1
    fi
    low=$MIN_MTU
fi

while [ "$high" -gt 0 ] && [ "$((high - low))" -gt 1 ]; do
    used_hint=0
    if [ "$hint" -gt "$low" ] && [ "$hint" -lt "$high" ]; then
        mid=$hint
        used_hint=1
    else
        mid=$((low + (high - low) / 2))
    fi
    hint=0
    if probe "$mid"; then
        low=$mid
        if [ "$used_hint" -eq 1 ] && [ "$((low + 1))" -lt "$high" ]; then
            next=$((low + 1))
            if probe "$next"; then low=$next; else high=$next; hint=$reported; fi
        fi
    else
        high=$mid
        hint=$reported
    fi
done

echo
echo "Verifying result..."
if ! probe "$low"; then
    echo "Inconclusive: previously passing size failed. Run again."
    exit 1
fi
if [ "$high" -gt 0 ]; then
    if probe "$high"; then
        echo "Inconclusive: previously failing size passed. Run again."
        exit 1
    fi
fi

echo
echo "======================================="
echo "Destination:                $host"
echo "Maximum passing payload:    $((low - 28)) bytes"
echo "Estimated IPv4 path MTU:    $low bytes"
if [ "$high" -gt 0 ]; then
    echo "First failing packet size:   $high bytes"
    echo "Failure:                    $reason"
    case "$reason" in
        No\ reply*) echo "Timeouts may indicate loss/filtering, not fragmentation." ;;
    esac
else
    echo "Test ceiling reached; MTU is at least $low bytes."
fi
echo "Total ping attempts:        $count"
echo "======================================="
