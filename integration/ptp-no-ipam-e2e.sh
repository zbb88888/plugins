#!/usr/bin/env bash
# Run as root on Linux with Go, iproute2, jq and ping installed.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
host="ptp-host-${tmp##*.}"
pod="ptp-pod-${tmp##*.}"
created=()
cleanup() {
    for ns in "${created[@]}"; do ip netns del "$ns"; done
    rm -rf "$tmp"
}
trap cleanup EXIT
go build -o "$tmp/ptp" ./plugins/main/ptp
for ns in "$host" "$pod"; do ip netns add "$ns"; created+=("$ns"); done
export CNI_CONTAINERID="test-${tmp##*.}" CNI_IFNAME=net1 CNI_PATH="$tmp" CNI_NETNS="/run/netns/$pod"
conf='{"cniVersion":"1.0.0","name":"natgw-net1","type":"ptp"}'
cni() { ip netns exec "$host" env CNI_COMMAND="$1" "$tmp/ptp" <<<"${2:-$conf}"; }
# STATUS is a CNI 1.1 command; ADD/CHECK/DEL below use the actual 1.0 config.
cni STATUS "$(jq -c '.cniVersion="1.1.0"' <<<"$conf")"
echo 'PASS STATUS (1.1.0)'
cni ADD >"$tmp/result"
jq -e --arg ns "$CNI_NETNS" '.cniVersion == "1.0.0" and (.interfaces | length == 2) and .interfaces[1].name == "net1" and .interfaces[1].sandbox == $ns and (.ips | length == 0) and (.routes | length == 0)' "$tmp/result" >/dev/null
peer=$(jq -er '.interfaces[0].name' "$tmp/result")
check_link() {
    ip -n "$1" -j -d link show dev "$2" | jq -e '.[0] | .linkinfo.info_kind == "veth" and (.flags | index("UP") != null) and .master == null' >/dev/null
    ip -n "$1" -j -4 addr show dev "$2" | jq -e '[.[].addr_info[]] | length == 0' >/dev/null
    ip -n "$1" -j -4 route show table all dev "$2" | jq -e 'length == 0' >/dev/null
}
check_link "$host" "$peer"
check_link "$pod" net1
echo 'PASS ADD: both veth ends UP, no master, no IPv4 addresses or routes'
check=$(jq -c --slurpfile prev "$tmp/result" '.prevResult=$prev[0]' <<<"$conf")
cni CHECK "$check"
ip -n "$host" addr add 169.254.173.1/30 dev "$peer"
ip -n "$pod" addr add 169.254.173.2/30 dev net1
ip netns exec "$pod" ping -q -c 1 -W 2 169.254.173.1 >/dev/null
cni CHECK "$check"
echo 'PASS CHECK: before and after external /30 assignment; ping passed'
cni DEL
for ns in "$pod" "$host"; do
    ip -n "$ns" -j link show | jq -e 'all(.[]; .ifname == "lo")' >/dev/null
done
cni DEL
echo 'PASS DEL: both ends removed; repeated DEL succeeded'
