#!/usr/bin/env bash
# SSID: honeybox | URL: http://files.box | Files: /srv/honeybox/files
set -euo pipefail

readonly IFACE="wlan0"
readonly IP="10.0.0.1"
readonly CIDR="24"
readonly DHCP_START="10.0.0.10"
readonly DHCP_END="10.0.0.100"
readonly SSID="honeybox"
readonly CHANNEL="6"
readonly HOST="files.box"
readonly FILES_DIR="/srv/honeybox/files"
readonly BOX_USER="honeybox"

die() { echo "FATAL: $*" >&2; exit 1; }
info() { echo ":: $*"; }

[[ $(id -u) -eq 0 ]] || die "must run as root"

read -rsp "wifi password (8+ chars): " WPA_PASS
echo
[[ ${#WPA_PASS} -ge 8 ]] || die "password must be at least 8 characters"

# packages
info "installing packages"
export DEBIAN_FRONTEND=noninteractive
echo iptables-persistent iptables-persistent/autosave_v4 boolean true | debconf-set-selections
echo iptables-persistent iptables-persistent/autosave_v6 boolean true | debconf-set-selections
apt-get update -qq
apt-get install -y -qq hostapd dnsmasq nginx-full iptables-persistent rfkill

# verify sub_filter module is available
nginx -V 2>&1 | grep -q http_sub_module || die "install nginx-full for sub_filter module"

# user & directories
info "creating user and directories"
id "$BOX_USER" &>/dev/null || useradd -r -s /usr/sbin/nologin "$BOX_USER"
mkdir -p "$FILES_DIR"
chown "${BOX_USER}:${BOX_USER}" "$FILES_DIR"
chmod 755 "$FILES_DIR"

# stop services we're about to reconfigure
info "stopping services"
for svc in hostapd dnsmasq nginx; do
    systemctl stop "$svc" 2>/dev/null || true
done

# prevent wpa_supplicant from grabbing wlan0
systemctl disable --now wpa_supplicant 2>/dev/null || true
systemctl mask wpa_supplicant 2>/dev/null || true

rfkill unblock wifi 2>/dev/null || true

# tell NetworkManager to leave wlan0 alone 
if systemctl is-enabled NetworkManager &>/dev/null 2>&1; then
    info "configuring NetworkManager to ignore $IFACE"
    mkdir -p /etc/NetworkManager/conf.d
    cat > /etc/NetworkManager/conf.d/honeybox.conf <<EOF
[keyfile]
unmanaged-devices=interface-name:${IFACE}
EOF
    systemctl reload NetworkManager 2>/dev/null || systemctl restart NetworkManager 2>/dev/null || true
fi

# if dhcpcd is present, tell it to ignore wlan0
if [[ -f /etc/dhcpcd.conf ]]; then
    info "telling dhcpcd to ignore $IFACE"
    # remove any old honeybox blocks
    sed -i '/^# --- honeybox start ---$/,/^# --- honeybox end ---$/d' /etc/dhcpcd.conf
    # add denyinterfaces if not already present
    if ! grep -qF "denyinterfaces ${IFACE}" /etc/dhcpcd.conf; then
        printf '\n# honeybox: leave wlan0 to systemd-networkd\ndenyinterfaces %s\n' "$IFACE" >> /etc/dhcpcd.conf
    fi
fi

# static IP via systemd-networkd 
info "configuring static IP on $IFACE via systemd-networkd"
cat > /etc/systemd/network/10-honeybox.network <<EOF
[Match]
Name=${IFACE}

[Network]
Address=${IP}/${CIDR}
LinkLocalAddressing=no
EOF

systemctl enable systemd-networkd

# hostapd
info "configuring hostapd"
cat > /etc/hostapd/hostapd.conf <<EOF
interface=${IFACE}
driver=nl80211
ssid=${SSID}
hw_mode=g
channel=${CHANNEL}
wmm_enabled=0
macaddr_acl=0
auth_algs=1
ignore_broadcast_ssid=0
wpa=2
wpa_passphrase=${WPA_PASS}
wpa_key_mgmt=WPA-PSK
wpa_pairwise=CCMP
ap_isolate=1
EOF

[[ -f /etc/default/hostapd ]] && \
    sed -i 's|^#\?DAEMON_CONF=.*|DAEMON_CONF="/etc/hostapd/hostapd.conf"|' /etc/default/hostapd

# dnsmasq
info "configuring dnsmasq"
cat > /etc/dnsmasq.conf <<EOF
interface=${IFACE}
bind-interfaces
listen-address=${IP}

dhcp-range=${DHCP_START},${DHCP_END},255.255.255.0,24h
dhcp-option=3,${IP}
dhcp-option=6,${IP}

no-resolv
address=/#/${IP}
address=/${HOST}/${IP}
EOF

# nginx
info "configuring nginx"
rm -f /etc/nginx/sites-enabled/default

cat > /etc/nginx/sites-available/honeybox <<'NGINX'
server {
    listen 80 default_server;
    server_name files.box _;
    charset utf-8;
    server_tokens off;

    allow 10.0.0.0/24;
    allow 127.0.0.1;
    deny all;

    # reject traversal, encoded attacks, null bytes, dotfiles
    if ($request_uri ~* "(\x00|%00|%0d|%0a|%2e%2e|%2e\.|\.%2e|%252e|%252f|%2f|%5c|\.\.|/\.|/%2e)") {
        return 301 /;
    }

    root /srv/honeybox/files;
    autoindex on;
    autoindex_exact_size off;
    autoindex_localtime on;
    disable_symlinks on;

    sub_filter '</head>' '<meta name="viewport" content="width=device-width,initial-scale=1"><style>*{box-sizing:border-box}body{background:#111;color:#ccc;font-family:"Courier New",monospace;max-width:960px;margin:0 auto;padding:2rem 1rem}h1{color:#f5a623;margin-bottom:.5rem;font-size:1.5rem}a{color:#f5a623;text-decoration:none}a:hover{text-decoration:underline}pre{white-space:pre-wrap;word-break:break-all;line-height:2;font-size:.95rem;overflow-x:hidden}hr{border:none;border-top:1px solid #333}</style></head>';
    sub_filter '<h1>Index of /</h1>' '<h1>honeybox</h1>';
    sub_filter '<a href="../">../</a>' '';
    sub_filter_once on;
    sub_filter_types text/html;

    add_header X-Content-Type-Options nosniff always;
    add_header X-Frame-Options DENY always;

    location ~ /\. {
        return 301 /;
    }

    location / {
        limit_except GET HEAD { deny all; }
        try_files $uri $uri/ @landing;
    }

    location @landing {
        return 301 /;
    }
}
NGINX

ln -sf /etc/nginx/sites-available/honeybox /etc/nginx/sites-enabled/honeybox
nginx -t || die "nginx config test failed"

# iptables
info "configuring firewall"

iptables -F && iptables -X
iptables -t nat -F && iptables -t nat -X

iptables -P INPUT DROP
iptables -P FORWARD DROP
iptables -P OUTPUT ACCEPT

iptables -A INPUT -i lo -j ACCEPT
iptables -A INPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -A INPUT -i eth0 -j ACCEPT

iptables -A INPUT -i "$IFACE" -p udp --dport 67 -j ACCEPT
iptables -A INPUT -i "$IFACE" -p udp --dport 53 -d "$IP" -j ACCEPT
iptables -A INPUT -i "$IFACE" -p tcp --dport 80 -d "$IP" -j ACCEPT

ip6tables -F && ip6tables -X
ip6tables -P INPUT DROP
ip6tables -P FORWARD DROP
ip6tables -P OUTPUT ACCEPT
ip6tables -A INPUT -i lo -j ACCEPT
ip6tables -A INPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
ip6tables -A INPUT -i eth0 -j ACCEPT

netfilter-persistent save

# disable ip forwarding
info "disabling ip forwarding"
sed -i 's/^net.ipv4.ip_forward=1/net.ipv4.ip_forward=0/' /etc/sysctl.conf 2>/dev/null || true
sysctl -w net.ipv4.ip_forward=0 >/dev/null

# systemd overrides
info "configuring service overrides"

mkdir -p /etc/systemd/system/hostapd.service.d
cat > /etc/systemd/system/hostapd.service.d/honeybox.conf <<EOF
[Unit]
BindsTo=sys-subsystem-net-devices-${IFACE}.device
After=sys-subsystem-net-devices-${IFACE}.device
After=systemd-networkd.service

[Service]
ExecStartPre=-/usr/sbin/rfkill unblock wifi
Restart=always
RestartSec=5
EOF

mkdir -p /etc/systemd/system/dnsmasq.service.d
cat > /etc/systemd/system/dnsmasq.service.d/honeybox.conf <<EOF
[Unit]
After=hostapd.service systemd-networkd.service
Wants=hostapd.service

[Service]
Restart=always
RestartSec=5
EOF

mkdir -p /etc/systemd/system/nginx.service.d
cat > /etc/systemd/system/nginx.service.d/honeybox.conf <<EOF
[Service]
Restart=always
RestartSec=5
EOF

systemctl daemon-reload

# enable and start
info "enabling services"
systemctl unmask hostapd
systemctl enable hostapd dnsmasq nginx
systemctl start hostapd dnsmasq nginx

info ""
info "reboot to see if it works"
info "  SSID:  $SSID"
info "  URL:   http://$HOST"
info "  files: $FILES_DIR (owned by $BOX_USER)"
