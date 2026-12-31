# How to Grab Logs & Report an Issue (No Terminal · Safe to Share)

Tracking bug reports and log files in fast-moving Discord chats makes it easy to miss details. **GitHub Issues** keeps every car model, firmware version, and fix organized in one place — and `addioCable` includes a **1-step, privacy-redacted USB log collector** so anyone can attach clean logs in **15 seconds**.

---

## Step 1 — Prepare Your USB Stick to Collect Logs

Pick **whichever option is easiest** (Windows, Mac, Linux, iPhone, or Android — no terminal or SSH needed):

### Option A — Download `addioCable-USB-Collect-Logs.zip` *(Foolproof on Any Computer or Phone)*
1. Go to [**Releases (Latest)**](https://github.com/LocalPaperAI/addioCable-HyundaiCarplay/releases/latest) and download **`addioCable-USB-Collect-Logs.zip`**.
2. Unzip it and copy all files inside (`payload.sh`, `scripts/`, and `collect`) directly onto the **main (top) folder** of your FAT32/exFAT USB stick (click **Replace** if asked).

### Option B — Use Your Existing `addioCable` USB Stick *(No Download Needed)*
- **Just installed `addioCable`?** Your USB stick **already** has `collect` armed automatically after installation — you don't even need to edit the stick for your first log dump!
- **Collecting logs again later?** Open your `addioCable` USB stick and create an empty file named **`collect.txt`** (or `collect`, or rename `collect.done` back to `collect`):
  - **Windows:** Right-click empty space on the USB drive -> **New -> Text Document** -> name it `collect` *(Windows saves this as `collect.txt` — both `collect` and `collect.txt` work!)*.
  - **Mac / Linux CLI:** Run `./install.sh --collect` (or `touch /Volumes/<YOUR_USB>/collect.txt`).

---

## Step 2 — Grab Logs From Your Car (~15 Seconds, No Reboot)

> [!TIP]
> **Collect logs right after the issue happens** (before turning the car off), because live wireless session logs live in temporary memory (`/run`) and reset when the car powers down.

1. Keep your car **ON** (`READY` mode, parked) right after reproducing the issue.
   - *Missing Turn-by-Turn on a new car model?* First start any route in the **car's built-in Hyundai/Kia Navigation** for ~15 seconds, cancel it, then start a route in CarPlay (Apple Maps) or Android Auto (Google Maps) for ~15 seconds before plugging in the stick!
2. Plug the USB stick into the car's **front USB data port**.
3. Wait **10–15 seconds**:
   - The car **does NOT reboot** and your active CarPlay / Android Auto session is not interrupted.
   - When finished, a native popup appears on the car screen:
     > **"addioCable - Logs Ready"**
     > *"Diagnostic report saved to USB (passwords & private info removed). You can unplug the USB stick now."*
4. Unplug the USB stick.

### How to Tell on Your Computer That Collection Worked
When you plug the USB stick back into your computer/phone, you will see three new items at the top level of the drive:
- **`LOGS-READY.txt`** — confirms the exact timestamp and firmware version captured.
- **`addioCable-bugreport.txt`** — **one single text file** containing all logs and system diagnostics, ready to attach to GitHub!
  It starts with **Problems found** (no hotspot, lost sessions, crashes), **Start times** (seconds from power-on until the hotspot, the CarPlay session, the first video and the first sound) and **Drives** (how long CarPlay ran and how often it was interrupted), one line per boot.
- **`addioCable-logs.tar.gz`** — compressed archive of the individual redacted log files (useful for deep crash/TBT analysis).
- *(Your `collect` / `collect.txt` file will also have been renamed to `collect.done`.)*

*(If installation itself was refused during `deploy`, attach **`INSTALL.log`** and **`CONTROL.log`** from the USB stick instead.)*

---

## What Privacy & Security Info Is Automatically Removed?

Before writing `addioCable-bugreport.txt` and `addioCable-logs.tar.gz` to your USB stick, the collector runs an on-car scrubber that **automatically excludes and redacts private data**:

| Item | How it is protected |
|---|---|
| **Your car's 5 GHz Wi-Fi password (`ap.psk` / `wpa5.conf` / `aa.env`)** | Never copied; any occurrence in logs, as text or as hex, is replaced with `<PSK-REDACTED>` |
| **Phone & car Bluetooth / Wi-Fi MAC addresses** | Middle bytes masked (`AA:BB:CC:xx:xx:FF`) — keeps manufacturer type (e.g. Apple vs. Samsung) and distinguishes Phone 1 vs. Phone 2 without exposing your unique hardware ID |
| **Raw message dumps (hex) in the bridge and shim logs** | Only the length and message number are kept; the contents (Wi-Fi password, phone name, song titles) become `<HEX-REDACTED>` |
| **17-character Vehicle Identification Numbers (VINs)** | Replaced with `<VIN-REDACTED>` |
| **Caller / dialled phone numbers in Bluetooth logs** | Replaced with `<PHONE-REDACTED>`; raw phonebook/packet captures (`.pcap`) are never included |

> [!NOTE]
> Because **`addioCable-bugreport.txt`** is a plain text file, you can double-click it in **Notepad** (Windows), **TextEdit** (Mac), or **Files** (iPhone/Android) to inspect everything yourself before uploading!

---

## Step 3 — Open a GitHub Issue & Attach Your Report

1. Open [**New GitHub Issue**](https://github.com/LocalPaperAI/addioCable-HyundaiCarplay/issues/new/choose) (sign in with a free GitHub account if needed).
2. Click **Get started** next to:
   - **Bug Report** *(for connection, Android Auto, CarPlay, EV Routing, multi-phone switching, audio, or install issues)*, **or**
   - **New Car Compatibility / Missing Cluster or HUD Turn-by-Turn** *(for untested Hyundai/Kia models like i30 N, Kona, EV6, Sportage, e-Niro, etc.)*.
3. Fill in the short dropdowns (car model, `260128`/`260820` version, `SINON`/`ERIS`, phone model).
4. **Drag and drop `addioCable-bugreport.txt`** (and `addioCable-logs.tar.gz` or screen photos if helpful) straight from your USB stick into the **Logs** text box — wait 2 seconds until `[addioCable-bugreport.txt](https://github.com/...)` appears, then click **Submit new issue**!

---

## Optional: Intermittent In-Drive Drops ("Flight Recorder" Blackbox)

If an issue happens randomly **30+ minutes into a drive** (like a sudden disconnect or audio drop) and you can't plug in a stick right away:
1. Create an empty file named **`flight-box`** on your `addioCable` USB stick and plug it into the car once for 15 seconds (no reboot). This starts a zero-flash-wear RAM watcher that snapshots crashes/disconnects the instant they happen.
2. After the glitch occurs, plug the same USB stick in again and leave it in for about two minutes, because every file passes the privacy filter (or run `collect.txt`) and attach **`addioCable-bugreport.txt`** + **`FLIGHT-SUMMARY.txt`** to your GitHub Issue.
3. It goes off by itself after 10 starts of the car. If the problem has not come back by then, do step 1 again. To turn it off earlier, create an empty **`flight-off`** file on the stick and plug it in once.

**Did an update help?** Compare a report from before with one from after it, on a computer with Python 3.8 or later:
`python3 scripts/compare_reports.py old/addioCable-bugreport.txt new/addioCable-bugreport.txt`
