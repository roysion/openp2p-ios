#!/usr/bin/env bash
# IKEv2 endpoint for the OpenP2P iOS client (Personal VPN, no app extension).
#
# Turns an Ubuntu/Debian box that can already reach the internet into an IKEv2
# gateway that also joins your openp2p SDWAN, so the iPhone gets a *system* VPN
# (background-capable) while keeping a single-App-ID provisioning profile.
#
#   phone ──IKEv2(PSK)──▶ this box ──openp2p──▶ 10.2.3.x peers
#
# Requirements on the box:
#   * root, Ubuntu 20.04+/Debian 11+, x86_64 or arm64
#   * a reachable IPv4 (public IP directly, or UDP 500/4500 forwarded to it)
#   * an openp2p token + a unique node name (console.openp2p.cn)
#
# Usage (edit the variables first, or pass them as environment variables):
#   sudo PSK='choose-a-long-secret' TOKEN=1234567890 NODE='ikev2-gw-office' \
#        ./scripts/ikev2-gateway.sh
#
# After it finishes it prints the three values the app needs:
#   server address, remote id, pre-shared key.
set -euo pipefail

PSK="${PSK:-}"
TOKEN="${TOKEN:-}"
NODE="${NODE:-}"
SERVER_ID="${SERVER_ID:-openp2p-gw}"        # what the phone verifies (IKE identity)
CLIENT_ID="${CLIENT_ID:-openp2p-client}"    # what the phone sends (must match secrets)
POOL="${POOL:-10.99.0.0/24}"                # address pool handed to phones
SDWAN_SUBNET="${SDWAN_SUBNET:-10.2.3.0/24}" # the openp2p virtual network
OPENP2P_VERSION="${OPENP2P_VERSION:-3.25.11}"

die() { echo "error: $*" >&2; exit 1; }
info() { echo "==> $*"; }

[[ $EUID -eq 0 ]] || die "run as root (sudo)"
[[ -n "$PSK" ]] || die "set PSK=<pre-shared key>"
[[ -n "$TOKEN" ]] || die "set TOKEN=<openp2p token>"
[[ -n "$NODE" ]] || die "set NODE=<unique node name, >= 8 chars>"
command -v apt-get >/dev/null || die "this script targets apt-based systems"

ARCH="$(uname -m)"
case "$ARCH" in
  x86_64|amd64) P2P_ARCH="amd64" ;;
  aarch64|arm64) P2P_ARCH="arm64" ;;
  *) die "unsupported architecture: $ARCH" ;;
esac

info "installing strongSwan + tooling"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq strongswan strongswan-pki libcharon-extra-plugins curl iptables

info "enabling IP forwarding"
cat > /etc/sysctl.d/99-openp2p-ikev2.conf <<'SYSCTL'
net.ipv4.ip_forward = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
SYSCTL
sysctl --system >/dev/null

info "writing swanctl configuration (IKEv2 + PSK, no certificates)"
mkdir -p /etc/swanctl/conf.d
cat > /etc/swanctl/conf.d/openp2p.conf <<SWANCTL
connections {
  openp2p-ikev2 {
    version = 2
    local_addrs = %any
    remote_addrs = %any
    proposals = aes256-sha256-modp2048,aes128-sha256-modp2048,aes256-sha1-modp1024
    local {
      auth = psk
      id = ${SERVER_ID}
    }
    remote {
      auth = psk
      id = ${CLIENT_ID}
    }
    children {
      openp2p {
        local_ts = 0.0.0.0/0
        remote_ts = ${POOL}
        updown = /usr/local/sbin/openp2p-ikev2-updown
        dpd_action = clear
      }
    }
    pools = openp2p-pool
  }
}

pools {
  openp2p-pool {
    addrs = ${POOL}
    dns = 223.5.5.5,119.29.29.29
  }
}

secrets {
  ike-psk {
    id = ${CLIENT_ID}
    secret = "${PSK}"
  }
}
SWANCTL

info "writing updown hook (NAT for phone traffic)"
cat > /usr/local/sbin/openp2p-ikev2-updown <<'UPDOWN'
#!/usr/bin/env bash
# Applies/removes masquerading for the IKEv2 pool. Routing into the SDWAN is
# handled by the openp2p client, which installs its own route for the subnet.
set -u
POOL_NET="10.99.0.0/24"
WAN_IF="$(ip route show default | awk '{print $5; exit}')"
case "${PLUTO_VERB:-}" in
  up-client)
    sysctl -w net.ipv4.ip_forward=1 >/dev/null
    iptables -t nat -C POSTROUTING -s "$POOL_NET" -o "$WAN_IF" -j MASQUERADE 2>/dev/null || \
      iptables -t nat -A POSTROUTING -s "$POOL_NET" -o "$WAN_IF" -j MASQUERADE
    iptables -C FORWARD -s "$POOL_NET" -j ACCEPT 2>/dev/null || iptables -A FORWARD -s "$POOL_NET" -j ACCEPT
    iptables -C FORWARD -d "$POOL_NET" -j ACCEPT 2>/dev/null || iptables -A FORWARD -d "$POOL_NET" -j ACCEPT
    ;;
  down-client)
    iptables -t nat -D POSTROUTING -s "$POOL_NET" -o "$WAN_IF" -j MASQUERADE 2>/dev/null || true
    iptables -D FORWARD -s "$POOL_NET" -j ACCEPT 2>/dev/null || true
    iptables -D FORWARD -d "$POOL_NET" -j ACCEPT 2>/dev/null || true
    ;;
esac
exit 0
UPDOWN
chmod +x /usr/local/sbin/openp2p-ikev2-updown

info "installing the openp2p client"
mkdir -p /opt/openp2p
curl -fsSL "https://openp2p.cn/download/v1/latest/openp2p/linux/${P2P_ARCH}/openp2p" \
  -o /opt/openp2p/openp2p || die "download failed; fetch the binary from openp2p.cn manually"
chmod +x /opt/openp2p/openp2p

cat > /etc/systemd/system/openp2p-ikev2.service <<UNIT
[Unit]
Description=openp2p client (SDWAN membership for the IKEv2 gateway)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/openp2p
ExecStart=/opt/openp2p/openp2p -d -node ${NODE} -token ${TOKEN} -sharebandwidth 0
Restart=always
RestartSec=10
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now openp2p-ikev2.service
swanctl --load-all || true
systemctl enable --now strongswan-starter 2>/dev/null || systemctl enable --now strongswan

WAN_IP="$(curl -fsS --max-time 8 https://api.ipify.org 2>/dev/null || echo '<your-public-ip>')"

cat <<DONE

================= 完成 =================
在 iPhone 的 OpenP2P App 里填：

  运行模式      IKEv2 系统 VPN
  服务器地址    ${WAN_IP}
  Remote ID     ${SERVER_ID}
  Local ID      ${CLIENT_ID}
  预共享密钥    ${PSK}
  MTU           1400

自检（在服务器上）：
  swanctl --list-conns            # 连接定义是否加载
  swanctl --list-sas              # 手机连上后应看到 SA
  systemctl status openp2p-ikev2  # 网关是否已加入 SDWAN
  ip route | grep ${SDWAN_SUBNET} # 应有一条指向 openp2p tun 的路由
  tail -f /var/log/syslog | grep -i charon

路由器上需要放行（若不在公网直连）：
  UDP 500, UDP 4500 → 本机 ${WAN_IP}
=======================================
DONE
