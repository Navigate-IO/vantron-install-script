#!/usr/bin/env bash
set -euo pipefail
trap 'echo "FAILED at line $LINENO: $BASH_COMMAND" >&2' ERR

# ─── Configuration ───
MCS_TEST_DIR="/home/pi/Recieve-Transfer-MCS-Test"
DRONE_DIR="/home/pi/drone-public"
VANTRON_MESH_DIR="/home/pi/vantron-mesh"

echo "========================================="
echo "  Vantron VT-USB-AH-8108 Setup Script"
echo "========================================="

# ─── 1. Install system dependencies ───
echo ""
echo "[1/6] Installing system dependencies..."
sudo apt update
sudo apt install -y iperf3 batctl hostapd dnsmasq ca-certificates default-jdk

# Verify JDK
if java -version 2>&1 | grep -q '"17\|"21'; then
    echo "  → JDK installed: $(java -version 2>&1 | head -1)"
else
    echo "  WARNING: JDK 17+ not detected, drone-server may not work"
fi

# ─── 2. Clone repositories ───
echo ""
echo "[2/6] Cloning repositories..."

echo "  Recieve-Transfer-MCS-Test..."
if [ -d "$MCS_TEST_DIR" ]; then
    echo "    → exists, pulling latest..."
    git -C "$MCS_TEST_DIR" pull || true
else
    git clone https://github.com/Navigate-IO/Recieve-Transfer-MCS-Test.git "$MCS_TEST_DIR"
fi

echo "  drone-public..."
if [ -d "$DRONE_DIR" ]; then
    echo "    → exists, pulling latest..."
    git -C "$DRONE_DIR" pull || true
else
    git clone https://github.com/Navigate-IO/drone-public.git "$DRONE_DIR"
fi

echo "  vantron-mesh..."
if [ -d "$VANTRON_MESH_DIR" ]; then
    echo "    → exists, pulling latest..."
    git -C "$VANTRON_MESH_DIR" pull || true
else
    git clone https://github.com/Navigate-IO/vantron-mesh.git "$VANTRON_MESH_DIR"
fi

# ─── 3. Set up udev rules ───
echo ""
echo "[3/6] Setting up udev rules..."
echo "  Vantron Morse Micro (USB 325b) → wlan0, Onboard Broadcom → wlan1"
sudo tee /etc/udev/rules.d/70-wifi-names.rules > /dev/null <<'UDEVEOF'
# Vantron Morse Micro USB dongle → wlan0
SUBSYSTEM=="net", ACTION=="add", ATTRS{idVendor}=="325b", NAME="wlan0"
# Onboard Broadcom WiFi → wlan1
SUBSYSTEM=="net", ACTION=="add", DRIVERS=="brcmfmac", NAME="wlan1"
UDEVEOF
sudo udevadm control --reload-rules

# ─── 4. Load Morse Micro driver ───
echo ""
echo "========================================="
echo "[4/6] Loading Morse Micro driver"
echo "========================================="

# The driver needs both files (Vantron quick start guide V1.2, section 5.1)
for fw in mm8108b2-rl.bin bcf_mf15457.bin; do
    [ -e "/lib/firmware/morse/$fw" ] || echo "  WARNING: /lib/firmware/morse/$fw is missing, wlan0 will not appear"
done

# Tear down existing interfaces so udev can rename on reload
echo "  Tearing down interfaces for udev rename..."
sudo ip link set wlan0 down 2>/dev/null || true
sudo ip link set wlan1 down 2>/dev/null || true
sudo modprobe -r morse 2>/dev/null || true
sudo modprobe -r dot11ah 2>/dev/null || true
sleep 2

# Retrigger udev so interfaces come back with correct names
sudo udevadm trigger --action=add --subsystem-match=net
sleep 3

# Load driver modules with country=US
echo "  Loading dot11ah..."
sudo modprobe dot11ah

echo "  Loading morse with country=US..."
sudo modprobe morse country=US

echo "  Waiting for driver to initialize..."
sleep 5

echo "  Verifying loaded modules..."
lsmod | grep -E "morse|dot11ah" || echo "WARNING: Modules not showing in lsmod"

# Ensure driver loads on boot with country=US
sudo tee /etc/modules-load.d/morse.conf > /dev/null <<EOF
dot11ah
morse
EOF

sudo mkdir -p /etc/modprobe.d
sudo tee /etc/modprobe.d/morse.conf > /dev/null <<EOF
options morse country=US
EOF

# ─── 5. Verify interface naming ───
echo ""
echo "[5/6] Verifying interfaces..."

# Check for Morse interface (may be wlan0 or wlan1 depending on whether udev has been triggered)
if iw dev | grep -q "Interface"; then
    echo "  Detected wireless interfaces:"
    iw dev | grep -E "Interface|addr|type" | sed 's/^/    /'
else
    echo "  WARNING: No wireless interfaces detected"
fi

# ─── 6. Configure AP on wlan1 (onboard WiFi) ───
echo ""
echo "========================================="
echo "[6/6] Configuring AP on wlan1 (onboard WiFi)"
echo "========================================="

sudo systemctl stop hostapd 2>/dev/null || true
sudo systemctl stop dnsmasq 2>/dev/null || true

sudo mkdir -p /etc/hostapd
sudo tee /etc/hostapd/hostapd.conf > /dev/null <<EOF
interface=wlan1
driver=nl80211
ssid=uas6
hw_mode=g
channel=6
wmm_enabled=0
macaddr_acl=0
auth_algs=1
ignore_broadcast_ssid=0
wpa=2
wpa_passphrase=hello123
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
EOF

sudo sed -i 's|^#DAEMON_CONF=.*|DAEMON_CONF="/etc/hostapd/hostapd.conf"|' /etc/default/hostapd 2>/dev/null || true

sudo mkdir -p /etc/dnsmasq.d
sudo tee /etc/dnsmasq.d/wlan1-ap.conf > /dev/null <<EOF
interface=wlan1
dhcp-range=192.168.40.100,192.168.40.200,255.255.0.0,24h
EOF

sudo systemctl unmask hostapd
sudo systemctl enable hostapd
sudo systemctl enable dnsmasq

# Configure wlan1 static IP via dhcpcd
sudo sed -i '/^# .* Pi - AP interface$/,/^nohook wpa_supplicant$/d' /etc/dhcpcd.conf 2>/dev/null || true
sudo sed -i '/^interface wlan1$/,/^nohook wpa_supplicant$/d' /etc/dhcpcd.conf 2>/dev/null || true
sudo tee -a /etc/dhcpcd.conf > /dev/null <<EOF

# AP interface
interface wlan1
static ip_address=192.168.40.20/16
nohook wpa_supplicant
EOF
sudo systemctl restart dhcpcd 2>/dev/null || true

# Auto-restart override for hostapd
sudo mkdir -p /etc/systemd/system/hostapd.service.d
sudo tee /etc/systemd/system/hostapd.service.d/restart.conf > /dev/null <<EOF
[Service]
Restart=on-failure
RestartSec=3
EOF

# Watchdog service: monitors wlan1 (onboard WiFi AP) and recovers
sudo mkdir -p /opt/mcs-test
sudo tee /opt/mcs-test/wlan1-watchdog.sh > /dev/null <<'WATCHDOG'
#!/bin/bash
LAST_STATE="unknown"
WLAN1_IP="192.168.40.20/16"

while true; do
    if ip link show wlan1 &>/dev/null; then
        if ! ip link show wlan1 | grep -q "state UP"; then
            ip link set wlan1 up 2>/dev/null
            ip addr flush dev wlan1 2>/dev/null
            ip addr add "$WLAN1_IP" dev wlan1 2>/dev/null
            sleep 2
            systemctl restart hostapd 2>/dev/null
            systemctl restart dnsmasq 2>/dev/null
            echo "[watchdog] wlan1 was down, brought up and restarted hostapd/dnsmasq"
            LAST_STATE="recovered"
        elif [ "$LAST_STATE" = "missing" ]; then
            ip link set wlan1 up 2>/dev/null
            ip addr flush dev wlan1 2>/dev/null
            ip addr add "$WLAN1_IP" dev wlan1 2>/dev/null
            sleep 2
            systemctl restart hostapd 2>/dev/null
            systemctl restart dnsmasq 2>/dev/null
            echo "[watchdog] wlan1 reappeared, restarted hostapd/dnsmasq"
            LAST_STATE="recovered"
        else
            if ! ip addr show wlan1 | grep -q "192.168.40.20"; then
                ip addr flush dev wlan1 2>/dev/null
                ip addr add "$WLAN1_IP" dev wlan1 2>/dev/null
                echo "[watchdog] wlan1 missing IP, re-applied $WLAN1_IP"
            fi
            LAST_STATE="up"
        fi
    else
        if [ "$LAST_STATE" != "missing" ]; then
            echo "[watchdog] wlan1 disappeared, waiting..."
        fi
        LAST_STATE="missing"
    fi
    sleep 3
done
WATCHDOG
sudo chmod +x /opt/mcs-test/wlan1-watchdog.sh

sudo tee /etc/systemd/system/wlan1-watchdog.service > /dev/null <<EOF
[Unit]
Description=wlan1 AP watchdog
After=network-online.target hostapd.service

[Service]
Type=simple
ExecStart=/opt/mcs-test/wlan1-watchdog.sh
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable wlan1-watchdog.service
sudo systemctl start wlan1-watchdog.service

# Start AP
sudo ip link set wlan1 up 2>/dev/null || true
sudo ip addr flush dev wlan1 2>/dev/null || true
sudo ip addr add 192.168.40.20/16 dev wlan1
sudo systemctl restart hostapd
sudo systemctl restart dnsmasq

echo ""
echo "========================================="
echo "  Install complete!"
echo "========================================="
echo "  hostapd:  $(sudo systemctl is-active hostapd)"
echo "  dnsmasq:  $(sudo systemctl is-active dnsmasq)"
echo "  watchdog: $(sudo systemctl is-active wlan1-watchdog)"
echo "  driver:   $(lsmod | grep -c '^morse ' && echo loaded || echo not loaded)"
echo "  JDK:      $(java -version 2>&1 | head -1)"
echo ""
echo "  wlan0 = Vantron Morse Micro (HaLow mesh)"
echo "  wlan1 = Onboard Broadcom (AP: uas6)"
echo ""
echo "  NOTE: A reboot is recommended to ensure"
echo "  udev interface naming is fully persistent."
echo "========================================="
