# Step-by-Step Install, Update & Uninstall Guide

This guide walks you through installing, updating, or removing **addioCable** (Wireless Apple CarPlay & Wireless Android Auto) on a rooted **Hyundai/Kia Linux Gen5W_L** head unit (`260128` or `260820`).

> [!IMPORTANT]
> **Safety first:** Always plug in the USB stick while **parked** with the car in **READY** mode (engine/EV system ON — not just Accessory, which can drain the 12 V battery). Never modify the head unit while driving.

---

## 1. What You Need

1. **A supported, already-rooted car** (software version ending in `260128` or `260820` — check in **Settings -> General -> Version Info**; see [SUPPORTED.md](SUPPORTED.md)).
2. **Your jailbreak USB stick** (FAT32 or exFAT — the same USB stick your jailbreak/SINON uses).
3. **A Mac or Linux computer** to prepare the USB stick *(for uninstalling later, even a Windows PC or phone works — no computer tools needed)*.

### One-Time Computer Tools Setup

You only install these tools once:

- **macOS (with [Homebrew](https://brew.sh)):**
  ```sh
  brew install zig llvm rustup python3
  rustup default stable
  rustup target add x86_64-unknown-linux-musl
  ```
- **Linux (Debian / Ubuntu):**
  Install `zig`, `llvm`/`clang`, `python3`, and Rust via [rustup.rs](https://rustup.rs), then run:
  ```sh
  rustup target add x86_64-unknown-linux-musl
  ```

---

## 2. First-Time Install

### Step A — Prepare the USB Stick on Your Computer

1. Download the repository:
   ```sh
   git clone https://github.com/LocalPaperAI/addioCable-HyundaiCarplay.git
   cd addioCable-HyundaiCarplay
   ```
2. Plug your jailbreak USB stick into your computer and run:
   ```sh
   ./install.sh
   ```
3. Follow the simple prompts on screen:
   - **Select your USB stick** (automatically detected).
   - **Pick your wireless mode:**
     - `1)` Apple CarPlay only
     - `2)` Android Auto only
     - `3)` **Both Apple CarPlay & Android Auto** *(recommended)*
   - **First time only — copy 4 system files from your car over SSH:**
     Because Hyundai/LG system files cannot be uploaded to GitHub, `./install.sh` asks for your car's IP address on your home Wi-Fi (default SSH user `sinon`, port `2222`) and copies the 4 required files from your car onto your computer. *(You never need to repeat this step for future updates.)*
   - `./install.sh` automatically compiles everything, copies the bundle to your USB stick, and verifies every file with `SHA256SUMS`.
4. Safely **eject** the USB stick once it says `USB stick is ready!`.

*(Power users: you can also run `./install.sh --both /Volumes/<STICK>`, `./install.sh --carplay /Volumes/<STICK>`, or `./install.sh --aa /Volumes/<STICK>` non-interactively.)*

### Step B — Install in Your Car (~20 Seconds)

1. Turn your car **ON (READY)** and wait until the infotainment home screen is completely loaded.
2. Plug the USB stick into the **front USB data port** (the same port you use for wired CarPlay).
3. Wait **15–30 seconds** without touching anything:
   - First, the installer runs a **safety preflight check** (`scripts/preflight.sh`). If your car's firmware or Wi-Fi hardware doesn't match, it stops immediately without changing a single file and explains why in `INSTALL.log` on the stick.
   - If your car matches, it installs addioCable, enables autostart, and **reboots the screen automatically**.
4. **Unplug the USB stick** while the screen is restarting (Hyundai logo). You do **not** leave the USB stick in the car!

### Step C — Pair Your Phone Once

1. On the car screen, go to **Settings -> Device Connections -> Bluetooth -> Add New**.
2. Pair your phone over Bluetooth:
   - **iPhone:** Tap **"Use CarPlay"** when iOS prompts you. Wireless CarPlay will launch over the car's 5 GHz Wi-Fi hotspot (`IONIQ6-CarPlay` or `Inster-CarPlay`).
   - **Android:** Make sure **Wireless Android Auto** is enabled in your phone's Android Auto settings, then accept the prompt. Wireless Android Auto will launch over the 5 GHz hotspot.
3. Next time you start the car, it connects automatically in a few seconds.

### Switching Between Two Phones in the Car

If both an iPhone and an Android phone (or two iPhones / two Android phones) are paired:
1. Open **Settings -> Device Connections -> Phone Connection** on the car screen.
2. Tap the **projection icon** next to the phone you want to switch to.
3. addioCable cleanly disconnects the active phone and starts wireless projection on the phone you tapped (even if its Bluetooth wasn't connected yet).

---

## 3. How to Update Later

When a new version of addioCable is released, **you do NOT need to uninstall, re-pair Bluetooth, or copy files from your car again.**

Just plug your USB stick into your computer and run:

```sh
cd addioCable-HyundaiCarplay
git pull
./install.sh
```

`./install.sh` automatically detects that source files changed, rebuilds the updated files, copies them to your USB stick, and verifies `SHA256SUMS`. Plug the stick into your parked car, wait for the automatic reboot, and unplug it. Your paired phones and Wi-Fi password are kept intact.

---

## 4. How to Switch Wireless Mode Later (CarPlay / Android Auto / Both)

You can switch modes anytime without re-copying car files:

- **With your computer:** Run `./install.sh --carplay`, `./install.sh --aa`, or `./install.sh --both` and plug the stick into the car.
- **Without a terminal (any OS):** Create an empty file named `mode-carplay`, `mode-aa`, or `mode-both` at the top level of your USB stick and plug it into the car. It updates `/rw_data/om/iap2/mode.conf` and reboots automatically.

---

## 5. How to Uninstall (100% Back to Factory)

addioCable **never touches your car's factory firmware partitions**. Pick whichever uninstall method is easiest for you:

### Method 1 — No Terminal Needed *(Windows, Mac, Linux, or Phone)*

1. Plug your addioCable USB stick into any computer (or phone).
2. Create an empty file named **`uninstall.txt`** (or **`uninstall`**) at the top level of the USB stick (right next to `payload.sh`).
   - *Windows:* Right-click inside the USB drive -> **New -> Text Document** -> rename it to `uninstall.txt`.
3. Safely eject the USB stick.
4. Plug it into your parked car (car ON, screen fully booted).
5. Wait **10–20 seconds** — addioCable removes itself, restores your original `payload.sh` (if there was one), writes **`UNINSTALLED.txt`** onto the stick, and reboots your screen **100% back to factory stock**.
6. Unplug the stick while it reboots.

### Method 2 — One Command *(Mac / Linux)*

```sh
./uninstall.sh
```

*(Or `./install.sh --uninstall /Volumes/<STICK>`.)* Eject the stick, plug it into your parked car, wait for the automatic reboot, and unplug it.

### Method 3 — Over SSH *(No USB Stick Needed)*

```sh
sh /rw_data/om/iap2/iap2_bridge.sh uninstall
```

---

## 6. Temporarily Boot Stock (To Use Home Wi-Fi & SSH Again)

Because the car's Wi-Fi chip is used as a 5 GHz hotspot for CarPlay/Android Auto, turn off the hotspot temporarily whenever you want the car to connect to your home Wi-Fi for SSH:

1. Create an empty file named **`disable-ap`** on the USB stick and plug it into the car -> reboots into stock mode (home Wi-Fi + SSH active).
2. When finished, create an empty file named **`enable-ap`** on the USB stick and plug it into the car -> reboots back into Wireless CarPlay / Android Auto.

---

## 7. Quick Troubleshooting

- **Nothing happened when I plugged in the USB stick:**
  Check `INSTALL.log` and `CONTROL.log` on the USB stick from your computer. If preflight refused the unit, `INSTALL.log` tells you the exact reason (and nothing on your car was modified).
- **Want to share logs to get help?**
  Create an empty file named **`collect`** on the USB stick and plug it into the car (does **not** reboot). Wait ~10 seconds, unplug the stick, and inspect `collected/` and `diag/` on the stick. *(Never post `AP.txt` or your Wi-Fi password publicly.)*
- **Wired CarPlay / Android Auto:** Still works anytime you plug in a USB cable.
- **Community software notice:** addioCable is a community mod for rooted head units provided with no warranty — use at your own risk.
