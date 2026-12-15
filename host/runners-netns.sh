#!/usr/bin/env bash
# Creates network namespace "runners" for the runner dockerd, linked to the shared WSL
# namespace by a veth pair and NATed out via eth0. Idempotent: safe to run repeatedly.
set -euo pipefail

NS=runners
HOST_IF=veth-rh
NS_IF=veth-rn
HOST_IP=10.200.0.1/30
NS_IP=10.200.0.2/30
NET=10.200.0.0/30
GW=10.200.0.1
UPLINK=eth0

ip netns add "$NS" 2>/dev/null || true
ip link add "$HOST_IF" type veth peer name "$NS_IF" 2>/dev/null || true
ip link set "$NS_IF" netns "$NS" 2>/dev/null || true

ip addr replace "$HOST_IP" dev "$HOST_IF"
ip link set "$HOST_IF" up
ip netns exec "$NS" ip link set lo up
ip netns exec "$NS" ip addr replace "$NS_IP" dev "$NS_IF"
ip netns exec "$NS" ip link set "$NS_IF" up
ip netns exec "$NS" ip route replace default via "$GW"

sysctl -qw net.ipv4.ip_forward=1

# NAT out via the uplink; allow forwarding even if another distro's Docker set FORWARD to DROP.
iptables -t nat -C POSTROUTING -s "$NET" -o "$UPLINK" -j MASQUERADE 2>/dev/null \
  || iptables -t nat -A POSTROUTING -s "$NET" -o "$UPLINK" -j MASQUERADE
iptables -C FORWARD -i "$HOST_IF" -j ACCEPT 2>/dev/null \
  || iptables -I FORWARD -i "$HOST_IF" -j ACCEPT
iptables -C FORWARD -o "$HOST_IF" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null \
  || iptables -I FORWARD -o "$HOST_IF" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
