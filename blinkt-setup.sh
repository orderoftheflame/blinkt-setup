#!/usr/bin/env bash
set -e

# --- DEFAULTS ---
DEFAULT_MQTT_HOST="homeassistant.local"
DEFAULT_MQTT_USER="mqtt_client"
DEFAULT_MQTT_PASS=""
# ----------------

MQTT_HOST="$DEFAULT_MQTT_HOST"
MQTT_USER="$DEFAULT_MQTT_USER"
MQTT_PASS="$DEFAULT_MQTT_PASS"
SKIP_OVERLAY=false

# Parse flags (also supports passing password as first positional argument)
while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-overlay)
            SKIP_OVERLAY=true
            shift
            ;;
        --pass|-p)
            MQTT_PASS="$2"
            shift 2
            ;;
        --user|-u)
            MQTT_USER="$2"
            shift 2
            ;;
        --host|-h)
            MQTT_HOST="$2"
            shift 2
            ;;
        --help)
            echo "Usage: blinkt-setup.sh [OPTIONS] [MQTT_PASS]"
            echo ""
            echo "Options:"
            echo "  -p, --pass <password>   MQTT password (required)"
            echo "  -u, --user <username>   MQTT username (default: $DEFAULT_MQTT_USER)"
            echo "  -h, --host <ip/host>    MQTT broker IP/hostname (default: $DEFAULT_MQTT_HOST)"
            echo "      --no-overlay        Skip enabling the Read-Only Overlay File System"
            exit 0
            ;;
        *)
            if [[ -z "$MQTT_PASS" ]]; then
                MQTT_PASS="$1"
            fi
            shift
            ;;
    esac
done

if [[ -z "$MQTT_PASS" ]]; then
    echo "Error: MQTT password is required (pass via --pass 'password' or as first argument)."
    exit 1
fi

# Check if root (/) is mounted as Read-Only OverlayFS
if findmnt -n -o FSTYPE / | grep -q "overlay"; then
    echo "========================================================================"
    echo "WARNING: Read-Only Overlay File System is currently ENABLED!"
    echo "Any changes made right now will be lost when the Pi reboots."
    echo ""
    echo "To unlock the root file system and reboot, run:"
    echo "  sudo raspi-config nonint do_overlayfs 1 && sudo reboot"
    echo "Then re-run this setup script after it reboots."
    echo "========================================================================"
    exit 1
fi

# Check if /boot/firmware is mounted Read-Only
if findmnt -n -o OPTIONS /boot/firmware 2>/dev/null | grep -qE '(^|,)ro(,|$)'; then
    echo "========================================================================"
    echo "WARNING: /boot/firmware is currently mounted Read-Only!"
    echo "Kernel or firmware updates will fail until the boot partition is unlocked."
    echo ""
    echo "To unlock the boot partition immediately, run:"
    echo "  sudo raspi-config nonint disable_bootro && sudo systemctl daemon-reload && sudo mount -o remount,rw /boot/firmware"
    echo "Then re-run this setup script."
    echo "========================================================================"
    exit 1
fi






echo "==> Installing system packages (vim, python3-venv, python3-dev, swig)..."
sudo apt-get update -qq
sudo apt-get install -y -qq vim python3-venv python3-dev swig liblgpio-dev

echo "==> Setting up Python virtual environment..."
mkdir -p "$HOME/blinkt-ha"
python3 -m venv "$HOME/blinkt-ha/venv"
"$HOME/blinkt-ha/venv/bin/pip" install -q blinkt rpi-lgpio ha-mqtt-discoverable

echo "==> Writing blinkt_discovery.py..."
cat << 'EOF' > "$HOME/blinkt-ha/blinkt_discovery.py"
import json
import os
import re
import signal
import socket
import sys
import time
import blinkt
import colorsys
import threading
from ha_mqtt_discoverable import Settings, DeviceInfo
from ha_mqtt_discoverable.sensors import Button, ButtonInfo, Light, LightInfo


MQTT_HOST = os.environ["MQTT_HOST"]
MQTT_PORT = int(os.getenv("MQTT_PORT", "1883"))
MQTT_USER = os.environ["MQTT_USER"]
MQTT_PASS = os.environ["MQTT_PASS"]

RAW_NAME = socket.gethostname()
DEVICE_NAME = RAW_NAME.replace("-", " ").replace("_", " ").title()
DEVICE_ID = re.sub(r"[^a-z0-9_]", "_", RAW_NAME.lower())

mqtt_settings = Settings.MQTT(
    host=MQTT_HOST,
    port=MQTT_PORT,
    username=MQTT_USER,
    password=MQTT_PASS,
)

device_info = DeviceInfo(
    name=DEVICE_NAME,
    identifiers=f"blinkt_{DEVICE_ID}",
    manufacturer="Pimoroni",
    model="Blinkt!",
)

blinkt.set_clear_on_exit(True)
blinkt.clear()
blinkt.show()

pixel_states = {i: [False, 255, 255, 255, 128] for i in range(8)}
lights = {}
strip_lock = threading.Lock()

def startup_sweep():
    print(f"[{DEVICE_NAME}] Connected to MQTT ({MQTT_HOST}). Running startup sweep...", flush=True)
    for i in list(range(8)) + list(range(6, -1, -1)):
        blinkt.clear()
        blinkt.set_pixel(i, 0, 255, 80, 0.15)
        blinkt.show()
        time.sleep(0.05)
    blinkt.clear()
    blinkt.show()
    print(f"[{DEVICE_NAME}] Ready and listening for commands.", flush=True)

def apply_pixel(index):
    with strip_lock:
        is_on, r, g, b, bri = pixel_states[index]
        if is_on:
            blinkt.set_pixel(index, r, g, b, round(bri / 255.0, 2))
            print(f"LED {index + 1}: ON  | RGB=({r}, {g}, {b}) | Brightness={bri}/255", flush=True)
        else:
            blinkt.set_pixel(index, 0, 0, 0, 0)
            print(f"LED {index + 1}: OFF", flush=True)
        blinkt.show()

def make_callback(index):
    def callback(client, user_data, message):
        try:
            payload = json.loads(message.payload.decode())
        except ValueError:
            return

        if "state" in payload:
            pixel_states[index][0] = payload["state"] == "ON"
            if pixel_states[index][0]:
                lights[index].on()
            else:
                lights[index].off()

        if "color" in payload:
            c = payload["color"]
            pixel_states[index][1] = c.get("r", pixel_states[index][1])
            pixel_states[index][2] = c.get("g", pixel_states[index][2])
            pixel_states[index][3] = c.get("b", pixel_states[index][3])
            lights[index].color(
                "rgb",
                {
                    "r": pixel_states[index][1],
                    "g": pixel_states[index][2],
                    "b": pixel_states[index][3],
                },
            )

        if "brightness" in payload:
            pixel_states[index][4] = payload["brightness"]
            lights[index].brightness(payload["brightness"])

        apply_pixel(index)

    return callback

for i in range(8):
    light_info = LightInfo(
        name=f"LED {i + 1}",
        unique_id=f"blinkt_{DEVICE_ID}_led_{i + 1}",
        brightness=True,
        color_mode=True,
        supported_color_modes=["rgb"],
        device=device_info,
    )
    settings = Settings(
        mqtt=mqtt_settings,
        entity=light_info,
        manual_availability=True,
    )
    lights[i] = Light(settings, make_callback(i))
    lights[i].set_availability(True)
    lights[i].off()

def run_rainbow(client, userdata, msg):
    print(f"[{DEVICE_NAME}] Rainbow pulse triggered!", flush=True)
    with strip_lock:
        for tick in range(100):
            for px in range(8):
                r, g, b = [int(v * 255) for v in colorsys.hsv_to_rgb(((tick * 6 + px * 45) % 360) / 360.0, 1.0, 1.0)]
                blinkt.set_pixel(px, r, g, b, 0.7)
            blinkt.show(); time.sleep(0.03)
        for idx, (on, r, g, b, bri) in pixel_states.items():
            blinkt.set_pixel(idx, r if on else 0, g if on else 0, b if on else 0, round(bri / 255.0, 2) if on else 0)
        blinkt.show()

btn_info = ButtonInfo(name="Rainbow Pulse", unique_id=f"blinkt_{DEVICE_ID}_rainbow", icon="mdi:looks", device=device_info)
rainbow_btn = Button(Settings(mqtt=mqtt_settings, entity=btn_info, manual_availability=True), run_rainbow)
rainbow_btn.set_availability(True)

def make_sweep_cb(label, r, g, b):
    def sweep_cb(client, userdata, msg):
        print(f"[{DEVICE_NAME}] {label} sweep triggered!", flush=True)
        with strip_lock:
            for center in (list(range(8)) + list(range(6, -1, -1))) * 4:
                blinkt.clear()
                for offset, bri in [(-1, 0.25), (0, 0.7), (1, 0.25)]:
                    if 0 <= center + offset < 8:
                        blinkt.set_pixel(center + offset, r, g, b, bri)
                blinkt.show()
                time.sleep(0.05)
            for idx, (on, pr, pg, pb, bri) in pixel_states.items():
                blinkt.set_pixel(idx, pr if on else 0, pg if on else 0, pb if on else 0, round(bri / 255.0, 2) if on else 0)
            blinkt.show()
    return sweep_cb

sweep_buttons = []
for label, rgb in [("Green", (0, 255, 80)), ("Red", (255, 0, 0)), ("Yellow", (255, 200, 0))]:
    info = ButtonInfo(name=f"Sweep {label}", unique_id=f"blinkt_{DEVICE_ID}_{label.lower()}_sweep", icon="mdi:led-strip-variant", device=device_info)
    btn = Button(Settings(mqtt=mqtt_settings, entity=info, manual_availability=True), make_sweep_cb(label, *rgb))
    btn.set_availability(True)
    sweep_buttons.append(btn)

startup_sweep()

def handle_exit(sig, frame):
    print(f"[{DEVICE_NAME}] Shutting down, marking entities offline...", flush=True)
    for i in range(8):
        lights[i].set_availability(False)
    rainbow_btn.set_availability(False)
    for b in sweep_buttons:
        b.set_availability(False)
    blinkt.clear()
    blinkt.show()
    sys.exit(0)

signal.signal(signal.SIGINT, handle_exit)
signal.signal(signal.SIGTERM, handle_exit)

signal.signal(signal.SIGINT, handle_exit)
signal.signal(signal.SIGTERM, handle_exit)

while True:
    time.sleep(60)
    for i in range(8):
        lights[i].set_availability(True)
    rainbow_btn.set_availability(True)
    for b in sweep_buttons:
        b.set_availability(True)
EOF

echo "==> Writing environment file (/etc/default/blinkt-ha)..."
sudo bash -c "cat << EOF > /etc/default/blinkt-ha
MQTT_HOST=\"$MQTT_HOST\"
MQTT_USER=\"$MQTT_USER\"
MQTT_PASS=\"$MQTT_PASS\"
EOF"
sudo chmod 600 /etc/default/blinkt-ha

echo "==> Creating and starting systemd service..."
sudo bash -c "cat << EOF > /etc/systemd/system/blinkt-ha.service
[Unit]
Description=Blinkt HA MQTT Discovery Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$USER
WorkingDirectory=$HOME/blinkt-ha
EnvironmentFile=/etc/default/blinkt-ha
ExecStart=$HOME/blinkt-ha/venv/bin/python3 $HOME/blinkt-ha/blinkt_discovery.py
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF"

sudo systemctl daemon-reload
sudo systemctl enable blinkt-ha.service
sudo systemctl restart blinkt-ha.service

# ==============================================================================
# Disable Wi-Fi Power Management on Boot (prevents MQTT packet delays)
# ==============================================================================
echo "==> Configuring systemd to disable Wi-Fi power saving on boot..."
sudo tee /etc/systemd/system/wifi-powersave-off.service > /dev/null <<'EOF'
[Unit]
Description=Disable Wi-Fi Power Management
After=network.target
Wants=network.target

[Service]
Type=oneshot
ExecStart=/usr/sbin/iw dev wlan0 set power_save off
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now wifi-powersave-off.service


if [[ "$SKIP_OVERLAY" == false ]]; then
    echo "==> Enabling Read-Only Overlay File System for safe power unplugging..."
    sudo raspi-config nonint do_overlayfs 0
    sudo raspi-config nonint enable_bootro
fi

echo "========================================================================"
echo "==> Done! '$(hostname)' is registered in Home Assistant."
echo "==> To test live LED commands in your terminal, run:"
echo "      journalctl -u blinkt-ha.service -f"
echo ""
if [[ "$SKIP_OVERLAY" == false ]]; then
    echo "==> Read-Only OverlayFS is configured and will activate on next reboot."
    echo "==> Run 'sudo reboot' now—afterwards, you can safely unplug power anytime!"
else
    echo "==> Skipped Read-Only OverlayFS (--no-overlay)."
    echo "==> Remember to shut down cleanly with 'sudo shutdown -h now' before unplugging."
fi
echo "========================================================================"
