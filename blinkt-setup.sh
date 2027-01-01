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
"$HOME/blinkt-ha/venv/bin/pip" install lgpio ha-mqtt-discoverable

echo "==> Writing blinkt_discovery.py..."
cat << 'EOF' > "$HOME/blinkt-ha/blinkt_discovery.py"
#!/usr/bin/env python3
import atexit
import colorsys
import json
import math
import os
import re
import signal
import socket
import sys
import threading
import time

import lgpio
from ha_mqtt_discoverable import DeviceInfo, Settings
from ha_mqtt_discoverable.sensors import Button, ButtonInfo, Light, LightInfo

# ==============================================================================
# Environment Configuration
# ==============================================================================
MQTT_HOST = os.environ.get("MQTT_HOST", "homeassistant.local")
MQTT_PORT = int(os.environ.get("MQTT_PORT", "1883"))
MQTT_USER = os.environ.get("MQTT_USER", "mqtt_client")
MQTT_PASS = os.environ.get("MQTT_PASS", "")

RAW_HOSTNAME = socket.gethostname().split(".")[0]
SANITIZED_ID = re.sub(r"[^a-z0-9_]", "_", RAW_HOSTNAME.lower()).strip("_") or "blinkt_pi"
BASE_NAME = re.sub(r"-blinkt$", "", RAW_HOSTNAME, flags=re.IGNORECASE).replace("-", " ").title()
DEVICE_NAME = f"{BASE_NAME} Blinkt"

# Blinkt! hardware pins (BCM) & APA102 protocol constants
DAT_PIN = 23
CLK_PIN = 24
NUM_LEDS = 8

hw_lock = threading.Lock()
shutdown_event = threading.Event()
gpio_handle = None

# Track each pixel's state: on/off, RGB (0-255), and brightness (0-255)
pixel_states = [
    {"on": False, "r": 255, "g": 255, "b": 255, "brightness": 128, "effect": "none"}
    for _ in range(NUM_LEDS)
]

# Working buffer of [r, g, b, brightness_5bit (0-31)] pushed to hardware
led_buffer = [[0, 0, 0, 0] for _ in range(NUM_LEDS)]

lights: list[Light] = []
buttons: list[Button] = []


def init_gpio() -> None:
    """Claim Blinkt! DAT and CLK pins once via lgpio."""
    global gpio_handle
    gpio_handle = lgpio.gpiochip_open(0)
    lgpio.gpio_claim_output(gpio_handle, DAT_PIN, 0)
    lgpio.gpio_claim_output(gpio_handle, CLK_PIN, 0)


def cleanup_gpio() -> None:
    """Turn off all LEDs and release GPIO handle cleanly."""
    global gpio_handle
    if gpio_handle is not None:
        try:
            for i in range(NUM_LEDS):
                led_buffer[i] = [0, 0, 0, 0]
            show_leds_locked()
            lgpio.gpiochip_close(gpio_handle)
        except Exception:
            pass
        gpio_handle = None


atexit.register(cleanup_gpio)


def _write_byte(byte: int) -> None:
    """Clock out 8 bits MSB-first to APA102 LEDs."""
    h = gpio_handle
    for bit in (128, 64, 32, 16, 8, 4, 2, 1):
        lgpio.gpio_write(h, DAT_PIN, 1 if (byte & bit) else 0)
        lgpio.gpio_write(h, CLK_PIN, 1)
        lgpio.gpio_write(h, CLK_PIN, 0)


def show_leds_locked() -> None:
    """Push led_buffer to Blinkt! APA102 strip (~2ms on Pi Zero W). Caller holds hw_lock."""
    if gpio_handle is None:
        return
    for _ in range(4):
        _write_byte(0x00)
    for r, g, b, bri_5bit in led_buffer:
        _write_byte(0xE0 | (bri_5bit & 0x1F))
        _write_byte(b & 0xFF)
        _write_byte(g & 0xFF)
        _write_byte(r & 0xFF)
    lgpio.gpio_write(gpio_handle, DAT_PIN, 0)
    for _ in range(36):
        lgpio.gpio_write(gpio_handle, CLK_PIN, 1)
        lgpio.gpio_write(gpio_handle, CLK_PIN, 0)
def restore_tracked_pixels_locked() -> None:
    for i, st in enumerate(pixel_states):
        if st["on"] and st["brightness"] > 0:
            scale = 0.1 + 0.45 * (math.sin(time.monotonic() * 3.0) + 1.0) if st.get("effect") == "pulse" else 1.0
            bri_5bit = max(1, min(31, round((st["brightness"] * scale / 255.0) * 31)))
            led_buffer[i] = [st["r"], st["g"], st["b"], bri_5bit]
        else:
            led_buffer[i] = [0, 0, 0, 0]
    show_leds_locked()



def run_color_sweep(r: int, g: int, b: int, label: str) -> None:
    """Run a back-and-forth color sweep without blocking the MQTT thread."""
    if not hw_lock.acquire(blocking=False):
        print(f"[{DEVICE_NAME}] {label} skipped (animation already running).", flush=True)
        return
    try:
        sequence = list(range(NUM_LEDS)) + list(range(NUM_LEDS - 2, -1, -1))
        for idx in sequence:
            if shutdown_event.is_set():
                break
            for i in range(NUM_LEDS):
                led_buffer[i] = [r, g, b, 8] if i == idx else [0, 0, 0, 0]
            show_leds_locked()
            time.sleep(0.04)
        restore_tracked_pixels_locked()
    finally:
        hw_lock.release()


def run_rainbow_pulse() -> None:
    """Animate a 40-frame 360-degree HSV rainbow wave in ~1.2s total."""
    if not hw_lock.acquire(blocking=False):
        print(f"[{DEVICE_NAME}] Rainbow pulse skipped (animation already running).", flush=True)
        return
    try:
        frames = 40
        for frame in range(frames):
            if shutdown_event.is_set():
                break
            base_hue = (frame / frames) * 360.0
            for pixel in range(NUM_LEDS):
                hue_deg = (base_hue + (pixel * 45.0)) % 360.0
                r_f, g_f, b_f = colorsys.hsv_to_rgb(hue_deg / 360.0, 1.0, 1.0)
                led_buffer[pixel] = [int(r_f * 255), int(g_f * 255), int(b_f * 255), 6]
            show_leds_locked()
            time.sleep(0.03)
        restore_tracked_pixels_locked()
    finally:
        hw_lock.release()
def make_light_callback(idx: int):
    """Create a fast, non-blocking state/color/brightness callback for pixel `idx`."""

    def on_light_command(client, user_data, message):
        payload = message.payload.decode("utf-8").strip()
        try:
            data = json.loads(payload)
        except Exception:
            upper = payload.upper()
            if upper in ("ON", "OFF"):
                data = {"state": upper}
            else:
                return

        with hw_lock:
            st = pixel_states[idx]

            if "state" in data:
                st["on"] = str(data["state"]).upper() == "ON"

            if "color" in data and isinstance(data["color"], dict):
                color = data["color"]
                if "r" in color and "g" in color and "b" in color:
                    st["r"] = max(0, min(255, int(color["r"])))
                    st["g"] = max(0, min(255, int(color["g"])))
                    st["b"] = max(0, min(255, int(color["b"])))

            if "brightness" in data:
                st["brightness"] = max(0, min(255, int(data["brightness"])))
                if st["brightness"] > 0 and str(data.get("state", "ON")).upper() != "OFF":
                    st["on"] = True

            if "effect" in data:
                eff = str(data["effect"]).lower()
                st["effect"] = eff if eff in ("none", "pulse") else "none"

            restore_tracked_pixels_locked()
            is_on = st["on"]
            r, g, b, bri, eff = st["r"], st["g"], st["b"], st["brightness"], st["effect"]

        if idx < len(lights):
            if is_on:
                lights[idx].on()
                lights[idx].brightness(bri)
                lights[idx].color("rgb", {"r": r, "g": g, "b": b})
                lights[idx].effect(eff)
                print(
                    f"[{DEVICE_NAME}] LED {idx + 1}: ON  | RGB=({r}, {g}, {b}) | Brightness={bri}/255 | Effect={eff}",
                    flush=True,
                )

            else:
                lights[idx].off()
                print(f"[{DEVICE_NAME}] LED {idx + 1}: OFF", flush=True)

    return on_light_command


def make_button_callback(label: str, target_fn, *args):
    """Spawn a daemon thread for button animations so MQTT never blocks."""

    def on_button_press(client, user_data, message):
        print(f"[{DEVICE_NAME}] {label} triggered!", flush=True)
        threading.Thread(target=target_fn, args=args, daemon=True).start()

    return on_button_press


def handle_shutdown(signum, frame) -> None:
    """Mark all entities offline, clear LEDs, and exit cleanly."""
    print(f"\n[{DEVICE_NAME}] Shutting down (signal {signum})...", flush=True)
    shutdown_event.set()

    for light in lights:
        try:
            light.set_availability(False)
        except Exception:
            pass

    for btn in buttons:
        try:
            btn.set_availability(False)
        except Exception:
            pass

    with hw_lock:
        cleanup_gpio()

    time.sleep(0.2)
    sys.exit(0)


def main() -> None:
    init_gpio()
    with hw_lock:
        restore_tracked_pixels_locked()

    signal.signal(signal.SIGINT, handle_shutdown)
    signal.signal(signal.SIGTERM, handle_shutdown)

    mqtt_settings = Settings.MQTT(
        host=MQTT_HOST,
        port=MQTT_PORT,
        username=MQTT_USER,
        password=MQTT_PASS,
    )

    device_info = DeviceInfo(
        name=DEVICE_NAME,
        identifiers=[SANITIZED_ID],
        manufacturer="Pimoroni",
        model="Blinkt!",
    )

    print(f"[{DEVICE_NAME}] Connected to MQTT ({MQTT_HOST}). Registering entities...", flush=True)

    for i in range(NUM_LEDS):
        led_num = i + 1
        light_info = LightInfo(
            name=f"LED {led_num}",
            unique_id=f"{SANITIZED_ID}_led_{led_num}",
            object_id=f"{SANITIZED_ID}_led_{led_num}",
            device=device_info,
            brightness=True,
            color_mode=True,
            supported_color_modes=["rgb"],
            effect=True,
            effect_list=["none", "pulse"],
            icon="mdi:led-on",
            manual_availability=True,
        )
        light_settings = Settings(mqtt=mqtt_settings, entity=light_info, manual_availability=True)
        light_entity = Light(light_settings, make_light_callback(i))
        light_entity.set_availability(True)
        light_entity.off()
        lights.append(light_entity)

    button_defs = [
        ("Rainbow Pulse", "rainbow_pulse", "mdi:looks", run_rainbow_pulse, ()),
        ("Sweep Green", "sweep_green", "mdi:led-strip-variant", run_color_sweep, (0, 255, 0, "Green sweep")),
        ("Sweep Red", "sweep_red", "mdi:led-strip-variant", run_color_sweep, (255, 0, 0, "Red sweep")),
        ("Sweep Yellow", "sweep_yellow", "mdi:led-strip-variant", run_color_sweep, (255, 200, 0, "Yellow sweep")),
    ]

    for name, slug, icon, fn, fn_args in button_defs:
        btn_info = ButtonInfo(
            name=name,
            unique_id=f"{SANITIZED_ID}_{slug}",
            object_id=f"{SANITIZED_ID}_{slug}",
            device=device_info,
            icon=icon,
            manual_availability=True,
        )
        btn_settings = Settings(mqtt=mqtt_settings, entity=btn_info, manual_availability=True)
        btn_entity = Button(btn_settings, make_button_callback(name, fn, *fn_args))
        btn_entity.set_availability(True)
        buttons.append(btn_entity)

    print(f"[{DEVICE_NAME}] Running startup sweep...", flush=True)
    run_color_sweep(0, 255, 0, "Startup green sweep")
    print(f"[{DEVICE_NAME}] Ready and listening for commands.", flush=True)

    while not shutdown_event.is_set():
        with hw_lock:
            pulsing = any(st["on"] and st.get("effect") == "pulse" for st in pixel_states)
            if pulsing:
                restore_tracked_pixels_locked()
        shutdown_event.wait(timeout=0.033 if pulsing else 0.5)



if __name__ == "__main__":
    main()
EOF

echo "==> Writing environment file (/etc/default/blinkt-ha)..."
sudo tee /etc/default/blinkt-ha > /dev/null <<EOF
MQTT_HOST=${MQTT_HOST}
MQTT_USER=${MQTT_USER}
MQTT_PASS=${MQTT_PASS}
EOF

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
