# Experimental USB Wi-Fi fallback

Use the probe first. The installer requires the [supported firmware pair](SUPPORTED.md) (no adapter needs to be connected during the install)
and an active `vbtd-51` or the verified 260128 `vbtd-63` (see the receive-tap
section below; the `vbtd-63` path is car-verified for wireless Android Auto on a
PCB 12 EV6, 2026-12-23).

## Read-only test

1. Use a separate FAT32 or exFAT stick with your existing payload runner.
   Extract **addioCable-USB-WiFi-Probe.zip** at its root. Check for
   `payload.sh`, `scripts/` and `iap2/`. There must be no `deploy` marker.
   Keep the NDG stick disconnected and start from a fresh boot.
2. While parked in READY, let the head unit finish booting. Connect the
   adapter to a powered USB data hub, then insert the probe stick in the same hub.
3. Allow about a minute. Read `USB-WIFI.log` on the stick. Look for
   `USB Wi-Fi: verified 2357:012d 88x2bu` for the Archer T3U v1 and
   `probe_complete=1`. The verification covers the ID and driver files.
   It does not insert a module, start an AP, pair a phone, install or reboot.
   A separate `Installation refused` means stop here, even if the radio passed.
4. Repeat without the adapter. On a USB-only unit the probe should now report
   `USB Wi-Fi check failed`. Neither run should interrupt wired projection.

## EV6 driver binding test (260128 only)

After building the public bundle, run `scripts/make-ev6-test.sh`. Extract
`dist/EV6-Bind-Test.zip` onto a separate test stick. This test **loads the
T3U v1 driver in RAM**. It leaves the driver resident until a full reboot.
It does not start a hotspot, register a Bluetooth listener, restart a daemon,
install files on the head unit or change autostart.

With the car parked in READY and fully booted, attach the T3U v1 to the
powered data hub first, then insert the stick. Leave NDG and other projection
software off. Wait about 90 seconds. Check `EV6-BIND.log` for
`vbtd63_fingerprint=verified`, `adapter_check=passed`, `wlan0_binding=verified`,
`vbtd63_unchanged=1` and `probe_complete=1`. A completion marker alone can
also follow a refusal. `ListenSPP=true` is a capability check only. Device
and serial-port methods can be absent until a phone connects.

### vbtd-63 receive-tap patch (standalone, no NDG)

The tested `vbtd-51` SPP receive-tap patch is also built for the EV6's
`vbtd-63` daemon (260128 rootfs, stock sha `c56b68fd…`, patched sha
`d5f69219…`). All patch points were resolved from the binary's own dynamic
symbol table and confirmed by disassembly; `VBTSppReceivedDataCfm` is 853
bytes in both daemons, so the cave layout is identical. The profile ships in
every bundle (`build/iap2-bridge/vbtd_patch_vbtd63.inc`).

On a standalone EV6 (active `vbtd-63`, supported USB adapter, **no** running
NDG provider) `preflight.sh` verifies the stock `vbtd-63` hash and reports
`bluetooth: vbtd-63 patch`. The payload then does **not** stage `ndg63.sh`, so
the bridge runs the same patch path as `vbtd-51`: `patch_vbtd` installs the
patched daemon at `/tmp/vbtd`, restarts it, and `iap2bt` reads the RX/TX FIFOs
with Android Auto routed to the receiver socket. Teardown restores
`/tmp/vbtd -> /app/bin/vbtd-63`. If a ready NDG provider **is** present,
preflight still prefers the NDG path below. End-to-end projection on `vbtd-63`
is build- and emulation-verified only; it still needs vehicle validation.

### NDG Bluetooth transport (experimental)

The 260128 profile uses the [NDG fingerprint](https://github.com/arvkmr/ndg/blob/479a5733e4376e5e0c899fab3dcdc16702d8a739/tooling/modules/android-auto/projection-config.sh)
and requires a separate, already-running NDG Bluetooth bridge with no NDG
projection worker. This repository does not supply or start that provider.
A stock EV6 should report `ndg_provider=absent_or_busy`. Do not run the full
NDG stack alongside addioCable. A missing provider blocks installation and
wireless startup even with a matching dongle.

The adapter checks process identity, start time, the live provider FIFO and
bridge state. CarPlay uses the shared iAP2 FIFOs. Android Auto connects through
the NDG stream socket to the receiver. The 63 path skips the 51 patch,
restart and symlink restoration. Simulated tests cover these decisions.
Phone negotiation and end-to-end projection still need vehicle validation.

## Supported-unit test plan

Only after a successful preflight, keep an uninstall stick handy and follow
[INSTALL.md](INSTALL.md) with the adapter and installer on the hub. Installation
changes the unit and reboots it. Remove only the installer during reboot.
Keep the adapter connected. Do not run two projection stacks.

* Check `INSTALL.log` for `wifi: USB fallback`. In `iap2-bridge-boot.log`,
  expect a driver binding and `USB Wi-Fi ready` before the audio shim and
  Bluetooth bridge. Verify pairing, audio and reconnect after a cold boot.
* Cold boot without a dongle, with an unknown dongle, then with two supported
  dongles. Verify stock Bluetooth and wired projection, no bridge, no early HUD
  filter and unchanged `boot.trial`. A previous boot log can remain on disk.
* Reconnect a single adapter before a fresh boot. Also try connecting it
  during the first 30 seconds. Test each projection mode separately.
  Use the standard uninstall stick for rollback.

## Scope and build

The [pinned profile table](https://github.com/arvkmr/ndg/blob/479a5733e4376e5e0c899fab3dcdc16702d8a739/tooling/modules/usb-wifi/etc/usb-wifi)
covers 8821au, 88x2bu, 8851bu and rt2800usb on x86-64 Linux 4.1.27-abl.
These are driver matches. End-to-end projection needs vehicle testing.
Built-in Wi-Fi takes priority. On a unit without built-in Wi-Fi the installer
does not need an adapter connected: it verifies and stages every supported driver
family (about 14 MB in `/rw_data/om/iap2/usb-wifi`), so you can install with only
the stick in the car's single USB port. Preflight reports
`usb wifi: no supported adapter connected` in that case. After each boot the worker
watches for exactly one supported adapter: every second for 30 s, then every 5 s
while start at boot stays on. Until one appears the unit keeps its stock services and
the boot-trial counter is untouched, so an adapter plugged in after boot starts
within about 5 s. Each change it sees goes to `/rw_data/om/iap2-usb-watch.log`
(with uptime), which the log-collect stick copies. Switching to another supported
adapter needs no reinstall.

The USB worker waits in the background without delaying the stock launcher.
It skips the early HUD filter and saved bridge startup, then uses the live
receiver and Bluetooth restart helpers after AP, addressing and DHCP checks.
The AP uses the bridge's existing country setting. The USB path never tries
other country codes. A missing adapter leaves stock services alone.
Unplugging mid-session stops AP recovery. Reboot to return to stock.

`scripts/make-release.sh` includes the drivers by default. It fetches a pinned
Git commit, or accepts `NDG_REPO=/absolute/path/to/ndg` for offline builds.
Run `tests/usb-wifi.sh` and `tests/usb-startup.sh` on the host. The release
workflow publishes `usb-wifi-source.tar.gz` with the USB packages. For manual
redistribution, build the same archive on Linux with
`scripts/package-usb-wifi.sh dist/wifi-check dist/usb-wifi-source.tar.gz`
and provide it alongside the downloads. See [NOTICE.md](../NOTICE.md).

## Optional EV6 Bluetooth and receiver check

Build with `scripts/make-profile-check.sh` using the bridge's Zig and Rust
musl toolchain. Extract `dist/EV6-Profile-Check.zip` at the root of a
dedicated test stick. This replaces any previous `payload.sh`. Keep a backup.

With the car parked and fully booted, leave NDG off and let the paired Android
phone connect over normal Bluetooth. Insert the stick and allow a minute.
The Wi-Fi dongle is optional. Read `EV6-PROFILE.log` on the stick. The check
uses temporary storage, verifies the stock 63 process, samples twice and
leaves services and autostart alone. It never requests pairing or projection.

* Look for `vbtd63_unchanged=1` and no `STOP`. The completion marker also
  appears on an early stop.
* `ProfileManager1=true` with a positive powered count identifies a candidate
  [BlueZ profile interface](https://bluez.readthedocs.io/en/latest/profile-api/).
  Registration and socket delivery remain untested. `aa_local_uuid` counts
  adapters listing the Android Auto service. `no_running_bluez` applies
  only to the sampled bus. An unknown result is inconclusive.
* Vendor methods are observations of currently visible objects. Serial port
  objects may appear only during a connection. The socket and TCP 5288 checks
  report existing listeners. A receiver can wait until handover to listen,
  and a TCP listener alone cannot establish that projection works.

## Optional Android Auto bench transport

Build with `scripts/make-bluez-bench.sh`. This produces
`dist/bluez-bench.tar.gz` separately from the six USB packages. There is
no USB payload, installer or autostart entry in this archive. The default
bridge build does not enable the Rust `bluez-aa` feature.

On an isolated test system with the stock 260128 Bluetooth daemon, extract
the archive and run `sh bluez-bench/bluez-aa-bench.sh` in the foreground.
The wrapper requires the addioCable USB AP and DHCP worker to be up,
the AA receiver to be ready and a single powered system BlueZ adapter
with no local AA profile. It refuses an active NDG provider. The included
`ndg63.sh` supplies stock identity checks. No NDG process is needed.

BlueZ controls authentication and authorization. The transport accepts
one stream from the registered service owner and relays the handshake to
the existing receiver socket. It closes the stream on disconnect or after
45 seconds. The wrapper stops the process if prerequisites disappear.
Stop with Ctrl-C. This is a bench test, not a complete vehicle launcher.

Run `cargo test --locked --all-targets --features bluez-aa` in
`third_party/ioniq5-mods/iap2-bridge`. The ignored `private_bus_handoff`
test requires an isolated VM with an empty, writable `/run` for the
fixture paths and a private D-Bus daemon listening at
`unix:path=/run/addio-test-bus`. Run the test binary with
`--include-ignored --test-threads=1` there. It simulates profile registration,
file descriptor delivery, competing connections, disconnect and release.
See [remaining EV6 checks](../todo.md) before considering deployment.
