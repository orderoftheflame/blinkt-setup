# blinkt-setup

Turn any Raspberry Pi with a [Pimoroni Blinkt!](https://shop.pimoroni.com/products/blinkt) pHAT into a network-connected status indicator for **Home Assistant** with a single command.

## Features
* **Zero-Config Home Assistant Integration:** Uses MQTT Discovery to automatically register the Pi as a device with **8 individual RGB light entities** (`LED 1` – `LED 8`), each with independent on/off, brightness, RGB colour, and native **`pulse` breathing effect** control (`none` / `pulse`).
* **Built-in Animation Buttons:** Registers **Rainbow Pulse**, **Sweep Green**, **Sweep Red**, and **Sweep Yellow** button entities in Home Assistant that run 3-second visual alerts across the LED strip before automatically restoring every pixel's previous colour, brightness, and pulsing state.
* **Multi-Pi Ready:** Automatically names the device and entity IDs using the Pi's Linux hostname—deploy as many nodes around the house as you like with zero code edits.
* **Online/Offline Availability & Reliable Wi-Fi:** Uses MQTT Last Will and Testament (LWT) for instant offline detection and disables Linux Wi-Fi power saving on boot so commands never stall on a Pi Zero W.
* **Startup Sweep:** Runs a brief green LED sweep on boot to confirm MQTT connection.
* **Unplug-Safe (OverlayFS):** Automatically enables Raspberry Pi OS's Read-Only Overlay File System and write-protected boot partition (unless `--no-overlay` is passed) so you can safely unplug power without corrupting the SD card.



> [!WARNING]
> **Read-Only Mode Enabled by Default**
> This setup is designed to run on a dedicated Raspberry Pi Zero as a single-purpose appliance. By default, the installer enables Raspberry Pi OS's **Read-Only Overlay File System** and write-protects the boot partition so you can safely unplug power anytime without corrupting the SD card.
>
> Any changes, logs, or new software added after rebooting will be lost on power cycle. If you plan to run other services on the same Pi, pass the `--no-overlay` flag during installation.

---

## Prerequisites: Create an MQTT User in Home Assistant

Before setting up your Pis, create a dedicated MQTT user account in Home Assistant (the Mosquitto add-on authenticates against Home Assistant users, and the built-in `homeassistant` user's password is redacted/internal):

1. In Home Assistant, go to **Settings > People > Users** and click **Add User** (bottom right).
2. Set **Name** and **Username** to `mqtt_client` (this matches the script's default username, though you can choose any username and pass `--user`).
3. Enter a **Password** (avoid special characters like `$` or `\` if possible) and save it for the setup command below.
4. Toggle **Can only log in from the local network** ON, leave **Administrator** OFF, and click **Create**.

---

## Quick Start

### 1. Flash Raspberry Pi OS
1. Open **Raspberry Pi Imager** and select **Raspberry Pi OS Lite (32-bit)** (recommended for Pi Zero W).
2. Click **Edit Settings** before writing:
   * Set a unique **hostname** (e.g., `kitchen-blinkt`, `office-blinkt`). *This becomes the device name in Home Assistant.*
   * Configure your **2.4GHz Wi-Fi** and set the country code.
   * Enable **SSH**.

### 2. Run the Installer
Boot the Pi, SSH into it, and run:

```bash
curl -fsSL https://raw.githubusercontent.com/orderoftheflame/blinkt-setup/main/blinkt-setup.sh | bash -s -- --pass 'your_mqtt_password'
```

Once finished, reboot the Pi to lock in the Read-Only Overlay File System:

```bash
sudo reboot
```

### Rapid Onboarding of Multiple Pis
For quicker onboarding of multiple Pis, you can add `blinkt-setup.sh` to the `www` folder on Home Assistant with updated default parameters at the top of the script.

---

## CLI Options

| Flag | Description | Default |
| :--- | :--- | :--- |
| `-p`, `--pass <password>` | MQTT password (**required** unless set in `DEFAULT_MQTT_PASS`) | `""` |
| `-u`, `--user <username>` | MQTT username | `mqtt_client` |
| `-h`, `--host <ip/host>` | MQTT broker IP or hostname | `homeassistant.local` |
| `--no-overlay` | Skip enabling the Read-Only Overlay File System | `false` |

### Examples
**Custom broker IP and username:**
```bash
curl -fsSL https://raw.githubusercontent.com/orderoftheflame/blinkt-setup/main/blinkt-setup.sh | bash -s -- --host 192.168.1.50 --user my_mqtt_user --pass 'your_mqtt_password'
```

**Install without Read-Only OverlayFS (if sharing the Pi with other services):**
```bash
curl -fsSL https://raw.githubusercontent.com/orderoftheflame/blinkt-setup/main/blinkt-setup.sh | bash -s -- --pass 'your_mqtt_password' --no-overlay
```

---

## Updating & Troubleshooting

* **Watch live LED commands:**
  ```bash
  journalctl -u blinkt-ha.service -f
  ```
* **Update script or change MQTT parameters:**
  The installer is safe to re-run at any time—re-running it with updated flags (`--pass`, `--user`, `--host`, or `--no-overlay`) will overwrite `/etc/default/blinkt-ha`, update the Python script, and immediately restart `blinkt-ha.service` with the new settings.
  1. **If Read-Only OverlayFS is enabled**, unlock the root filesystem and reboot first:
     ```bash
     sudo raspi-config nonint do_overlayfs 1 && sudo reboot
     ```
  2. **If `/boot/firmware` is still mounted Read-Only**, unlock it as well:
     ```bash
     sudo raspi-config nonint disable_bootro && sudo systemctl daemon-reload && sudo mount -o remount,rw /boot/firmware
     ```
  3. Re-run the installer one-liner with your updated parameters, then run `sudo reboot` again to re-enable OverlayFS.

---

## Uninstalling

To completely remove the Blinkt! service from a Pi and delete it from Home Assistant:

1. **If Read-Only OverlayFS is enabled**, disable it and reboot first so your changes persist:
   ```bash
   sudo raspi-config nonint do_overlayfs 1 && sudo reboot
   # After rebooting, unlock /boot/firmware:
   sudo raspi-config nonint disable_bootro && sudo systemctl daemon-reload && sudo mount -o remount,rw /boot/firmware
   ```
2. **Stop and remove the service and files** on the Pi:
   ```bash
   sudo systemctl disable --now blinkt-ha.service
   sudo rm -f /etc/systemd/system/blinkt-ha.service
   sudo rm -f /etc/default/blinkt-ha
   sudo systemctl daemon-reload
   rm -rf "$HOME/blinkt-ha"
   ```
3. **Remove the device from Home Assistant:**
   * Go to **Settings > Devices & Services > MQTT > Devices**.
   * Open the Pi's device page, click the **three dots menu (⋮)** in the Device Info card, and select **Delete**.---

## License
This project is licensed under the [MIT License](LICENSE).

