<div align="center">

# addioCable

### Wireless Apple CarPlay & Wireless Android Auto for Hyundai/Kia Gen5W_L — No Dongle Required

[![Status](https://img.shields.io/badge/status-working-2ea44f?style=flat-square)](docs/SUPPORTED.md)
[![Firmware](https://img.shields.io/badge/software-260128%20%7C%20260820-0969da?style=flat-square)](docs/SUPPORTED.md)
[![Audio](https://img.shields.io/badge/audio-glitch--free-2ea44f?style=flat-square)](docs/fixAudio.md)
[![Uninstall](https://img.shields.io/badge/uninstall-100%25%20reversible-6f42c1?style=flat-square)](#how-to-uninstall-back-to-100-factory)
[![License](https://img.shields.io/badge/license-GPL--3.0--or--later-blue?style=flat-square)](LICENSE)

*Get in your car and drive — CarPlay & Android Auto start automatically over 5 GHz Wi-Fi.*
*No external adapter box. No cable. No permanent firmware changes. 100% reversible in 20 seconds.*

[Will It Work on My Car?](#will-it-work-on-my-car) · [Install Guide](#how-to-install) · [How to Update](#how-to-update-later) · [How to Uninstall](#how-to-uninstall-back-to-100-factory) · [FAQ](#frequently-asked-questions) · [For Developers](#for-developers--advanced-users)

</div>

---

## Will It Work on My Car?

Check **3 things** before you start (takes 30 seconds in your car):

1. **Supported car model (Linux Gen5W_L infotainment — *not* ccNC):**
   - **Hyundai IONIQ 6** — Verified
   - **Hyundai Inster** — Verified
   - **Hyundai IONIQ 5** — Supported (Gen3 cluster & imperial miles/yards verified)
   - *Not supported:* Android-based Gen5W screens, ccNC screens, or cars without a Wi-Fi chip inside the head unit (some Kia EV6 trims).
2. **Software version ends in `260128` or `260820`:**
   - In your car, open **Settings -> General -> Version Info** and check the last 6 digits of **Software Version** (e.g., `...S5W_L.001.001.260128` or `...260820`).
3. **Your head unit is already rooted/jailbroken** (e.g. SINON) so it can run a `payload.sh` script from a USB stick.

> [!TIP]
> **Built-in safety check:** Before installing anything, the USB stick checks your exact car software and Wi-Fi hardware. If your car isn't supported, it stops immediately, writes why to `INSTALL.log` on the stick, and **changes nothing**.

See [docs/SUPPORTED.md](docs/SUPPORTED.md) for the full compatibility table.

---

## What Works

| Feature | Status | Notes |
|---|:---:|---|
| **Wireless Apple CarPlay** | **Working** | Connects automatically when you start the car (verified on IONIQ 6 & Inster) |
| **Wireless Android Auto** | **Working (new)** | 5 GHz 80 MHz Wi-Fi & 60 FPS video; choose CarPlay, Android Auto, or **Both** during setup |
| **Switching between multiple phones** | **Working** | Tap the projection icon next to any paired phone in **Settings -> Device Connections -> Phone Connection** |
| **Music & audio quality** | **Working** | Glitch-free music, Siri / Google Assistant, and phone calls |
| **Dashboard & HUD turn-by-turn directions** | **Working** | Works with **Apple Maps** and **Google Maps**, in **km/m** or **miles/yards** *(Waze does not send cluster directions)* |
| **Now Playing & album art** | **Working** | Shows track info and album cover on the head unit and dashboard |
| **Screen sharpness / layout** | **Working** | Matches wired CarPlay scaling (including iPhone Smart Display Zoom) |
| **Wired USB CarPlay / Android Auto** | **Working** | Still works normally whenever you plug in a cable |
| **Bluelink / Kia Connect** | **Untouched** | Uses the car's cellular modem — addioCable never touches Bluelink |

---

## How to Install

You do **not** leave the USB stick plugged into your car. You only plug it in once (~20 seconds) to install, then unplug it and put it in your glovebox.

### Before You Start (One-Time Only)

You need a **Mac or Linux computer** (for the initial build), your **jailbreak USB stick**, and these free tools installed once:

- **macOS:**
  ```sh
  brew install zig llvm rustup python3
  rustup default stable
  rustup target add x86_64-unknown-linux-musl
  ```
- **Linux (Debian / Ubuntu):**
  Install `zig`, `llvm`/`clang`, `python3`, and `rustup` (from [rustup.rs](https://rustup.rs)), then run:
  ```sh
  rustup target add x86_64-unknown-linux-musl
  ```

### Step 1 — Download addioCable

```sh
git clone https://github.com/LocalPaperAI/addioCable-HyundaiCarplay.git
cd addioCable-HyundaiCarplay
```

### Step 2 — Run the Guided Installer

Plug your jailbreak USB stick into your computer and run **one command**:

```sh
./install.sh
```

Here is what `./install.sh` will walk you through automatically:
1. **Pick your USB stick** (auto-detected).
2. **Choose your wireless mode:**
   - `1)` Apple CarPlay only
   - `2)` Android Auto only
   - `3)` **Both Apple CarPlay & Android Auto** *(recommended)*
3. **First time only — copy 4 files from your car over SSH:**
   Because Hyundai/LG system files are copyrighted and cannot be hosted on GitHub, `./install.sh` asks for your car's Wi-Fi IP address and copies them from your own car once. *(You **never** need to do this step again for future updates!)*
4. **Build & copy to your USB stick:** Builds everything (~30 seconds), copies it onto your USB stick, and verifies every file automatically.

When it says **`USB stick is ready!`**, safely eject the USB stick.

### Step 3 — Plug Into Your Car (Takes ~20 Seconds)

> [!NOTE]
> Always do this **parked** with the car in **READY** mode (not just Accessory, so your 12 V battery doesn't drain).

1. Turn the car **ON** and wait until the home screen finishes loading.
2. Plug the USB stick into the car's **front USB data port**.
3. Wait **15–30 seconds** — the installer checks your car, installs addioCable, and **reboots the screen automatically**.
4. **Unplug the USB stick** while the screen is restarting (Hyundai logo).

### Step 4 — Pair Your Phone Once

1. On your car screen, open **Settings -> Device Connections -> Bluetooth -> Add New** and pair your phone as usual.
   - **iPhone:** Tap **"Use CarPlay"** when prompted on your phone. Done!
   - **Android:** Make sure **Wireless Android Auto** is turned ON in your phone's Android Auto settings, then accept the prompt. Done!
2. Next time you get in the car, it connects automatically in a few seconds.

> **Have two phones in the car?**
> Open **Settings -> Device Connections -> Phone Connection** on the car screen and tap the **projection icon** next to whichever phone you want to switch to (works between iPhone and Android too!).

---

## How to Update Later

**You do NOT need to uninstall first, re-pair Bluetooth, or copy files from your car again.**

Just plug your USB stick into your computer and run:

```sh
cd addioCable-HyundaiCarplay
git pull
./install.sh
```

Then plug the USB stick into your parked car, wait for the automatic screen reboot, and unplug it. Your paired phones and Wi-Fi password stay intact.

---

## How to Uninstall (Back to 100% Factory)

addioCable **never modifies your car's factory firmware partitions**. You can remove it completely anytime in ~20 seconds using **whichever method is easiest for you**:

### Option A — No Terminal Required *(Works on Windows, Mac, Linux, or even a phone!)*

1. Plug your addioCable USB stick into any computer (or phone with a USB adapter).
2. Create a blank, empty text file named **`uninstall.txt`** (or **`uninstall`**) directly on the main folder of the USB stick (next to `payload.sh`).
   - *On Windows:* Right-click inside the USB drive -> **New -> Text Document** -> name it `uninstall.txt` -> press Enter.
3. Eject the USB stick, plug it into your parked car (car ON, screen loaded), wait **10–20 seconds** for the screen to reboot automatically, and unplug the stick.

Your car reboots **100% stock** and writes `UNINSTALLED.txt` on the USB stick to confirm.

### Option B — One Command *(macOS / Linux)*

```sh
./uninstall.sh
```

It auto-detects your USB stick, arms the uninstall, and tells you when to eject. Plug the stick into your car, wait for the automatic reboot, and unplug it.

### Option C — Over SSH *(No USB Stick Needed)*

If you have SSH access to the car:
```sh
sh /rw_data/om/iap2/iap2_bridge.sh uninstall
```

### Want to Temporarily Pause It Without Uninstalling? *(e.g. to use Home Wi-Fi / SSH)*

Create an empty file named **`disable-ap`** on the USB stick and plug it into the car -> it reboots into stock mode (normal home Wi-Fi & SSH).
Whenever you want Wireless CarPlay/Android Auto back, create an empty file named **`enable-ap`** on the stick and plug it in.

---

## Frequently Asked Questions

<details>
<summary><strong>Do I have to keep the USB stick plugged into my car?</strong></summary>

**No!** Once the screen finishes rebooting after installation, unplug the USB stick and store it in your glovebox. addioCable runs straight from the car's internal storage (`/rw_data`). Keep the USB stick handy in case you ever want to update, switch modes, grab logs, or uninstall.
</details>

<details>
<summary><strong>Does this break Bluelink / Kia Connect?</strong></summary>

**No.** Bluelink uses the car's built-in cellular modem, which addioCable never touches. (Only the car's *home Wi-Fi* client shares the Wi-Fi chip with the CarPlay/AA hotspot, so leave the car's Wi-Fi client turned off while using wireless projection.)
</details>

<details>
<summary><strong>Does wired USB CarPlay / Android Auto still work?</strong></summary>

**Yes.** If you ever plug in a USB cable, wired CarPlay / Android Auto still works normally.
</details>

<details>
<summary><strong>Can I switch between CarPlay-only, Android Auto-only, or Both later?</strong></summary>

**Yes!** Either run `./install.sh --carplay`, `./install.sh --aa`, or `./install.sh --both`, **or** without a terminal just create an empty file named `mode-carplay`, `mode-aa`, or `mode-both` at the top level of your USB stick and plug it into the car (it updates the setting and reboots).
</details>

<details>
<summary><strong>Why can't I just download a ready-to-use zip file without copying files from my car?</strong></summary>

Building the bridge requires 4 small system files from Hyundai/LG's firmware (`vbtd-51`, `libCarPlayAppFramework.so`, `libc.so.6`, `libdlt.so.2.17.0`). Those files are proprietary to Hyundai/LG and cannot legally be redistributed on GitHub, so `./install.sh` copies them directly from your own car once and keeps them locally on your computer (never uploaded anywhere).
</details>

<details>
<summary><strong>What if something goes wrong or the screen freezes?</strong></summary>

1. addioCable has a built-in **boot safety guard**: if the system ever fails to start cleanly twice in a row, it automatically falls back to stock mode on the next boot.
2. You can also press the tiny **pinhole reset button** next to the climate/media controls (using a paperclip/SIM ejector) to restart the infotainment screen immediately, or use **`uninstall.txt`** on the USB stick to revert to 100% factory stock.
</details>

---

## For Developers & Advanced Users

Everything under the hood is preserved and documented in full:

- **Detailed Guides:**
  - [docs/INSTALL.md](docs/INSTALL.md) — Full step-by-step install, update, mode switching, and troubleshooting guide
  - [docs/SUPPORTED.md](docs/SUPPORTED.md) — Supported vehicles, firmware builds, and exact SHA-256 preflight hashes
  - [docs/REPRODUCE.md](docs/REPRODUCE.md) — Manual from-scratch build commands & verification hashes
  - [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — Data path, boot sequence, and OEM integration
  - [docs/fixAudio.md](docs/fixAudio.md) — Root cause and fix for the wireless AirPlay audio stutter (`frames=1`, `ema_ms=500`)
  - [docs/RUNBOOK.md](docs/RUNBOOK.md) & [docs/TESTING.md](docs/TESTING.md) — Operations runbook & car verification checklists
  - [usb-control/README.md](usb-control/README.md) — Offline USB stick markers & log collection
  - [CHANGELOG.md](CHANGELOG.md) — Full release history

<details>
<summary><strong>How It Works (Architecture Diagram)</strong></summary>

```mermaid
flowchart LR
  subgraph Phone["Phone (iOS / Android)"]
    ios["CarPlay (iAP2 + AirPlay)"]
    aa["Android Auto (BT WPP + TCP :5288)"]
  end

  subgraph HU["Head Unit (Linux Gen5W_L)"]
    vbtd["patched vbtd<br/>(/tmp/vbtd)"]
    iap2bt["iap2bt (LIVI + WPP)<br/>MFi + HUD + Switcher :7099"]
    wlan["wlan0 · 5 GHz VHT80 AP<br/>IONIQ6-CarPlay / Inster-CarPlay"]
    app["AppProjection<br/>(stock AirPlay + AA receiver)"]
    shim["libcpaac.so<br/>(bind-mounted shim)"]
    alsa["DeviceALSA<br/>plug:main_mixer"]
  end

  ios -- "BT RFCOMM · iAP2" --> vbtd
  aa -- "BT RFCOMM · WPP" --> vbtd
  vbtd -- "RX/TX FIFOs" --> iap2bt
  iap2bt -- "5 GHz Wi-Fi creds + StartSession" --> ios
  iap2bt -- "5 GHz Wi-Fi creds (WPP)" --> aa
  ios -- "5 GHz Wi-Fi · AirPlay :7000" --> wlan --> app
  aa -- "5 GHz Wi-Fi · AA TCP :5288" --> wlan --> app
  app -. "AAC/Opus · playout fix · TCP 6MB + VideoSink · iAP2/AA ctrl" .-> shim
  app -- "PCM" --> alsa
```

- **Bluetooth bootstrap:** A runtime-patched copy of `vbtd` taps SPP bytes to `iap2bt`, which authenticates CarPlay via the car's MFi chip and routes Android Auto Bluetooth WPP frames to `libcpaac.so`.
- **In-process shim (`libcpaac.so`):** Bind-mounted over `/app/lib/libCarPlayAppFramework.so` *before* `AppProjection` starts (keeping `AppProjection` signature-intact). Handles AAC-LC 102 / Opus audio, exact-frame playout (`frames=1`) + per-handle EMA (`ema_ms=500`), in-session iAP2 & NowPlaying bridging, native `liblinux-head-unit.so` WPP injection, 6 MB TCP autotuning + WMM `AC_VI` QoS on `:5288`, `VideoSink` `maxUnacked=8`, and clean cross-protocol switch teardown.

</details>

<details>
<summary><strong>All Offline USB Control Markers</strong></summary>

Drop an empty file with any of these names at the root of the USB stick and plug it into the car (renamed to `<marker>.done` after running so it never loops):

| Marker | Reboot? | Effect |
|---|:---:|---|
| `uninstall` or `uninstall.txt` | Yes | Complete removal + reboot to 100% factory stock (writes `UNINSTALLED.txt`) |
| `mode-carplay` / `mode-aa` / `mode-both` | Yes | Switch wireless mode offline |
| `disable-ap` / `enable-ap` | Yes | Temporarily pause addioCable (stock home Wi-Fi + SSH) or re-enable it |
| `collect` / `collect-keep` | No | Copy logs & diagnostics to `collected/` and `diag/` on the USB stick |
| `hudshim-off` / `hudshim-on` | No / Yes | Disable or re-enable the early `libhudshim.so` cluster compass filter (on by default) |
| `flight-box` / `flight-off` | No | Start or stop the persistent low-wear in-drive anomaly recorder |
| `diag-on` / `diag-off` | No | Toggle heavy diagnostics (off by default to reduce eMMC wear) |
| `sniff-on` / `sniff-off` | Yes | Toggle 15-minute UDP pcap capture on `wlan0` at boot (off by default) |
| `frames-on` / `frames-off` | No | Live A/B toggle for exact-frame playout timeline (default: on) |
| `delay-on` / `delay-off` | No | Live A/B toggle for `snd_pcm_delay` 500 ms EMA (default: on) |
| `reboot` | Yes | Clean head-unit reboot without pressing the pinhole button |

See [usb-control/README.md](usb-control/README.md) for details.

</details>

<details>
<summary><strong>Manual Build Commands & Repository Map</strong></summary>

```sh
# Manual build equivalent of ./install.sh:
HOST=<ssh-user>@<unit> PORT=2222 build/iap2-bridge/collect_from_unit.sh
build/iap2-bridge/build_iap2bt.sh
scripts/build-socketonly-shim.sh
CPINC=/tmp/cpaac-sock/cpaac.inc build/iap2-bridge/make_bundle.sh
scripts/make-release.sh
./install.sh --both /Volumes/<STICK>
```

| Path | Role |
|---|---|
| [install.sh](install.sh) / [uninstall.sh](uninstall.sh) | Guided installer/updater and auto-detecting uninstaller |
| [vendor/cpaac.c](vendor/cpaac.c) / [vendor/aawireless.c](vendor/aawireless.c) | `libcpaac.so` shim (audio, playout fix, NowPlaying, Android Auto WPP + TCP/VideoSink acceleration, switch teardown) |
| [templates/iap2_bridge.sh.in](templates/iap2_bridge.sh.in) | Head-unit orchestration (`boot`, `bootrun`, `on`, `status`, `off`, 5 GHz VHT80 AP, UI overlays) |
| [usb-control/payload.sh](usb-control/payload.sh) | Offline USB stick controller (preflight, deploy, rollback, markers) |
| [build/iap2-bridge/](build/iap2-bridge/) | Host build toolchain (`collect_from_unit.sh`, `mkpatch_mac.py`, `cave.s`, `build_cpaac_zig.sh`, `make_bundle.sh`) |
| [scripts/](scripts/) | `preflight.sh`, `make-release.sh`, `build-socketonly-shim.sh`, `flight_watch.sh`, `probe-wifi.sh` |
| [third_party/ioniq5-mods/](third_party/ioniq5-mods/) | Vendored GPL-3.0 upstream base (`iap2bt` Rust daemon + `opus-1.6.1`) |

</details>

<details>
<summary><strong>Hardware Specs & Roadmap</strong></summary>

| | |
|---|---|
| **Vehicles** | **Hyundai IONIQ 6** (verified), **Hyundai Inster** (verified), **Hyundai IONIQ 5** (verified imperial HUD / Gen3 cluster) — Linux Gen5W_L |
| **Firmware** | `S5W_L.001.001.260128` / `S5W_L.001.001.260820` (universal bundle) |
| **SoC / OS** | Intel Atom A3930 · Linux 4.1 · glibc 2.25 |
| **Wi-Fi / BT** | Broadcom BCM4359 (`bcmdhd` PCIe/SDIO, 5 GHz VHT80) · `vbtd-51` |

**Roadmap tracks:**
- [Vehicle CAN / D-Bus Mapping Toolkit](docs/TODO-VEHICLE-MAPPING.md)
- [EV Routing in Apple Maps](docs/TODO-EV-ROUTING.md)
- [CarPlay Ultra via LIVI](docs/TODO-CARPLAY-ULTRA-LIVI.md)

</details>

---

## Credits & License

Built on `ioniq5-mods` by **cloudpapi** and [LIVI](https://github.com/f-io/LIVI) (**GPL-3.0-or-later**):
- **Hyundai Inster `2D` cluster CAN layout:** informed by [cohaolain/ndg](https://github.com/cohaolain/ndg), road-tested on Inster by **Keevy**
- **Early zero-restart `libhudshim.so` compass filter & `> 1 km` cluster TBT traces:** **[Kelyaenn](https://github.com/kelyaenn)**
- **Imperial miles/yards Gen3 cluster TBT support (verified on IONIQ 5):** **[Will Wilson (@thewillwilson)](https://github.com/thewillwilson)**
- **Linux host build support & Wireless Android Auto / multi-device feedback:** **[Lucy (@GooseyTheLucy)](https://github.com/GooseyTheLucy)**

See [LICENSE](LICENSE) and [NOTICE.md](NOTICE.md). Proprietary Hyundai/LG binaries, Wi-Fi passwords (`AP.txt`), and unit logs are strictly excluded and never committed.
