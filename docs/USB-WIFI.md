# Experimental USB Wi-Fi fallback

Use the probe first. The installer still requires the [supported firmware pair](SUPPORTED.md)
and an active `vbtd-51`. A USB radio does not add Bluetooth support. In particular,
a PCB 12 EV6 running `vbtd-63` can test detection but must not install this bridge.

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
Built-in Wi-Fi takes priority. Only a USB-selected installation retains a
driver and its dependencies. Changing driver families requires reinstalling.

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
