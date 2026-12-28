# Changelog

Notable changes to `addioCable` (wireless CarPlay and Android Auto for Linux Gen5W_L head units). Older entries are in [docs/CHANGELOG-ARCHIVE.md](docs/CHANGELOG-ARCHIVE.md).

## v1.2.94 (2026-12-28)

- Exposes rear seat heating and ventilation controls in the Seats section of the CarPlay Vehicle / Car app across Classic, Apps, and Ultra modes (`#145`): adds a live rear-seat status line (`rear_seats`) and localized rear left/right buttons (all 9 languages) stepping through `0x4A2` byte 5 whenever `0x438`/`0x453` reports equipped rear seats, since Apple's 2-zone Climate app renders cards only for front temperature zones.
- Raises the CarPlay Car Page service capacity in `patch_livi_vs.py` from 27 to 48 slots by overflowing slots `>= 27` into `5120+` and assigning Drive data's 5th row a dedicated IID (`5504`), preventing silent truncation on fully equipped EV and ICE profiles.
- Fixes `vs_info()` in `templates/iap2_bridge.sh.in` to parse both 2-seat and 4-seat `vs_seats` lines on boot (so persisted rear-seat capabilities are present in `cpaac.vspi` from the very first connection), and adds `0x438`/`0x453` to `iap2vs can-probe`.

## v1.2.93 (2026-12-28)

- Exposes Drive data (beta) rows inside the CarPlay Car Page (`#172`): `iap2vs` reads `/run/ioniqapp/drive-data` every 2 s when fresh (`<= 5 s`) and displays live fuel consumption, trip fuel/cost (ICE/HEV), 0-100 and 80-120 km/h sprint times, peak braking/acceleration/cornering g-forces, and hard event counts in all 9 languages while keeping `cpaac.vspi` byte-identical when inactive.
- Accepts `.txt` extensions (including Windows mixed-case `.TXT`) for all USB control markers in `usb-control/payload.sh` (`#173`, `#34`) by normalizing known marker names at startup before handlers run, without affecting unrelated `.txt` files or existing plain markers.
- Bundles `IONIQ Tools v2.8.62`: adds the passive `can1` Drive data (beta) collector and fixes Speed Limit Info (ISLA/SLI) cold-boot auto-muting (prevents premature disarm during incremental USM option loading and removes the wrong `+5` enum write).

## v1.2.92 (2026-12-28)

- Adds opt-in Pause CarPlay Playback While Muted (`#170`, `ioniqApp#58`): when `/rw_data/om/iap2/mute_pause` is enabled, `iap2bt` watches AudioManager `SinkMuteStateChanged` and sends an explicit HID Consumer `Pause` (`0xB1`, added to the wireless CarPlay HID descriptor) on mute and `Play` (`0xB0`) on unmute only if our mute paused it and no call, Siri mic activity, manual change, or car audio takeover occurred in between.
- Fixes Broadcom CYW88359 5 GHz bandwidth cap ordering in `apply_wl_ap_pre()` (`#34`): writes `vhtmode`, then `mimo_bw_cap` (`0` for 20 MHz, `1` for 40/80 MHz), and `bw_cap 5g` last so legacy `mimo_bw_cap 1` never resets `bw_cap 5g 0x3` back to `0x7`, and adds live `iap2_bridge.sh reload-ap` for on-screen hotspot band/width switching without rebooting.
- Improves USB Wi-Fi cold-boot failure detection and replug recovery (`#168`, `#169`): aborts stuck-channel `wait_ap` waits after 10 s instead of ~54 s, logs USB hub topology (`usb-wifi.sh where`) and redacted kernel USB/Wi-Fi lines once per boot, waits up to 10 min for an adapter replug, refreshes DHCP + `iap2bt` credentials on the new `wlan0`, and documents TP-Link Archer T2U (`2357:011f`, `8821au`, `ioniqApp#61`) and plain USB 2.0 / powered hub guidance in `docs/USB-WIFI.md` and `docs/SUPPORTED.md`.
- Adds opt-in CarPlay Display Scale separately for Classic and CarPlay Ultra (`#171`): `/rw_data/om/iap2/scale.conf` (`classic=` / `ultra=` percent) scales reported physical panel dimensions in mm while preserving native pixel resolution, view areas, corners, and 1:1 touch coordinates (yields to explicit `display.conf` or `display_stock`).
- Raises automatic DC fast-charger battery preconditioning cold-weather lead-time ceiling from 45 min to 60 min in `src/precond.rs` (`ioniqApp#109`, matching the two-cycle 2 x 30 min heating budget for -5 C to -15 C winter drives while leaving mild temperatures unchanged).
- Bundles `IONIQ Tools v2.8.61`.

## v1.2.91 (2026-12-28)

- Extends synchronized Day/Night theme support (`#166`) across both CarPlay and Android Auto (wired and wireless): hooks `CAndroidAutoInterface::sendNightModeData(bool)` via GOT in `vendor/aawireless.c` alongside `vendor/cpaac.c`, sharing `cpaac_resolve_night_mode()` and `/run/iap2bt/cpaac.theme` with live 1 s polling serialized against `deinit()` / teardown.
- Adds `theme=either` (`theme-either` USB marker and live `/run/iap2bt/cpaac.theme` setting): switches CarPlay and Android Auto to Dark whenever either the Hyundai/Kia UI is Dark (`/tmp/GUI_THEME_NIGHT`) or the car's headlight/ambient light sensor is night (tunnels/garages), returning to Light only when both are Day.
- Applies live `cpaac.theme` switches immediately across `vehicle`, `sensor`, `either`, `dark`, and `light` without waiting for a headlight or schedule toggle, and writes `theme.conf` / `cpaac.theme` atomically in `usb-control/payload.sh`.
- Bundles `IONIQ Tools v2.8.60`: adds the on-screen Projection Day/Night Theme selector (`Vehicle UI`, `Headlight Sensor`, `Dark if Either`, `Always Dark`, `Always Light`) under Settings (`#166`), fixes Forward Attention Warning cold-boot and Test CAN handling (`ioniqApp#96`), and updates `docs/SETTINGS-GUIDE.md`.

## v1.2.90 (2026-12-28)

- Fixes 5 GHz hotspot startup on TP-Link Archer T2U and other RTL8821AU USB Wi-Fi adapters (`ioniqApp#61`): passes `rtw_regd_src=0` to `8821au.ko` so Realtek's internal regulatory table honors `rtw_country_code` on kernel 4.1 without CRDA (clearing `(no IR)` on channels 36-48), leaving `88x2bu.ko` and `8851bu.ko` untouched.
- Clears stale cached 2.4 GHz `boot-ap.conf` / `boot-ap.conf.fell24` files during `deploy` when 2.4 GHz is not forced (`band_24` absent), so upgrading immediately probes 5 GHz on the first boot.
- Cancels queued and retried CarPlay Radio tuner commands when switching to View or Off mode and restores muted audio volume cleanly on Play (`#164`).
- Writes `vs-radio*` and `cmd-*` USB control settings atomically so an unsaved setting keeps its marker file on the stick instead of consuming it (`#165`).
- Bundles `IONIQ Tools v2.8.58` (`ioniqApp#101`, `ioniqApp#102`).

## v1.2.89 (2026-12-28)

- Fixes CarPlay ABRP cluster TBT and split-screen Next Stop ETA blanking on highway straightaways (`ioniqApp#59`): raises CarPlay `0x5201` guidance `STALE` in `iap2bt` from `30 s` to `600 s` (matching Android Auto `AA_STALE`) and refreshes `/run/iap2bt/nav-eta` every `5 s` with locally decremented remaining seconds (clamped `>= 0`) while still clearing immediately on explicit route cancel (`state=0/2`).
- Preserves active automatic battery preconditioning across brief wireless CarPlay and Android Auto drops (`ioniqApp#59`): `precond.rs` distinguishes explicit route cancels (immediate stop) from link/session disconnects (`120 s` reconnect grace window so transient 10-20 s drops continue heating without interruption, stopping cleanly if the grace expires or target temperature is reached).
- Bundles `IONIQ Tools v2.8.57`: adds native Hyundai Inster battery preconditioning (`0x558`+`0x227`, `ioniqApp#17`), Split-Screen DC/HPC charging view (`ioniqApp#62`), live Home tile icon/label syncing on `AllMenuPage*Display::onDataChanged` so Phone Projection switches to Apple CarPlay/Android Auto (`ioniqApp#59`), `Fast Boot` priority release on `AppProjection` launch to prevent boot-time `AppLauncher` `SIGTERM` restarts (`ioniqApp#59`), localized `"OK"` system notification popup buttons (`btnA=1`, `STR_HOME_OK`, `ioniqApp#59`), streamlined `17%` / `20%` Min SoC options (`ioniqApp#59`), and `ioniqApp#100`.

## v1.2.88 (2026-12-28)

- Fixes CarPlay Home button remapping (`ioniqApp#81`): extends the wireless CarPlay Consumer HID descriptor in `vendor/cpaac.c` with `AC Home` (`0x0C / 0x0223`, bit 4 = `0x10`, preserving the 1-byte report format and wired CarPlay isolation) and sends a real HID `AC Home` press/release tap on `/run/iap2bt/cpaac.requi` (`""` or `"home"`), toggling CarPlay Dashboard and App Grid cleanly even when CarPlay is already on screen.
- Fixes overlapping CarPlay Ultra sessions, 64-bit `snd_pcm_delay` ALSA error handling, live CarPlay audio retention when switching next-boot mode to Android Auto, and `cp_ctrl_thread` availability after `mode=aa` boot (`#163`).
- Prevents Bluetooth Android Auto starts from interfering with active wired USB Android Auto, clears cluster TBT arrows when the USB cable is unplugged, fixes premature destination arrival blanking after a 0 m turn, and cleans stale `aa.active` / `aa.rx_seq` files (`#163`).
- Makes `extra.conf` tolerant of malformed optional values (`ev_battery_kwh=72,6`) and `ev=off/false/no`, preserves `IONIQ Tools` `settings.conf` keys on `lang-*` USB markers, and ensures `install.sh --uninstall` replaces foreign `payload.sh` files cleanly (`#163`).

## v1.2.87 (2026-12-28)

- Bundles `IONIQ Tools v2.8.55` (`ioniqApp#99`): parks `precond` physical key actions cleanly on non-EV vehicles (`*.ev`), anchors `LANG=` lookup in side panels, and reports live CarPlay startup status.
- Adds `CONTRIBUTING.md` documenting host build dependencies, glibc 2.25 / Silvermont / BusyBox 1.23.2 target rules, licensing boundaries, and local test commands.
- Adds a concise `Safety & Architecture` section to `README.md` summarizing read-only partition isolation, preflight fail-closed checks, `boot.trial` protection, tmpfs runtime state, and USB rollback.
- Archives release notes from `v1.2.77` and earlier into [docs/CHANGELOG-ARCHIVE.md](docs/CHANGELOG-ARCHIVE.md).

## v1.2.86 (2026-12-28)

- Adds experimental CarPlay native FM and DAB radio support (`#162`, `#147`, off by default, requires `Apps` or `Ultra` style): displays the car's FM station list, RDS text, and station logos inside CarPlay's Radio app, tunes via `/tmp/CANService` (`SetRadioFreqChange` / `SetRadioBandFreqChange`), and switches audio focus with `audio_play_request` without leaving CarPlay.
- Fixes `usb-control/payload.sh` so `vs-radio*` markers combined with other standalone USB markers (`cmd-all`, `lang-*`, `dock-*`, `aa-dpi-*`) run all markers in one insert (`ffc46e4`).
- Bundles `IONIQ Tools v2.8.54`: adds ignition auto-disable for Forward Attention Warning (`ioniqApp#96`, `E_DA_DAW_GAZE_ON_THE_ROAD_WARING` / `0x00DB` / `0x04C2`), fixes the Kia Blue Home tile label (`ioniqApp#95`), adds the CarPlay Radio selector and D-Bus recorder (`ioniqApp#97`), and hardens the physical button watcher (`ioniqApp#98`).
- Updates `README.md`, `docs/SUPPORTED.md`, and `docs/SETTINGS-GUIDE.md` with MY21-MY22 EU IONIQ 5 verification (`#161`) and new settings docs.

## v1.2.85 (2026-12-28)

- Exports active-leg navigation ETA and distance (`Hud::active_leg_eta()`) atomically to `/run/iap2bt/nav-eta` (tmpfs, `0644`, Smack `*`) across Android Auto multi-stop (`0x8006`/`0x8007`) and CarPlay (`0x5201`), working identically whether cluster TBT is handled by `addioCable` or onboard navigation (`ioniqApp#59`).
- Unlinks `/run/iap2bt/nav-eta` immediately on route cancel, arrival, daemon shutdown, or bridge stop.
- Bundles `IONIQ Tools v2.8.53` adding the Split-Screen EV Dashboard `Next Stop` mode with preconditioning timing advice and a one-tap start/stop preconditioning button.

## v1.2.84 (2026-12-28)

- Skips checksum verification on unused `usb-wifi/` files in `usb-control/payload.sh` only when `preflight.sh` confirms built-in Broadcom Wi-Fi and not `wifi: USB fallback`, keeping all deployed files (and all `usb-wifi/*` files on USB Wi-Fi units) fail-closed (`#161`).
- Adds four regression tests for built-in Broadcom vs USB fallback checksum verification in `tests/install-popup.sh`.
- Bundles `IONIQ Tools v2.8.52` adding the Kia Blue theme option and automatic `eco3.0` detection on Kia EV6 (`ioniqApp#95`).

## v1.2.83 (2026-12-28)

- Adds `docs/SETTINGS-GUIDE.md` with a plain-language reference for all `addioCable` and `IONIQ Tools` settings and links it from `README.md`.
- Bundles `IONIQ Tools v2.8.51` (`ioniqApp#94`) adding native drag-and-drop movable Home tiles with automatic third-page overflow and refreshed Hyundai, Kia, and Genesis icons.

## v1.2.82 (2026-12-28)

- Clarifies in `docs/USB-WIFI.md` that on no-Wi-Fi EV6 (`vbtd-63`) units without a USB Wi-Fi adapter plugged in, stock wired CarPlay and Android Auto stay untouched while wireless features (including CarPlay HUD TBT and Apple Maps EV routing) require a supported 5 GHz USB Wi-Fi adapter through a hub (`#160`).
- Bundles `IONIQ Tools v2.8.50` replacing the false reboot banner with a clear waiting-for-adapter status when no USB Wi-Fi dongle is attached.

## v1.2.81 (2026-12-28)

- Stops automatic battery preconditioning immediately on Android Auto or CarPlay route cancellation, including proto3 zero-byte `0x8003` `UNAVAILABLE` frames, and adds configurable minimum SoC (`10..50%`, USB marker `aa-precond-soc-<N>`, `#140`).
- Merges ten reliability fixes (`#150` through `#159`): pass-through of remapped keys when the watcher is absent, guarding CarPlay sub-page opens during Radio/reverse camera, isolating fast CarPlay reconnects from prior teardown, 15 s reconnect priority for the active phone after drops, restarting `iap2bt` and `hudshim` after failed home Wi-Fi joins, retrying 5 GHz after a one-off 2.4 GHz fallback, `MAX A/C` cancellation, volume pullback tracking, multi-marker `deploy` support, and call-list/IE log redaction.
- Bundles `IONIQ Tools v2.8.49` fixing the `AppNavi` OpenSSL symbol crash triggered by Statusbar `XMLHttpRequest` (`#146`).

## v1.2.80 (2026-12-28)

- Fixes steering-wheel `MODE` key interception in `libhudshim.so` from `0x01` (PTT/Voice) to `0x07` (`USER_INPUT_KEY_SWRC_MODE`), leaving Voice/Siri untouched (`ioniqApp#81`).
- Adds serial-layer interception for console star (`0x17`) and steering-wheel star (`0x02`) when mapped in `IONIQ Tools` so toggling Home lands cleanly on the 6x2 app grid instead of double-transitioning to the widget page.
- Bundles `IONIQ Tools v2.8.45` adding the on-screen automatic battery preconditioning toggle (`#140`).

## v1.2.79 (2026-12-28)

- Fixes missing right-hand split-screen pane on cold-boot Wireless Android Auto sessions (`#149`): compares outgoing `ServiceDiscoveryResponse` video resolution against `APP_SETTING_CONNECTIVITY_ANDROID_AUTO_SS` in PCL and performs a single clean reload/reconnect when mismatched, plus handles live split-screen toggles.
- Adds unit tests in `tests/aa-split.sh` and opt-out kill switch `/run/iap2bt/aa.nosplit_reconn`.

## v1.2.78 (2026-12-28)

- Adds configurable Android Auto display DPI (`80..400` or stock `240`) by rewriting `VideoConfiguration.density` in outgoing `ServiceDiscoveryResponse` frames while preserving `real_density` across both wireless and wired Android Auto (`#148`).
- Supports live configuration via `IONIQ Control`, USB markers (`aa-dpi-<N>`, `aa-dpi-stock`), or `aa_dpi=` in `/rw_data/om/iap2/display.conf`, with debounced wireless reconnect and tests in `tests/aa-dpi.sh`.
- Bundles `IONIQ Tools v2.8.43` with 9-language UI presets for Android Auto display scale.

---

For `v1.2.77` and earlier releases, see [docs/CHANGELOG-ARCHIVE.md](docs/CHANGELOG-ARCHIVE.md).
