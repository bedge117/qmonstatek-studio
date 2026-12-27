# qMonstatek Studio

The desktop companion app for **[M1OS](https://github.com/bedge117/M1OS)** — the
modular "flash once, add apps" firmware for the [Monstatek M1](https://monstatek.com)
multi-tool. Studio installs and updates M1OS and the ESP32-C6 radio, installs
apps from the **App Catalog** straight to the device's SD card (no reflashing),
mirrors the screen, manages files, and recovers a bricked M1 over DFU or SWD.

> **Studio vs. the classic app.** M1OS is a different product line from the
> classic, fully-bundled C3 firmware. If your M1 runs classic C3 firmware, use
> the regular **[qMonstatek](https://github.com/bedge117/qMonstatek)** app.
> Studio manages **M1OS**. The two install side by side (Studio's executable is
> `qmstudio.exe`) and can run at the same time against two different M1s. When
> Studio detects a classic C3 device it offers to hand off to qMonstatek — or to
> install M1OS onto it.

---

## For Users

### Install

Download the latest installer from the [Releases](../../releases) page and run
it:

- **`qMonstatekStudio_vX.Y.Z_setup.exe`** — the Windows installer. Everything is
  bundled: the DFU flash tool (`stm32prog/`, built on ST's CubeProgrammer API),
  Qt runtime, and databases. Installs as **qMonstatek Studio** and runs as
  `qmstudio.exe`.
- Studio **self-updates** — it checks its own release feed and offers to install
  new versions from inside the app (Update All → qMonstatek app, or the About
  page).

Connect your M1 via USB-C and it auto-detects on its COM port.

### Getting onto M1OS

- **Already on M1OS or classic C3 firmware** → **Update All** flashes the latest
  M1OS to the spare bank and the latest ESP32 firmware over USB, then reboots
  into the new build. No cables, no DFU.
- **On genuine stock (Monstatek) firmware** → the update link isn't available,
  so Studio routes you to **DFU Flash**. Put the M1 in DFU mode, download the
  latest M1OS, and flash it once — after that, Update All keeps it current.

### Features

- **App Catalog** — browse and install `.m1app` apps (games, WiFi/BLE/NFC/RFID/
  Sub-GHz/IR tools, and more) directly to `0:/apps/` on the SD card over the
  file link. No reflashing, and updates are one click. Apps come from the
  [M1OS SDK catalog](https://github.com/bedge117/m1os-sdk).
- **Update All** — one-click flash of the latest M1OS host firmware **and** ESP32
  brain, pulled from GitHub releases. Update both chips or just one.
- **Device Info** — firmware version, battery, SD card, and ESP32 status.
- **Firmware Update / ESP32 Update** — manual per-chip flashing.
- **Dual Boot** — view and swap the two firmware banks.
- **DFU Flash / SWD Recovery** — recover an unresponsive or bricked M1 (see
  below).
- **Factory Restore** — return a device to stock.
- **Screen Mirror** — live view of the M1's display.
- **File Manager** — browse and manage the SD card.
- **Menu Customize** — reorder and toggle the M1OS on-device menu.
- **Settings / Debug Terminal** — app configuration and a live RPC log.

### Recovery — DFU Flash & SWD Recovery

Both recovery screens **download the latest M1OS from GitHub** (no firmware is
bundled in the app — the newest M1OS is the recovery image). Once the M1 is
talking to Studio again, Update All installs the ESP32 firmware and any further
updates.

**Enter DFU mode:**

1. Power the M1 off (Settings → Power → Power Off → Right).
2. With the USB-C cable attached, press and hold **Up** first, then add **OK**,
   for about 5 seconds (the screen stays dark). The M1 appears on your PC as an
   "STM32 DFU device."
3. Open Studio → **DFU Flash** → **Download latest M1OS firmware** → **Flash**.

To exit DFU without flashing, hold **Right + Back** to reboot.

**SWD Recovery** is for a hard brick that won't enter DFU — it flashes over the
SWD debug pins (requires a compatible probe / wiring; see the in-app guide).

> On **macOS/Linux** the app runs without install, but the DFU feature relies on
> STM32CubeProgrammer, which is not bundled — install it separately (see the
> Linux notes below). Everything else works without it.

---

## For Developers

### Build an app for the catalog

You don't need to touch the firmware to write an app. M1OS exports a large API;
you build a small `.m1app` against the SDK, test it on hardware, and open a pull
request. The catalog + contributor guide live in the SDK repo:

**https://github.com/bedge117/m1os-sdk** — see `CONTRIBUTING.md` and the
`.github/PULL_REQUEST_TEMPLATE.md` submission checklist.

### The M1OS ecosystem

| Repo | What it is |
|------|-----------|
| [M1OS](https://github.com/bedge117/M1OS) | The modular host firmware (STM32H573). |
| [m1-esp32-brain](https://github.com/bedge117/m1-esp32-brain) | ESP32-C6 radio firmware (WiFi/BLE/802.15.4). |
| [m1os-sdk](https://github.com/bedge117/m1os-sdk) | App SDK, the App Catalog, and contributor workflow. |
| [qMonstatek](https://github.com/bedge117/qMonstatek) | The classic companion app for classic C3 firmware. |

Studio's update sources are fixed to this family — M1OS for the host, and
`m1-esp32-brain` for the ESP — so users always land on the right firmware.

### Building Studio from source (Windows)

**Requirements:** Qt 6.4+ (MinGW 64-bit), CMake 3.21+, MinGW GCC (ships with Qt).

```bash
cd qmonstatek-studio
mkdir build && cd build
cmake .. -G "MinGW Makefiles" -DCMAKE_PREFIX_PATH="C:/Qt/6.4.2/mingw_64"
mingw32-make -j8
```

The executable is at `build/src/qmstudio.exe`.

To run or package it, the `deploy/` folder needs the Qt runtime plus the
`stm32prog/` (DFU tool + CubeProgrammer API), `Data_Base/`, and `translations/`
folders next to the exe. The installer (`installer/qmonstatek.iss`, built with
Inno Setup) bundles all of it.

### Building from source (macOS)

**Requirements:** Qt 6 for macOS with the Qt Serial Port module, CMake 3.21+, Xcode
command line tools. Tested with Qt 6.11.3.

```bash
QT_DIR=~/Qt/6.11.3/macos SKIP_STM32PROG=1 ./packaging/build_macos_dmg.sh
```

This creates a universal (Apple Silicon + Intel) `.dmg` for macOS 13 and later. Leave
out `SKIP_STM32PROG=1` to bundle an installed STM32CubeProgrammer for DFU Flash.
The build isn't notarized, so other Macs need **System Settings → Privacy & Security →
Open Anyway** on first launch.

### Building from source (Linux)

**Requirements:** Qt 6 (Core, Gui, Quick, SerialPort, Network, Widgets), CMake
3.21+, GCC/Make.

On Arch / EndeavourOS:

```bash
sudo pacman -S base-devel cmake qt6-base qt6-declarative qt6-serialport
cd qmonstatek-studio && mkdir build && cd build
cmake .. && make -j$(nproc)
```

The executable is generated at `build/src/qmstudio`.

**Serial permissions:** add your user to the `uucp` or `dialout` group
(`sudo usermod -aG uucp $USER`, then log out and back in).

**DFU on Linux:** install STM32CubeProgrammer (e.g. `yay -S stm32cubeprog`) so
`STM32_Programmer_CLI` is on PATH, and install the udev rule for the DFU device:

```bash
echo 'SUBSYSTEM=="usb", ATTRS{idVendor}=="0483", ATTRS{idProduct}=="df11", MODE="0666"' | sudo tee /etc/udev/rules.d/99-stm32-dfu.rules
sudo udevadm control --reload-rules && sudo udevadm trigger
```

---

## License

Provided as-is for use with Monstatek M1 devices.
