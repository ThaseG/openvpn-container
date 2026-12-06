#!/bin/bash
# dco-debug.sh - find out why OpenVPN clients using kernel DCO (data channel
# offload, the "ovpn" module) connect but pass no traffic.
#
# Runs on the CI runner host after the e2e environment is up (server,
# protected service, generated configs). For each DCO test client it:
#   1. starts a client from the openvpn-client-bookworm image with DCO enabled
#   2. records which data path each side uses (tun vs ovpn device)
#   3. pings 10.10.10.10 with small and large packets while capturing packets
#      in the client and server network namespaces, and compares interface
#      counters before and after
# so the logs show where the packets disappear.
#
# Output: detailed log on stdout, a table in $GITHUB_STEP_SUMMARY (if set).
# Exit code: 0 if every DCO client reaches the protected service, 1 otherwise.

set -uo pipefail

CLIENT_IMAGE="openvpn-client-bookworm"     # has tcpdump, used for captures too
SERVER="openvpn-server"
SERVER_IP="192.168.200.100"
TARGET="10.10.10.10"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"

# name ip
DCO_CLIENTS=(
    "dco-udp 192.168.200.11"
    "dco-tcp 192.168.200.41"
)

section() { echo; echo "=================== $* ==================="; }
run() { echo "\$ $*"; "$@" 2>&1 || true; }

# counters <container> <iface> - "rx_packets tx_packets rx_dropped tx_dropped"
counters() {
    docker exec "$1" sh -c "cd /sys/class/net/$2/statistics 2>/dev/null && \
        echo \$(cat rx_packets) \$(cat tx_packets) \$(cat rx_dropped) \$(cat tx_dropped)" 2>/dev/null ||
        echo "- - - -"
}

# device_type <container> - "tun" or "ovpn" (kind of the tun0 link)
device_type() {
    docker exec "$1" ip -d link show tun0 2>/dev/null |
        awk 'NR>1 && ($1=="tun" || $1=="ovpn") {print $1; exit}' || true
}

# start_capture <name> <netns container> <filter...>
start_capture() {
    local name="$1" ns="$2"
    shift 2
    docker rm -f "$name" >/dev/null 2>&1 || true
    docker run -d --name "$name" --net "container:${ns}" --user root \
        --cap-add NET_ADMIN --cap-add NET_RAW \
        --entrypoint tcpdump "$CLIENT_IMAGE" -n -l -i any "$@" >/dev/null
}

# stop_capture <name> - print and remove
stop_capture() {
    sleep 1
    docker stop -t 2 "$1" >/dev/null 2>&1 || true
    echo "--- capture: $1 ---"
    docker logs "$1" 2>&1 | head -n 80
    docker rm -f "$1" >/dev/null 2>&1 || true
}

# ------------------------------------------------------------------ environment
section "Host"
run uname -a
echo "\$ lsmod | grep ovpn"; lsmod 2>/dev/null | grep -i ovpn || echo "(no ovpn module listed)"
run modinfo ovpn
echo "\$ dmesg | grep ovpn (may need root)"
dmesg 2>/dev/null | grep -i ovpn | tail -n 30 || echo "(dmesg not readable)"

section "Server data path"
echo "\$ server log: DCO-related lines"
docker logs "$SERVER" 2>&1 | grep -i -E 'dco|ovpn|data channel offload' | head -n 30 || true
run docker exec "$SERVER" ip -d link show tun0
run docker exec "$SERVER" ip addr
run docker exec "$SERVER" ip route
run docker exec "$SERVER" sh -c 'echo ip_forward=$(cat /proc/sys/net/ipv4/ip_forward)'

{
    echo "## DCO investigation (non-blocking)"
    echo
    echo "Server tun0 device: \`$(device_type "$SERVER")\`"
    echo
    echo "Host kernel: \`$(uname -r)\`"
    echo
    echo "| Client | Connected | Client device | Ping 56 B | Ping 1300 B | Client tun0 TX/RX | Server tun0 RX/TX | Server sees ICMP on |"
    echo "| ------ | --------- | ------------- | --------- | ----------- | ----------------- | ----------------- | ------------------- |"
} >> "$SUMMARY"

overall=0

for entry in "${DCO_CLIENTS[@]}"; do
    read -r name ip <<<"$entry"
    client="openvpn-client-${name}"

    section "${client} (${ip})"
    docker rm -f "$client" >/dev/null 2>&1 || true
    docker run -d --name "$client" \
        -v openvpn_configs:/home/openvpn/config \
        --network=openvpn_external \
        --ip="$ip" \
        --cap-add NET_ADMIN \
        --device /dev/net/tun:/dev/net/tun \
        --entrypoint sudo \
        "$CLIENT_IMAGE" \
        openvpn --config "/home/openvpn/config/client-${name}.conf" --verb 4 >/dev/null

    connected="no"
    for _ in $(seq 1 30); do
        if docker logs "$client" 2>&1 | grep -q "Initialization Sequence Completed"; then
            connected="yes"
            break
        fi
        sleep 2
    done
    echo "connected: ${connected}"
    echo "\$ client log: DCO-related lines"
    docker logs "$client" 2>&1 | grep -i -E 'dco|ovpn|peer-id|net_iface|net_route|net_addr' || true

    run docker exec "$client" ip -d link show tun0
    run docker exec "$client" ip addr
    run docker exec "$client" ip route
    device=$(device_type "$client")

    # Counters before
    c_before=$(counters "$client" tun0)
    s_before=$(counters "$SERVER" tun0)

    # Capture in both namespaces while pinging
    start_capture "cap-${name}-client" "$client" "icmp or (host ${SERVER_IP} and port 443)"
    start_capture "cap-${name}-server" "$SERVER" "icmp or (host ${ip} and port 443)"
    sleep 2

    echo "\$ ping -c 3 -s 56 ${TARGET}"
    if docker exec "$client" ping -c 3 -W 2 -s 56 "$TARGET"; then p_small="✅"; else p_small="❌"; fi
    echo "\$ ping -c 3 -s 1300 ${TARGET}"
    if docker exec "$client" ping -c 3 -W 2 -s 1300 "$TARGET"; then p_large="✅"; else p_large="❌"; fi
    echo "\$ ping -c 3 10.0.0.1 (server tunnel address)"
    docker exec "$client" ping -c 3 -W 2 10.0.0.1 || true

    stop_capture "cap-${name}-client"
    server_capture=$(docker logs "cap-${name}-server" 2>&1)
    stop_capture "cap-${name}-server"

    # Counters after
    c_after=$(counters "$client" tun0)
    s_after=$(counters "$SERVER" tun0)
    echo "client tun0 rx/tx/rx_drop/tx_drop before: ${c_before}  after: ${c_after}"
    echo "server tun0 rx/tx/rx_drop/tx_drop before: ${s_before}  after: ${s_after}"

    delta() { # delta "<before>" "<after>" <field 1-4>
        local b a
        b=$(echo "$1" | cut -d' ' -f"$3"); a=$(echo "$2" | cut -d' ' -f"$3")
        [[ "$b" =~ ^[0-9]+$ && "$a" =~ ^[0-9]+$ ]] && echo $((a - b)) || echo "?"
    }
    c_txrx="$(delta "$c_before" "$c_after" 2)/$(delta "$c_before" "$c_after" 1)"
    s_rxtx="$(delta "$s_before" "$s_after" 1)/$(delta "$s_before" "$s_after" 2)"
    icmp_ifaces=$(echo "$server_capture" | grep -i 'icmp' | awk '{print $2}' | sort -u | tr '\n' ' ')

    echo "--- ${client} OpenVPN log (last 40 lines) ---"
    docker logs "$client" 2>&1 | tail -n 40

    [ "$p_small" = "✅" ] && [ "$p_large" = "✅" ] || overall=1
    echo "| ${name} | ${connected} | ${device:-?} | ${p_small} | ${p_large} | ${c_txrx} | ${s_rxtx} | ${icmp_ifaces:-none} |" >> "$SUMMARY"
done

section "Server log (last 60 lines)"
docker logs "$SERVER" 2>&1 | tail -n 60

{
    echo
    echo "TX/RX columns are packet deltas during the pings. Full captures and logs are in the step log."
    echo
} >> "$SUMMARY"

exit $overall
