# Changelog

## 2026-12-22 (`v1.1.16`: Fix `CarPlayAppFrameworkRequestUI` audio-hijack to DAB/FM radio (`ioniqApp#7`), fix Wireless Android Auto background `SO_RCVTIMEO` 5 s idle disconnects (`#16`), and fix European `5W.XXX.` 5 GHz `HT40` auto-detection)

- **CarPlay Shortcut & First-Tap `RequestUI` Screen-Only `Untake` Fix (`vendor/cpaac.c` — diagnosed from `@laserranger3000`'s `ioniqApp#7` 2023 IONIQ 6 EU `260820` logs & `libCarPlayAppFramework.so` disassembly):**
  - Disassembly of `libCarPlayAppFramework.so` (`CarPlayAppFrameworkChangeModes` at `0xe327..0xecb0` and `updateScreenMode` at `0x6fec..0x7339`) exposed two inverted ABI assumptions in `v1.1.6..v1.1.15`'s `_Z28CarPlayAppFrameworkRequestUI` promotion hook:
    1. In `CpFrameworkModeChanges` (`0x78` bytes), **`screen` is at `+0x00..+0x2F`** (`0xe7ab: screen.borrowOrUnborrowBorrowID`) and **`main_audio` is at `+0x30..+0x5F`** (`0xe983: mainAudio.borrowOrUnborrowBorrowID`) — the two 48-byte structs were swapped.
    2. `AirPlayTransferType` is from the Head Unit (`Accessory`)'s perspective: `1` (`"take"`) commands the Head Unit to **take** a resource away from CarPlay (`-> accessory = 2`), whereas **`2` (`"untake"`)** relinquishes the resource so CarPlay (`-> controller = 1`) owns it.
  - Because `+0x00` and `+0x30` were swapped and `type = 1` (`Take`) was written to `+0x30`, every `CarPlayAppFrameworkRequestUI("")` call while `priv->currentModes.screen` (`+0x1f0`) was `2` (`accessory` — both on first tap after boot and whenever entering CarPlay via the OEM Home Screen shortcut or `IONIQ Tools` top-bar / `★` button before `AppProjection`'s `m_carPlayUntakeScrTimer` fired) sent `screen = 0 (n/a)` and **`mainAudio = Take (1)`**, commanding iOS to surrender `mainAudio` and triggering `ApplicationManager` to fall back to `APP_DAB` (`+69 ms` `requestAudioPlay AppId[APP_DAB][77]`).
  - Fixed `CpFrameworkModeChanges` field order (enforced with compile-time `__builtin_offsetof` assertions), updated `ChangeModes` tracking (`type == 2 || 4` vs `1 || 3`), gated promotion on `priv->screenBorrowCount` (`+0x1e8 <= 0`, never overriding active camera/popup borrows), and changed promotion to **`mc.screen.type = 2` (`kAirPlayTransferType_Untake`)** with `mc.main_audio.type = 0` (`NotApplicable`) so entering CarPlay never interrupts or hijacks active CarPlay audio.
- **Wireless Android Auto Background `SO_RCVTIMEO` (`5 s -> 120 s`) Idle-Disconnect Fix (`vendor/aawireless.c` — diagnosed from `@TjanneAR`'s Issue #16 2024 IONIQ 5 EU `260128` `v1.1.15` logs & `liblinux-head-unit.so` disassembly):**
  - Disassembly of `TcpServer::setSocketOption` (`0x41056`) and `TcpTransport::readBytes` (`0x5b4c0`) in `liblinux-head-unit.so` revealed why pressing `NAV` / `HOME` or interacting with the head unit outside Android Auto dropped Wireless AA `:5288` `~5–9 s` after backgrounding (`22:04:38.9` and `22:05:41.5` `mainChannelParser : [1]` -> `reason[320] Command[1201]`): stock `TcpServer::setSocketOption` arms a **`5 s` `SO_RCVTIMEO`** (`level=SOL_SOCKET, optname=20`) on the blocking `:5288` socket, and `TcpTransport::readBytes` treats **any** negative `read()` return — including `EAGAIN`/`EWOULDBLOCK` when the phone stops streaming video/touch frames while AA is backgrounded — as a fatal TCP connection error (`0x13C CHANGE_TCP_CONNECTION_ERROR`), even though `PeriodicPingChecker` already monitors GAL link liveness via `PingRequest`!
  - `setsockopt` interposition in `vendor/aawireless.c` now widens small (`< 30 s`) `SO_RCVTIMEO` values on `:5288` TCP sockets to **`120 s`** (opt-out: `/run/iap2bt/aa.stock_rcvtimeo`), keeping backgrounded Wireless AA sessions alive across `NAV`/`HOME`/camera/menu interactions while preserving `PeriodicPingChecker` liveness detection.
- **European `5W.XXX.` Gen5W_L 5 GHz `HT40` Auto-Detection Fix (`templates/iap2_bridge.sh.in` — diagnosed from `@TjanneAR` `260128` & `@laserranger3000` `260820` logs):**
  - European Gen5W_L rootfs images write `5W.XXX.S5W_L.001.001.260128` / `260820` (`5W.XXX.`) in `/etc/version.txt` rather than `.EUR.`, which caused `v1.1.15`'s `ht40_only_wanted()` check to miss EU units and keep them on `149/80` (`VHT80`, overlapping the `5795–5815 MHz` CEN DSRC 2W road-toll band).
  - `ht40_only_wanted()` now detects European head units via `/app/bin/AppEURadio` (or `/log_data/backtrace/AppEURadio`) in addition to `.EUR.` in `/etc/version.txt`, automatically migrating cached `boot-ap.conf` to `149/40` (`HT40`, `5735–5775 MHz`).
- **Diagnostic Log Collector DLT Signal-to-Noise Improvement (`scripts/collect_logs.sh`):**
  - Added `PRJA` / `PRJP` / `PeriodicPing` / `TcpTransport` matching to `dlt-projection-bt-wifi.txt` and filtered out `BluetoothAppEngine` / `GetExistNowPlayingList` polling spam that could crowd out `AppProjection` transitions.

## 2026-12-22 (`v1.1.15`: Clean-room Google Maps EV Routing on Android Auto, European 5 GHz `HT40` DSRC toll-band interference fix, and bundle `IONIQ Tools v2.4.4`)

- **Google Maps EV Routing & Live Battery Telemetry on Android Auto (`third_party/ioniq5-mods/iap2-bridge/src/{ev.rs,main.rs}`, `vendor/aawireless.c`, `templates/iap2_bridge.sh.in`):**
  - **Clean-room GAL `SensorSource` (`6 / 23 / 25`) interposition (`vendor/aawireless.c`):** Stock `libreceiver-lib.so` validates `SensorType` only up to `22` (`TOLL_CARD`), rejecting `SensorRequest` (`0x8001`) for `23` (`VEHICLE_ENERGY_MODEL`) and `25` (`RAW_VEHICLE_ENERGY_MODEL`). Interposed `MessageRouter::queueOutgoing` and `SensorSource::routeMessage` inside `AppProjection` (active for **both Wireless `:5288` and Wired USB Android Auto**, and automatically bypassed on non-EV `-et:0`/`16`/`24` ICE/PHEV/HEV vehicles or `no_aa_ev`) to advertise `FUEL_TYPE_ELECTRIC` (`10`), regional `EVConnectorType` plugs (`CCS2 + Type 2` EU default, `CCS1 + J1772`, `CHAdeMO`, `GB/T`, `NACS`), `FUEL_LEVEL` (`6`), `VEHICLE_ENERGY_MODEL` (`23`), and `RAW_VEHICLE_ENERGY_MODEL` (`25`) in `ServiceDiscoveryResponse` (`0x0006`) and stream `0x8003` `SensorBatch` updates directly on GAL's `MessageRouter` thread.
  - **First-principles SI `VehicleEnergyModelData` encoder (`src/ev.rs`, `src/main.rs`):** Publishes atomic, Smack-`*` tmpfs snapshots (`/run/iap2bt/aa_ev.bin`, zero eMMC wear) from live SocketCAN telemetry (`can0` + `can1`) containing speedometer-aligned battery `%`, remaining range `km`, low-battery state, and a complete base-SI `VehicleEnergyModelData` (`VehicleEnergyInfo` with `>= 100 Wh` floor guard, E-GMP / Inster coastdown road-load polynomial, PMSM + inverter regeneration/motoring loss map, pack $I^2R$ loss curve, ambient HVAC/auxiliary draw curve, scaled 11-point DC fast-charging power curve, and integrated 50/150/350 kW DC time-to-full lookup tables).
- **European 5 GHz `HT40` (`5735–5775 MHz`) CEN DSRC Road-Toll Interference Protection (`templates/iap2_bridge.sh.in`, `usb-control/payload.sh` — diagnosed from `@TjanneAR`'s Issue #16 2024 IONIQ 5 EU `260128` Stockholm drive logs):**
  - Across Europe (`.EUR.` firmware), 80 MHz `VHT80` on Channel 149 (`149/80 = 5735–5815 MHz`) overlaps the `5795–5815 MHz` CEN DSRC (EN 12253, 2W EIRP) road-toll beacon band on its upper 20 MHz subchannel (Channel 161), causing `bcmdhd` `chanim_stats` spikes (`glitch=31k–60k, txop=0%`) and 3–5 s Wireless Android Auto stutters or ping-timeout drops when passing toll gantries.
  - `.EUR.` head units now default (including automatic migration of cached `boot-ap.conf`) to **40 MHz `HT40` (`149+153 = 5735–5775 MHz`)**, maintaining high-throughput 5 GHz Wi-Fi while staying `20 MHz` clear of `5795–5815 MHz` DSRC toll beacons. Added persistent USB markers `ht40-on`/`ht40-off` and `vht80-on`/`vht80-off` for manual bandwidth override in any region.
- **Bundled `IONIQ Tools v2.4.4` in `IONIQ-AIO-USB-*.zip`:**
  - Fixes the CarPlay / Android Auto top-bar and `★` shortcuts switching media to DAB radio (`ioniqApp#7`, restoring `AppHomeScreen`'s screen-only `reason=41`/`42` instead of MediaGate `reason=97`/`98`).

## 2026-12-22 (`v1.1.14`: Extend diagnostic log privacy redaction for D-Bus/decimal MACs & navigation routes, add persistent `AltAudio` 48 kHz PCM/Opus A/B controls, and bundle `IONIQ Tools v2.4.3`)

- **Diagnostic Log Privacy Hardening (`scripts/collect_logs.sh`, `src/conf.rs` — reported & synthetic-verified by `@Adrixop95` in Issue #2):**
  - Extended `redact_stream` (`--redact-stdin`) to sanitize BlueZ/`vbtd` D-Bus object-path MACs (`/dev_XX_XX_XX_XX_XX_XX` -> `/dev_XX_XX_XX_xx_xx_XX`), hyphenated MACs (`XX-XX-XX-XX-XX-XX`), and 6-byte decimal MAC arrays (`[d0, d1, d2, xx, xx, d5]`), and formatted `Conf::bt_mac` as colon-hex in `Debug` logs.
  - Added comprehensive navigation PII redaction across `iap2bt.log`, `cpaac-run.log`, and DLT extracts: CarPlay/Android Auto street names (`after Some(...)`, `road Some(...)`, `road=`, `CurrentRoadName`), destinations (`destination Some(...)`, `DestinationName`), street names embedded in maneuver/lane descriptions (`hud: lane set ...`, `ManeuverDescription`, `description`), and UTF-16LE ISO-TP street payloads (`0x6E7` / `0x49B` in `MMUS WRITE Data`).
- **Persistent `AltAudio` (`101/default` & `100/alert`) 48 kHz Audio A/B Switches (`vendor/cpaac.c`, `templates/iap2_bridge.sh.in`, `usb-control/payload.sh` — `#2`):**
  - Over Wi-Fi, when `101/default` (`AltAudio` voice prompts, e.g. Yanosik / navigation announcements) advertises `OPUS_MONO_ALL` (`16/24/48 kHz`), iOS selects `0x10000000` (`Opus 16 kHz Mono`, 8 kHz Nyquist ceiling + `48k -> 16k -> 48k` resampling), whereas Wired CarPlay uses stock `0x8000` (`48 kHz 16-bit Stereo LPCM`).
  - Added `cpaac.altopus48` (`OPUS_MONO_48K`, offering `48 kHz Opus + 48 kHz Stereo PCM` without the `16/24 kHz` Opus bits on output-only streams) alongside `cpaac.alertpcm` (`48 kHz Stereo PCM` only), and added persistent zero-rebuild USB marker toggles (`alertpcm-on`/`alertpcm-off`, `altopus48-on`/`altopus48-off` stored in `/rw_data/om/iap2/`).
- **Bundled `IONIQ Tools v2.4.3` in `IONIQ-AIO-USB-*.zip`:**
  - Includes matching diagnostic log privacy redaction in `IONIQ Tools` (`backend/collect_logs.sh`).

## 2026-12-22 (`v1.1.13`: Fix Wireless/Wired Android Auto `DeviceManager` `mDeviceType` permanent wedge & duplicate RFCOMM teardown race, fix USB installer black-screen reboot hang, and bundle `IONIQ Tools v2.4.2`)

- **Wireless & Wired Android Auto `DeviceManager` `mDeviceType` permanent-wedge fix & reconnect hardening (`vendor/aawireless.c`, `src/main.rs` — diagnosed from `@TjanneAR`'s Issue #16 2024 Hyundai IONIQ 5 EU `260128` + Pixel 6a Android 17 logs & `liblinux-head-unit.so` disassembly):**
  - **Restore `DeviceManager::mDeviceType` (`WIFI=1` -> `NONE=2`) on teardown:** `liblinux-head-unit.so` (`DeviceManager::setAcquirementDeviceType` at `0x5e030`) rejects **both** Wireless AA (`:5288`, `type=1`) and physical Wired USB AA (`type=0`) unless `getDeviceType() == 2` (`DEVICE_TYPE_NONE`). When `reset_aa_dlm_and_tcp` previously cleared `DeviceListManager` before GAL's reader thread finished running `DeviceManager::disconnectDevice()` (`0x5dd21`), `disconnectDevice()` saw an empty `connectedDeviceId` and skipped `setDeviceType(2)`, leaving `mDeviceType` wedged at `1` (`DEVICE_TYPE_WIFI`) so subsequent Wireless `:5288` accepts and even physical USB cables failed until Bluetooth was unpaired. `reset_aa_dlm_and_tcp` now waits up to `2.5 s` for GAL teardown before clearing `DeviceListManager`, explicitly resets stale `mDeviceType` `WIFI(1) -> NONE(2)` (never overwriting `USB(0)`), and includes an `8 s` self-healing `:5288` post-accept watchdog.
  - **Prevent dying-session `isAAPEstablished` carry-over:** Gated `was_established = 1` on a fresh `:5288` accept generation (or `>= 1.2 s` after WPP start) so a previous session still finishing teardown at `t + 1 ms` cannot falsely latch `was_established = 1` on the new WPP session and abort it mid-handshake.
  - **Protect live Wireless AA `:5288` sessions from spurious duplicate RFCOMM opens (`src/main.rs`):** Re-checked `should_ignore_bg_spp` on the `250 ms` `Both`-mode silent-peer fallback branch, and added a `1.8 s` `aa.active` verification window (`should_defer_same_peer_aa_spp`, buffering any early WPP bytes) when the active Android phone opens a duplicate RFCOMM channel during projection — reconnecting immediately if `:5288` genuinely dropped while ignoring spurious duplicate opens when `:5288` remains healthy.
- **USB Installer Reboot Black-Screen Deadlock Fix (`usb-control/payload.sh` — diagnosed from `@laserranger3000`'s `ioniqApp#8` 2023 IONIQ 6 EU `260820` `SINON 1.1.0` logs):**
  - Calling `/sbin/reboot` (`systemctl reboot`) synchronously inside `payload.sh` terminated `ApplicationManager` (`SIGTERM` -> black screen) and then deadlocked `systemd`'s `umount.target` (`JobTimeoutSec=30min`) because `SINON` (`usbautomount`) blocks waiting for `payload.sh` to exit while holding the USB mount busy. `reboot_hu()` now detaches `/tmp/.hu-reboot.sh` (`cd /tmp`, closed FDs) and exits `payload.sh` immediately (`exit 0`), then lazy-unmounts `$usb_root`, kicks `systemctl --no-block reboot`, and guarantees hardware reset after `3 s` via `/bin/systemctl --force reboot || /sbin/reboot -f`.
- **Apple Maps EV Routing Onboarding Documentation (`README.md` — `#17`):**
  - Highlighted the 1-time **Forget This Car** + **Apple Maps -> Profile -> Vehicles** setup required when upgrading an already-paired iPhone from an older non-EV pairing, and clarified that iOS restricts CarPlay EV battery/routing integration (`iAP2 0xA101`) exclusively to Apple Maps (not Google Maps or Waze on iOS).
- **Bundled `IONIQ Tools v2.4.2` in `IONIQ-AIO-USB-*.zip`:**
  - All-in-One USB packages now include **`IONIQ Tools v2.4.2`**, fixing the CarPlay shortcut media-playback stop (`reason=97` `notify_resume` & Android Auto `appid=111`, `ioniqApp#7`), the standalone/AIO USB reboot black-screen hang (`ioniqApp#8`), and SocketCAN RX packet statistics in diagnostic reports.

## 2026-12-22 (`v1.1.12`: Harden dual-mode (`Both`) CarPlay/AA protocol resolution & per-device UI icons, align Apple Maps EV SoC with speedometer, fix post-arrival cluster oscillation, and bundle `IONIQ Tools v2.4.1`)

- **Apple Maps EV Routing SoC speedometer alignment & startup cache safety (`src/ev.rs`, `src/main.rs` — diagnosed from `@sjepper`'s Issue #15 2022 Kia EV6 77.4 kWh EU `260820` logs & OBD verification):**
  - **Integer speedometer floor alignment:** E-GMP CAN (`0x2FC` / `0x0BC2FA02`) broadcasts `CR_Bms_DisplaySoc` in `0.5%` steps (e.g. `72.5%`). Hyundai/Kia instrument clusters truncate half-steps to integer `%` (`72%`), whereas sending `72,500 e3` (`72.5%`) caused iOS/Apple Maps to round half-up to `73%` (and display `73%` arrival on short `< 0.5%` routes while the speedometer showed `72%`). `status_value()` now floors live CAN Display SoC to integer `%` (`72,000 e3`) so Apple Maps matches the dashboard speedometer.
  - **Deferred persistent `/rw_data/om/ev-soc` fallback when SocketCAN is live:** On boot, `iap2bt` now pre-seeds `Vehicle` immediately only from same-boot `/run/iap2bt/ev-soc`, deferring persistent `/rw_data/om/ev-soc` (which only flushes on `>= 5%` steps) for `3 s` inside `follow_live` if no live CAN fix arrives — preventing a `2–4.5%` stale previous-drive SoC from being pushed before `SetGreenCarInitialRequest` answers at `~350 ms`.
  - **Outgoing `0xA101` telemetry diagnostics:** Added full `pctE3`, `wh/max_wh`, `range`, `chg`, and `conn` summary logging on every outgoing `0xA101` `VehicleStatusUpdate` and lowered CAN SoC step logging from `1.0%` to `0.5%` (`raw_soc` + `cluster_soc`).
- **Dual-mode (`mode=Both`) protocol resolution, cache hygiene & `ConnectSPP` reconnect resilience (`src/main.rs`, `src/aa.rs` — diagnosed from `@Adrixop95`'s Issue #2 EU 2024 Hyundai Elantra `CN7_PE` multi-stop road-test logs):**
  - **Authoritative `vbtd` attributes over `PhoneCache`:** `resolve_phone_proto` and `resolve_connected_peer_proto` now evaluate `vbtd` `Device` attributes (`VendorId` `0x004C`/`0x05AC`, `Modalias`, `UUIDs`, `EirUuid128`) **before** `PhoneCache`, and pre-seed `PhoneCache` for all paired devices on startup and device-list refresh so a stale or misclassified cache entry can never override an Apple iPhone's hardware identity across restarts.
  - **No speculative `PhoneCache` writes on async `ConnectSPP -> Ok(0)`:** Removed premature `PhoneCache::record` when `vbtd` accepts an outbound `ConnectSPP` call (`Ok(0)` only confirms the SDP/RFCOMM lookup was queued, not that the remote phone supports that UUID), preventing an unknown-device dual-mode probe from poisoning `/rw_data/om/iap2/phones.cache` with `android` on an iPhone.
  - **Boot/quick-stop `connect_early` & `connect_tick` retry hardening:** `connect_early` and `connect_tick` now filter to bonded, BT-connected (`Connected == true`) peers via `dial_device_projection` (supporting both CarPlay and Android Auto on the 30 s idle backstop) and retry within the 45 s early boot window when `vbtd` returns transient `Ok(7)` or the phone finishes BT ACL connection slightly after 20 s.
- **Per-device CarPlay vs Android Auto icon in `BluetoothHMI` (`templates/iap2_bridge.sh.in`, `src/main.rs`):**
  - Added `GET http://127.0.0.1:7099/proto?addr=<MAC>` (`ios` / `android` / `unknown`) backed by `PhoneCache`'s in-memory protocol map, and updated `bt_ui_bind` across `eco3.0`, `new2.0`, and `genesis` to use valid theme textures (`img_projection_ios_d`/`_s` and `img_projection_android_d`/`_s`) per paired device row rather than a single global `mode=both` icon.
- **Cluster/HUD post-arrival 11-second oscillation fix (`src/hud.rs`), benign `AUDIO_GLITCH` filter (`scripts/flight_watch.sh`) & deploy `collect` guard (`usb-control/payload.sh`):**
  - Latched arrival completion (`arrived_latched`) once `ARRIVED_HOLD` (`10 s`) blanks the cluster (`guidance ended (arrived)`), ignoring duplicate 1 Hz `state == 2` keepalives from iOS until a new active route begins.
  - Filtered `0 below zero` stream pause/teardown re-anchors out of `flight_watch.sh`'s `AUDIO_GLITCH` trigger, and guarded standalone `collect` execution in `usb-control/payload.sh` during `deploy`/`deploy-all` so leftover `collect` markers never delay installation or reboot.
- **Bundled `IONIQ Tools v2.4.1` in `IONIQ-AIO-USB-*.zip`:**
  - All-in-One USB packages now include **`IONIQ Tools v2.4.1`**: full UI & backend internationalization (`English`, `Français`, `Italiano` — `@kelyaenn`), Top Status Bar / `★` CarPlay & Android Auto shortcut fix (`ioniqApp#5`), Safety Disclaimer Auto-Confirm cold-boot fix (`ioniqApp#6`), and direct AIO `deploy-all` reboot without intermediate log-collection pause.

## 2026-12-22 (`v1.1.11`: Fix Apple Maps multi-index `current_maneuver_list` cluster TBT handover & bundle `IONIQ Tools v2.3.0` in AIO packages)

- **Multi-index `current_maneuver_list` cluster TBT handover fix (`third_party/ioniq5-mods/iap2-bridge/src/hud.rs` — contributed & car-verified on IONIQ 6 by `@kelyaenn` in PR #12):**
  - While one maneuver hands over to the next, Apple Maps sends two indices in `current_maneuver_list` (e.g. `[1, 2]` while counting down to `#2`, then `[3]`), where the **last** index is the active maneuver shown on CarPlay and counted down to. Using `current.last()` across frame building, maneuver relevance, and eviction ensures upcoming close-by maneuvers (such as a roundabout `150 m` after a right turn) appear immediately as the cluster's "next" instruction instead of being pushed to the 3rd slot.
- **Bundled `IONIQ Tools v2.3.0` in `IONIQ-AIO-USB-*.zip`:**
  - All-in-One USB packages now include **`IONIQ Tools v2.3.0`**, adding full **Kia (`qml_new2.0` / `new_qml`) & Genesis (`qml_genesis`)** Home Screen / Status Bar / Auto-Confirm support, event-driven **EU Speed Limit Information (`SLI`) on Ignition**, and **English default UI** (`@thewillwilson`).

## 2026-12-22 (`v1.1.10`: Preserve custom `mode.conf` on in-place AIO updates & prefer fresh `iap2/payload.sh` over legacy `payload.carplay.sh`)

- **Seamless combined updates from older separate installs (`scripts/make-aio.sh`, `ioniqApp/deploy/payload.sh`):**
  - `IONIQ-AIO-USB-Install.zip` now preserves an existing car's `/rw_data/om/iap2/mode.conf` on in-place updates (defaulting new installs to `mode=both`), matching `addioCable-USB-Install.zip`.
  - `IONIQ Tools` (`v2.2.1`) now prefers `iap2/payload.sh` over any leftover legacy `payload.carplay.sh` on unformatted USB sticks so upgrading an old manual dual-payload stick with `IONIQ-AIO-USB-Install.zip` always executes the latest `addioCable` installer.

## 2026-12-22 (`v1.1.9`: Gen3 3D roundabout cluster view, All-in-One `IONIQ-AIO-USB-*.zip` packages & zero-rename coexistence with `IONIQ Tools`)

- **Gen3 3D roundabout cluster view (`third_party/ioniq5-mods/iap2-bridge/src/hud.rs` — contributed & car-verified on IONIQ 6 by `@kelyaenn` in PR #11):**
  - Within `400 m` of a right-hand-traffic roundabout on `Gen3` (`IONIQ 6`, `IONIQ 5`, `EV6`), sends `0x4CC` near mode `0x20` with the exit angle in `arrow` and `0x640` as `ff ff ff 00 ff ff ff <bar>` (matching built-in Hyundai Nav captures byte-for-byte), unlocking the native **3D roundabout view** on the cluster during CarPlay / Android Auto guidance.
- **All-in-One (`addioCable` + `IONIQ Tools`) USB packages & `./install.sh --aio` (`scripts/make-aio.sh`, `.github/workflows/release.yml`, `install.sh`):**
  - Added 1-command `scripts/make-aio.sh` (and automated CI publishing in `.github/workflows/release.yml`) producing ready-to-unzip **`IONIQ-AIO-USB-Install.zip`** (`CarPlay-Only` & `AndroidAuto-Only` variants), **`IONIQ-AIO-USB-Collect-Logs.zip`**, and **`IONIQ-AIO-USB-Uninstall.zip`** so non-technical users can install, update, collect logs, or factory-uninstall both suites in one single USB plug-in.
- **Zero-rename any-order coexistence on shared USB sticks (`usb-control/payload.sh`, `scripts/make-release.sh`, `scripts/collect_logs.sh`, `install.sh`):**
  - Staged self-contained `iap2/payload.sh` + `iap2/SHA256SUMS` and bidirectional `ioniqapp/payload.sh` handoff (`IONIQAIO_NO_CHAIN` / `IONIQAIO_FROM_IQ`), eliminating manual `payload.sh -> payload.carplay.sh` renaming and root `SHA256SUMS` collisions regardless of which zip or `./install.sh` is applied first.
  - Added `deploy-all`, `uninstall-carplay` (used by `addioCable-USB-Uninstall.zip` so removing `addioCable` preserves `IONIQ Tools`), and `uninstall-all`, ensured all USB markers are non-empty 2-byte files for Linux 4.1 exFAT safety, and unified combined `collect` popups into a single `"addioCable + IONIQ Tools - Logs Ready"` notification.

## 2026-12-22 (`v1.1.8`: Fix first-boot DHCP server startup ordering & `ap_keeper` DHCP self-healing; verify EU 2024 Hyundai Elantra `CN7_PE`)

- **First-boot `dhcp_up` before `write_conf` ordering fix & DHCP watchdog (`templates/iap2_bridge.sh.in` — diagnosed & reported by `@Adrixop95` in Issue #2 on EU 2024 Hyundai Elantra facelift `CN7_PE`, `260820`):**
  - On the very first boot after USB installation (before `/rw_data/om/iap2/boot.conf` exists, so `BR=""`), `bootrun` previously invoked `dhcp_up` before `write_conf` created `/rw_data/om/b/iap2bt.conf`, causing `iap2bt dhcpd` to exit immediately with `No such file or directory`. Without DHCPv4 answers on `wlan0`, iOS established CarPlay over IPv6 link-local (`fe80::`) and then timed out DHCPv4 every `~60.2 s` (`WLC_E_DISASSOC_IND reason 8`), briefly dropping and reconnecting the session until the second cold boot (and preventing IPv4-based Wireless Android Auto on the first boot).
  - Moved `dhcp_up` in `bootrun` so `$CONF` (and `10.42.0.1/24` on `wlan0`) is always written before `iap2bt dhcpd` starts (and before `start_iap2bt` hands Wi-Fi credentials to the phone on first boot), and added UDP port 67 (`:0043`) watchdog self-healing in `ap_keeper` so `dhcpd` is automatically restarted if ever absent while the AP is on air.
- **Verified European 2024 Hyundai Elantra facelift (`CN7_PE`, `5W.XXX.S5W_L.001.001.260820`, Broadcom PCIe `0x43ef` 5 GHz VHT80 ch 149):**
  - Confirmed Wireless CarPlay, `Elantra-CarPlay` SSID auto-naming, non-EV (`-et:0`) auto-detection, `libhudshim.so` early load, and `2D` (`0x115`) cluster Turn-by-Turn guidance working on EU `CN7_PE` (`README.md`, `CHANGELOG.md` — thanks to `@Adrixop95`).

## 2026-12-22 (`v1.1.7`: Universal `2D` vs `3Gen` cluster TBT auto-detection via `CANService`, i30 Sedan N / Elantra `CN7_PE` support, and Google Maps iAP2 `0x5201` resilience)

- **Universal OEM `2D` vs `3Gen` cluster Turn-by-Turn auto-detection (`third_party/ioniq5-mods/iap2-bridge/src/hud.rs` — diagnosed from `@mysteryguy2107-svg`'s Issue #10 2024 Hyundai i30 Sedan N AU `CN7N_PE.AUS.S5W_L.001.001.260820` `addioCable-bugreport.txt` & `/navi2/Bin/AppNavi` disassembly):**
  - Stock `AppNavi` (`createCANReceiver` at `0x1dbbc30`) launches `/Bin/CANService 1 <ecCanDBGeneration> 0 <ecoType>`, and every Linux cluster sender (`sendClusterTurnData_Linux`, `sendClusterSubInfoData_Linux`, `sendClusterTBTListInfo_Linux`, `sendClusterDestNameData_Linux`) branches on `ecCanDBGeneration <= 1` (`0` or `1` -> Classic `2D` `0x115` / `0x123` / `0x1E7` / `0x507` / `0x3CA` / TP `0x49B`, big-endian distances) vs `ecCanDBGeneration >= 2` (`2` or `3` -> `Gen3` `0x4CC` / `0x63E` / `0x640` / `0x4E8` / TP `0x6E7`, little-endian distances).
  - Updated `hud::detect_profile` to read `CANService`'s `ecCanDBGeneration` (`argv[2]`) across all Gen5W_L models (plus immediate boot-time matching for `i30` / `Elantra` / `Avante` `VBTConfig.json` names and `-vv:74` / `-vv:92` / `-pvv:0x12` / `-pvv:0x3d` / `-pvv:0x3f` flags), fixing missing cluster TBT on `CN7_PE` / `CN7N_PE` and other non-E-GMP `2D`-cluster vehicles while keeping `IONIQ 5`, `IONIQ 6`, and `EV6` (`CANService 1 2 0 4`) strictly on `Gen3`.
- **Google Maps CarPlay `0x5201` (`RouteGuidanceUpdate`) resilience (`third_party/ioniq5-mods/iap2-bridge/src/hud.rs`):**
  - Added a lenient TLV fallback decoder when strict `iap2-csm` decoding rejects an optional `0x5201` parameter (such as a non-NUL-terminated multi-byte UTF-8 display string or non-standard scalar width), preserved active `current_maneuver_list` indices across partial `0x5201` updates with empty 0-byte `current_maneuver_list` TLVs, and fell back to the first queued `0x5202` maneuver (or `0x09` calculating keep-alive when distance is not yet known) when Google Maps sends `state = 1` before populating `current_maneuver_list`.
- **Auto-disable Apple Maps EV Routing on ICE / HEV / PHEV cars & per-model SSIDs (`src/hud.rs`, `src/conf.rs`, `src/main.rs`, `templates/iap2_bridge.sh.in`):**
  - Auto-disables `ev` (and reports `gasoline` instead of `electric` in iAP2 identification) when `AppProjection` / `AppHomeScreen` / `AppNavi` runs with non-EV `-et:0` (ICE), `-et:16` (PHEV), or `-et:24` (HEV) unless `ev=1` is explicitly pinned in `extra.conf`, preventing Apple Maps from prompting petrol/hybrid cars like the `i30 Sedan N` to set up EV charging stops.
  - Added `i30-CarPlay` and `Elantra-CarPlay` 5 GHz AP SSID auto-naming, and documented verified Wireless Android Auto Cluster/HUD TBT on **2022 Hyundai IONIQ 5** (`#8`) and Wireless CarPlay on **2024 Hyundai i30 Sedan N (`CN7N_PE`)** (`#10`).

## 2026-12-22 (`v1.1.6`: Fix CarPlay first-tap reopen rollback, BT->Wi-Fi iAP2 handover storm, and Wireless AA Cluster/HUD TBT & WPP races)

- **CarPlay first-tap Home Screen reopen `rollbackTransition` fix (`vendor/cpaac.c` — diagnosed from `@sjepper`'s Issue #9 2022 Kia EV6 EU `260820` `addioCable-bugreport.txt` & `/app/bin/AppProjection` disassembly, live Gen5W_L VM verified):**
  - When Wireless CarPlay connects while the head unit is still on the boot Safety Disclaimer (`APP_STANDBY`), `AppProjection` initializes CarPlay in `screen(accessory)` (`Borrow`, `history->screen.type == 2`). On the user's first tap on the Home Screen CarPlay icon (`CCarPlayCtrl::showWindowFG`, `reason=41`), stock `CCarPlayCtrl::handleEventModes(13)` (`0xcb0d9`) hits an OEM early-return bug on `history->screen.type == 2` and calls `CarPlayAppFrameworkRequestUI("")` without first calling `CarPlayAppFrameworkChangeModes(Screen=Take)`, causing iOS to ignore `RequestUI` and `ApplicationManager` to stall for `10 s` before aborting with `ResponseHandler::rollbackTransition [1][11][110]`.
  - Interposed `CarPlayAppFrameworkChangeModes` and `CarPlayAppFrameworkRequestUI` in `libcpaac.so`: whenever `AppProjection` calls `RequestUI` while `priv->currentModes.screen` (`+0x1f0`) is not `controller` (`1`) and no `Screen=Take` was sent within `750 ms`, `libcpaac.so` automatically promotes the screen mode with `CarPlayAppFrameworkChangeModes(Screen=Take, pri=500, take=500, borrow=100)` first (opt-out via `/run/iap2bt/cpaac.norequi_take`).
- **Bluetooth-to-Wi-Fi iAP2 tunnel handover closure fix (`third_party/ioniq5-mods/iap2-bridge/src/main.rs` — diagnosed from `@sjepper`'s Issue #9 `iap2bt.log`):**
  - On `tunnel::Up::Start` (when the in-session Wi-Fi iAP2 tunnel `T1` opens and iOS disables Bluetooth iAP2 ACKs via `disableBluetooth`), unconditionally close any open Bluetooth iAP2 `session` (not just `gated` resync sessions), preventing `Vehicle::push_status` (`0xA101` 898-byte EV updates) from triggering a 38-second Bluetooth RFCOMM retransmit storm (`Normal -> Dead after 40597 ms`) on the shared Broadcom BT/Wi-Fi combo radio.
- **Verified 2022 Kia EV6 EU (`CV_E.EUR.S5W_L.001.001.260820`, `ERIS v1.0.0`) compatibility (`README.md`, `docs/SUPPORTED.md`, `.github/workflows/release.yml` — reported & tested by `@sjepper` in Issue #9):**
  - Confirmed Wireless CarPlay, glitch-free audio, NowPlaying + artwork, Gen3 Cluster/HUD Turn-by-Turn (`0x4CC`), and Apple Maps EV Routing on Wi-Fi-equipped Kia EV6 `260820` units.

- **Wireless Android Auto Cluster/HUD Turn-by-Turn service discovery (`vendor/aawireless.c` — diagnosed from `@Neekaulth`'s Issue #8 EU IONIQ 5 `addioCable-bugreport.txt` & firmware disassembly, live Gen5W_L VM verified):**
  - Stock Gen5W_L `/app/bin/AppProjection` registers `IMediaPlayBackStatusServiceCB` and `IPhoneStatusServiceCB` but never calls `CAndroidAutoInterface::setInstanceINavigationStatusServiceCB`, leaving `CAndroidAutoMain::mEnableNavigationStatusService` (`+0x80831`) at `0` so `CAndroidAutoMain::initOptionalServices` skipped `LinuxNavigationStatusEndpoint` and omitted `NavigationStatusService` from `ServiceDiscoveryResponse` (causing Android phones to send `callbackNaviFocusRequest(1)` without streaming `0x8003..0x8005` TBT events).
  - Added a zero-offset PLT interposer on `_ZN16CAndroidAutoMain20initOptionalServicesEPh` (and early arming on `CAndroidAutoMain` initialization) that registers a crash-proof static `INavigationStatusServiceCB` dummy vtable via `CAndroidAutoMain::setInstanceINavigationStatusServiceCB` (opt-out via `/run/iap2bt/aa.no_tbt`), enabling `NavigationStatusService` in `ServiceDiscoveryResponse` so Google Maps / Waze stream live Turn-by-Turn guidance to `NavigationStatusCallback` -> `/run/iap2bt/aa_nav.sock` -> `iap2bt` (`hud.rs`).
- **First-pair & early-boot Wireless Android Auto WPP connection race fixes (`third_party/ioniq5-mods/iap2-bridge/src/{aa.rs,main.rs}` — diagnosed from `@Neekaulth`'s `flight-recorder.log`):**
  - Extended `aa::run_session`'s early-boot connect retry window on `/run/iap2bt/aa_spp.sock` from `1.5 s` (`15 x 100 ms`) to `15.0 s` (`150 x 100 ms`, cancellable immediately on session close) so phones opening inbound RFCOMM at `up ~13 s` before `AppProjection` finishes launching (`up ~16–22 s`) connect on the first attempt without `DisconnectSPP`/`ConnectSPP` churn.
  - Resolved peer protocol via `PhoneCache` and `vbtd` device attributes (`VendorId` `0x004C`/`0x05AC`, `Modalias`, `UUIDs`, `EirUuid128`) when `0xF0` (`TAP: channel opened`) arrives ahead of D-Bus `SerialPort` registration (while preserving multi-device background-SPP isolation when a session is active), and switched the 250 ms silent-peer fallback in `Both` mode to `AndroidAuto` (since iAP2 peers transmit `FF 55` immediately on open whereas WPP peers remain silent waiting for the Head Unit's `WifiVersionRequest`).

## 2026-12-22 (`v1.1.5`: Fix Gen3 cluster TBT next-maneuver distance & `< 1 km` metric approach units)

- **Gen3 (`IONIQ 6`, `IONIQ 5`, `EV6`) cluster Turn-by-Turn distance fixes (`third_party/ioniq5-mods/iap2-bridge/src/hud.rs` — contributed & car-verified by `@kelyaenn` in PR #7):**
  - Fixed `0x63E` byte 1 encoding to `(u2 << 4) | t2` (next maneuver's unit in high nibble, tenths in low nibble, matching built-in Hyundai Nav DLT captures) and stopped sending `0x641` during active guidance (kept on guidance end), fixing `"15 m"` / miles misrendering on `> 1 km` next maneuvers in Apple Maps.
  - Sent `"no distance"` (`unit = 0xF`, `0xFFFF`) instead of `"0 m"` when Google Maps omits `distance_between` on upcoming maneuvers.
  - Switched metric distances strictly on `< 1000 m` (metres) vs. `>= 1000 m` (km) like built-in Hyundai Nav so Apple Maps approaches below `1 km` display e.g. `585 m` instead of `0.5 km` (imperial `miles`/`yards` behavior unchanged).

## 2026-12-22 (`v1.1.4`: Auto-name 5 GHz AP SSID per vehicle model — IONIQ 5/6, Inster, EV6)

- **Per-model 5 GHz AP SSID auto-naming (`templates/iap2_bridge.sh.in`, `build/iap2-bridge/`, `scripts/make-release.sh`, `src/conf.rs` — contributed by `@thewillwilson` in PR #6):**
  - Auto-names the wireless AP from `VBTConfig.json` (`Default Device Name`): `IONIQ5-CarPlay` (`IONIQ 5`), `IONIQ6-CarPlay` (`IONIQ 6`), `Inster-CarPlay` (`Inster`), `EV6-CarPlay` (`EV6`), and `Hyundai-CarPlay` generic fallback, migrating cached `boot.conf` / `boot-ap.conf` across updates while ignoring LG's early-boot `"Soul"` placeholder.

## 2026-12-22 (`v1.1.3`: 1-step privacy-redacted USB log collector, `addioCable-USB-Collect-Logs.zip`, and GitHub Issue templates)

- **1-step privacy-safe USB log collector (`scripts/collect_logs.sh`, `usb-control/payload.sh`, `install.sh --collect`, `scripts/make-release.sh`):**
  - Added `addioCable-USB-Collect-Logs.zip` (~17 KB ready-to-unzip package on Releases), `./install.sh --collect`, and case-insensitive `.txt` marker handling (`collect.txt`, `logs.txt`, `mode-*.txt`, `disable-ap.txt`, `enable-ap.txt`, `reboot.txt`) so Windows users with hidden `.txt` extensions never hit a silent no-op.
  - Produces a single self-contained, Notepad-readable `addioCable-bugreport.txt` (plus `addioCable-logs.tar.gz` and `LOGS-READY.txt`) at the top of the USB stick and triggers a native on-screen `"addioCable - Logs Ready"` popup via `NotificationManager` (`NotifySystemPopupRequest`) once synced (no reboot, no interruption to CarPlay / Android Auto).
  - Automatically scrubs literal Wi-Fi PSKs (`ap.psk`, `aa.env`, `wpa5.conf`), VINs, dialled/caller phone numbers, and middle MAC address bytes (`AA:BB:CC:xx:xx:FF`, preserving vendor OUI + last byte for multi-phone correlation), while capturing `SINON`/`ERIS` + Smack state, `/etc/version.txt`, process cmdlines/maps (`AppProjection`, `CANService`, `micommanager_userspace`), Android Auto `:5288` / `wpa5` / `dhcp` logs, SocketCAN EV status, and decoded `dlt-convert` projection & cluster TBT extracts.
- **GitHub Issue forms & reporting guide (`.github/ISSUE_TEMPLATE/{config,bug_report,new_car_or_tbt}.yml`, `docs/REPORTING-ISSUES.md`, `README.md`):**
  - Added structured GitHub Issue forms for bug reports and new Hyundai/Kia model / cluster Turn-by-Turn support, plus step-by-step instructions in `docs/REPORTING-ISSUES.md`.

## 2026-12-21 (`v1.1.2`: Fix continuous 5 Hz `can1` AC/DC EV charging & unplug detection + DC fast-charge bit offset)

- **Physical E-GMP / Inster EV charging & unplug tracking (`third_party/ioniq5-mods/iap2-bridge/src/ev.rs` — diagnosed from `@Kelyaenn`'s 60 s real-car IONIQ 6 AC-charging capture vs. driving capture and OEM `AppHomeScreen` / `TmsVcrmApp`):**
  - Track continuous 5 Hz `can1` charging state from `0x0C83_2001` (`BMS_01_200MS` `data[4] & 0x04`) and `0x0EC3_B501` (`OBC_01_200MS` `data[3] & 0x20`) alongside `0x0EC3_B502` (`OBC_AcPwrDis` `0.1 kW` AC charging power on `can0` + `can1`), so mid-session plug-in and unplugging self-update within `200 ms` without relying on non-periodic `0x0C83_2501` event frames (and guarding against early-boot `0x0C83_2501` zero-bounces).
  - Fixed `0x0942_5A02` / `0x25C` DC fast-charge bit offset from `(data[0] >> 2) & 0x03` (`EV_EvseFltAlrmSta`) to `(data[0] >> 4) & 0x03` (`EV_FstChrgSta`, verified live in `gen5w-vm`), added BMS-charging + OBC-idle DC connector inference (`Combo2` / `Combo1`), and added Classic `2D` (`Inster`) 11-bit `0x5AE` (`CF_Bms_ChgSts`, `data[1] bit 5`) charging detection.
  - Documented Apple Maps' `Vehicles` card UI behavior (`Maps.app` `VehicleBatteryView` displays `%` and `Last connected` only, while `Navigation.framework`'s `MNEVChargingStateMonitor` and Siri `Intents` consume `is_charging` (`25`) and `active_connector` (`28`) during active EV charging-stop navigation and voice queries).

## 2026-12-21 (`v1.1.1`: Fix Apple Maps EV Routing `0x1D01` multi-plug rejection, 10 s `0xA101` heartbeat, and 29-bit CAN-FD telemetry on `can0` + `can1`)

- **iAP2 `0x1D01` / `0xA101` wire-encoding & 10 s keepalive fixes (`third_party/ioniq5-mods/iap2-bridge/src/ev.rs` — diagnosed from `@Kelyaenn`'s IONIQ 6 `iap2bt.log`, `ev_soc=80` A/B test, and screenshots):**
  - Fixed iOS rejecting `VehicleInformationComponent` (`0x0014`) with `0x1D03 IdentificationRejected` (`40 40 00 0A 1D 03 00 04 00 14`), which had triggered LIVI's `exclude` fallback and caused Apple Maps to display `« (null) »` and `"EV routing not available"`. Upstream `iap2-csm` encoded `supported_charging_connectors` (`11`) and `engine_types` (`2`) as a single concatenated `[list enum]` TLV (`00 06 00 0B 01 04`) instead of repeated 1-byte `[rep enum]` TLVs (`00 05 00 0B 01` + `00 05 00 0B 04`); `EvChannel` (`fix_identification`) now rewrites `0x1D01` on the wire into repeated 1-byte enum TLVs and enables flag `15` (`range_warning_electric`) in `VehicleStatusComponent` (`0x0015`).
  - Fixed `0xA101 VehicleStatusUpdate` (`with_models_for`) to mirror parameter `6` (`range_warning`) into parameter `15` (`range_warning_electric`), sort all parameters strictly in ascending iAP2 parameter-ID order (`3, 4, 6, 11, 15, 21, 22, 23, 24, 25, 26, 27, 28, 30`), and re-send the latest `0xA101` update every `10 s` while iOS is subscribed (`0xA100`..`0xA102`).
- **Physical Gen5W_L 29-bit CAN-FD sub-frame decoding, dual-bus `can0`+`can1` listener, `SetGreenCarInitialRequest`, and `"Soul"` boot-race fix (`third_party/ioniq5-mods/iap2-bridge/src/{ev.rs,conf.rs,main.rs}` — verified from `@Kelyaenn`'s 60 s raw IONIQ 6 SocketCAN capture and OEM `/app/bin/AppHomeScreen` / `/app/bin/TmsVcrmApp`):**
  - On physical `CAN_TYPE=4` CAN-FD head units (`IONIQ 6`, `IONIQ 5`, `EV6`, `Inster`), `micom` delivers EV signals as 8-byte extended 29-bit (`CAN_EFF_FLAG`) sub-frames rather than 11-bit SFF frames. Matched OEM `AppHomeScreen::Initialize_raw_socket` filter masks (`0x1FFF_FFFF` for 29-bit sub-frames, `0x0000_07FF` for 11-bit) and decoded `0x0BC2_FA02` (`0x2FC` display SoC, 0.5% steps), `0x0C83_2001` (5 Hz periodic `can1` `BMS_01_200MS` 0.5% SoC fallback before `0x0BC2_FA02` arrives), `0x0AC2_B502` (`0x2B7` 11-bit VCU DTE), `0x0882_2501` (`0x226` 10-bit Cluster DTE + automatic `CLU_TripUnitSta` km/miles unit detection), `0x0AC2_B501` (`0x2B6` low-SoC alert), `0x0C83_2501` (`0x326` AC/charge status), and `0x0942_5A02` (`0x25C` DC fast-charge status). Excluded `0x410` (12 V auxiliary battery `ICU_BS2SoC`).
  - Changed `ev_can_iface` default to `"any"` (`can_ifindex = 0`, listening across both `can0` and `can1`) and called system D-Bus `com.lge.car.micom /Can com.lge.car.micom.can.SetGreenCarInitialRequest([1])` on socket bind so parked cars at constant SoC receive an immediate EV snapshot without waiting for a 0.5% SoC tick.
  - Withheld initial `0xA101` pushes until a real or cached SoC exists (never sending a bogus `0%` on connect), and ignored LG's early-boot `"Soul"` placeholder in `/app/data/vbt/VBTConfig.json` (`infer_name_from_ssid` fallback + live refresh on BT/tunnel session start).

## 2026-12-21 (`v1.1.0`: Live SocketCAN Apple Maps EV Routing)

- **Zero-flash-wear live SocketCAN Apple Maps EV Routing (`third_party/ioniq5-mods/iap2-bridge/src/{ev.rs,conf.rs,main.rs}` — host & live Gen5W_L VM verified under enforcing Smack):**
  - Replaced the legacy DLT-file scraper (`ev_soc_file`, which stayed empty when `dlt_keeper` was disabled by default to prevent eMMC wear) with a direct non-blocking Linux `AF_CAN` (`CAN_RAW` + `CAN_RAW_FD_FRAMES` + kernel `rx_sff` `CAN_RAW_FILTER` `0xC000_07FF`) listener on `can0`.
  - Decoded exact OEM `AppHomeScreen` EV signals for both **E-GMP `Gen3`** (`0x2FC` BMS 0.5% SoC, `0x2B7` 11-bit VCU DTE km with `hud_units=imperial` miles->km support, `0x2B6` low-SoC alert, `0x326` AC/charge state, `0x25C` DC fast-charge state) and **Hyundai Inster `Classic2D`** (`0x55D` BMS 0.5% SoC, `0x56A` 10-bit VCU DTE km + DC fast-charge flag), streaming `0xA101 VehicleStatusUpdate` (`batteryWh`, `batteryPercentE3`, `range`, `rangeMaxElectric`, `rangeWarning`, `is_charging`, `activeConnector`, plus field `26` charging curve & field `27` consumption model) over both Bluetooth and the in-session Wi-Fi iAP2 tunnel.
  - Added auto-profile defaults (`77.4 kWh` / `Combo2:235000,Mennekes:10900` on E-GMP `Gen3`; `49.0 kWh` / `Combo2:85000,Mennekes:10900` on Inster `2D`), dynamic `charging_model_json` axis scaling for custom battery packs (`ev_battery_kwh`) and regional connectors (`ev_plugs`, e.g. North America `Combo1:235000,J1772:10900`), tmpfs `/run/iap2bt/ev-soc` live caching, and eMMC-safe `>= 5%` persistence.

## 2026-12-21 (`v1.0.2`: Fix Gen3 IONIQ 6/5/EV6 cluster/HUD TBT misdetected as Inster `2d`)

- **Cluster/HUD TBT profile auto-detection fix (`third_party/ioniq5-mods/iap2-bridge/src/hud.rs` — diagnosed by `@Kelyaenn` with logs, reported by `@GooseyTheLucy` and `@Kelyaenn`):**
  - Fixed a regression introduced by the late first-guidance `/proc` profile re-check (`864426b`) where `CANService` trailing argument `"4"` (`CAN_TYPE=4` = CAN-FD, shared by E-GMP `Gen3` vehicles and Inster alike) caused `hud.rs` to switch `IONIQ 6` / `IONIQ 5` / `EV6` from `Profile::Gen3` (`0x4CC` / `0x4E8` / `0x6E7`) to `Profile::Classic2D` (`0x115` / `0x49B`), resulting in no Turn-by-Turn on the cluster or HUD.
  - Removed the bogus `CANService ... 4` check, matched E-GMP `VBTConfig.json` vehicle names (`IONIQ`, `EV6`, `EV9`, `GV60`) explicitly to `Profile::Gen3` without arming `profile_auto_fallback`, preserved `car_name` across late re-checks, and kept `Profile::Classic2D` strictly for `Inster`/`Casper` names or `-vv:85` / `-pvv:0x55` vehicle-variant flags.

## 2026-12-21 (Multi-device projection switching, 5 GHz VHT80 & 60 FPS Wireless Android Auto, popup `<b>` fix, Linux host build)

- **Multi-device wireless projection switching (`src/main.rs`, `src/aa.rs`, `src/vbtd.rs`, `vendor/aawireless.c`, `vendor/cpaac.c`, `templates/iap2_bridge.sh.in` — reported by `@GooseyTheLucy`, live Gen5W_L VM verified under enforcing Smack):**
  - Fixed kernel Smack blocking `BluetoothHMI` (`App::bluetooth`) -> `iap2bt` (`_`) loopback requests by setting `SMACK64IPIN="*"` / `SMACK64IPOUT="@"` and `Access-Control-Allow-Origin: *` on `127.0.0.1:7099` (started immediately at `iap2bt` boot) and running `bt_ui_bind` + `popup_bind` in both `boot` and `on)`.
  - Added Smack-`*` session teardown control sockets `/run/iap2bt/aa_ctrl.sock` (`requestByeByeMessage(DEVICE_SWITCH)` + `:5288` socket shutdown + `closeTcpConnection(1)` + `clearWifiConnectionInfo`) and `/run/iap2bt/cp_ctrl.sock` (closing wireless `:7000` AirPlay RTSP sockets while leaving wired USB CarPlay untouched) so switching cleanly hands over between `CarPlay <-> Android Auto`, `CarPlay <-> CarPlay`, and `Android Auto <-> Android Auto`.
  - Added `BtReconnectWatch::set_preferred` (30 s switch lock), automatic `com.lge.bluetooth.device.Connect` when tapping a paired phone whose Bluetooth ACL/HFP is disconnected, instant iOS/Android classification from `vbtd` attributes (`UUIDs`, `EirUuid128`, `Modalias`, Apple `VendorId` `0x004C`/`0x05AC`), 6 s explicit `ConnectSPP` D-Bus timeout, and same-turn alternate-protocol fallback in `both` mode.
  - Hardened `bt_ui_bind` across `eco3.0`, `new2.0`, and `genesis` (`z: 2`, `preIMG_btn_bt_popup_138` on `genesis`, `switching` highlight feedback) and added `textFormat: Text.StyledText` to `SystemPopup` `typeB.qml` so OEM wireless strings render bold **`an approved USB cable`** instead of raw `<b>` tags.
- **High-throughput 60 FPS Wireless Android Auto & fast startup (`vendor/aawireless.c`, `templates/iap2_bridge.sh.in`, `src/conf.rs`, `src/main.rs`):**
  - Unlocked Linux's 6 MB `tcp_rmem` autotuner on `:5288` by interposing `liblinux-head-unit.so`'s hardcoded 16 KB `SO_RCVBUF` lock, applied `TCP_NODELAY`, `TCP_QUICKACK`, `SO_PRIORITY=5` (802.11e WMM `AC_VI` video queue), and `IP_TOS=0x88` on both listener and accepted `:5288` sockets, and raised kernel `rmem_max`/`wmem_max` to 4 MB.
  - Interposed `LinuxVideoSinkBase::addSupportedConfigurations` in `libAAPMediaFramework.so` to raise `max_unacked` from `3` to `8` frames so 60 FPS H.264 streaming no longer stalls on Wi-Fi `MediaAck` RTT.
  - Enabled 5 GHz 802.11ac 80 MHz (`VHT80` / `HT40`, 433 Mbps PHY) on `wpa_supplicant` `mode=2` AP via `p2p_go_ht40=1` + `p2p_go_vht=1` (opt-out `no_vht`), expanded 5 GHz regulatory fallback across `DK GB US AU`, enabled `wl chanim_mode 0` by default (opt-out `chanim_on`), enabled `connect_after_bt=1` (1 s car-initiated `ConnectSPP`) by default, and pre-staged `aa.env` from cached `boot-ap.conf`.
- **Linux host build support (`build/iap2-bridge/build_iap2bt.sh`, `build/iap2-bridge/build_cpaac_zig.sh`, `.gitignore` — contributed by `@GooseyTheLucy` in PR #5).**

## 2026-12-21 (Wireless Android Auto & Dual-Mode `carplay` / `aa` / `both` support — VM-verified)

- **USB setup selector & offline mode switching (`install.sh`, `usb-control/payload.sh`, `templates/iap2_bridge.sh.in`):**
  - `./install.sh` now supports interactive mode selection (`1) Apple CarPlay only`, `2) Android Auto only`, `3) Both Apple CarPlay & Android Auto [default]`) as well as CLI flags (`--carplay`, `--aa` / `--android-auto`, `--both`, `--mode <carplay|aa|both>`), arming a stick-root `mode-<choice>` marker so `SHA256SUMS` remains untouched.
  - `usb-control/payload.sh` applies `mode-carplay` / `mode-aa` / `mode-both` during `deploy` or as standalone rebooting toggles, writing `/rw_data/om/iap2/mode.conf`, and collects `mode.conf`, `phones.cache`, and redacted AA runtime state in `diag/system.txt`.
  - `templates/iap2_bridge.sh.in` stages `/run/iap2bt/mode` before `AppProjection` starts, writes `/run/iap2bt/aa.env` on AP bring-up and channel changes, syncs `mode=` into `iap2bt.conf`, selects the matching OEM BluetoothHMI switcher icon (`img_projection_ios_*`, `img_projection_android_*`, or `img_projection_nor`/`_sel`), and skips `libhudshim.so` in `aa`-only mode.
  - Clean-room, zero-`ptrace`, single-daemon architecture: in-process `AppProjection` Qt meta-object warmup + native `liblinux-head-unit.so` 5 GHz WPP channel injection (`vendor/aawireless.c`, tracked by `scripts/make-release.sh`) paired with `iap2bt`'s dual-protocol RFCOMM router and per-MAC phone family cache.
  - **Verification:** Wireless CarPlay remains car-verified on Hyundai IONIQ 6 & Inster (`260128`/`260820`); Wireless Android Auto and dual-mode are host-tested and live Gen5W_L QEMU VM verified (**not yet verified on a physical car**).

## 2026-12-21 (Hyundai Inster: TBT list card above 400 m)

- **2D TBT list (`third_party/ioniq5-mods/iap2-bridge/src/hud.rs`, reported by `@Keevy`):** above 400 m the Inster
  cluster swaps the junction arrow for its upcoming-turns list card. The `2d` profile never sent that list, so the
  cluster showed its animated "loading" bars until the turn was within 400 m. `Profile::Classic2D` now sends the 2D
  TBT list the way the Inster's own `AppNavi` does (`sendClusterTBTListInfo_Linux` / `sendClusterTBTListTPInfo_Linux`,
  layout as road-tested in `cohaolain/ndg`): `0x507` + `0x3CA` (item 1 = the current maneuver's distance, items 2/3 =
  the next maneuvers when the phone gives their distance) and the `F2` names (far icons + road) on TP `0x49B`, blanked
  first with `F2 00 00`. Rerouting sends the empty list (all `FF`); guidance end clears `0x507`/`0x3CA` and the names.
  `Profile::Gen3` (IONIQ 5/6) is unchanged. Unit-tested; **not yet verified on the car**.

## 2026-12-20 (Hyundai Inster `Classic2D` far-mode & roundabout TBT fix, stale-bundle guard, PSK redaction)

- **Hyundai Inster (`Profile::Classic2D`) cluster TBT fix (`third_party/ioniq5-mods/iap2-bridge/src/hud.rs`, `hudshim/hudshim.c` — reported with drive log by `@Keevy`, cross-checked against `cohaolain/ndg` 2D `AppNavi` RE):**
  - Fixed `0x115` (`HU_CLU_PE_02`) far-mode (`> 400 m`) encoding to match OEM Inster `AppNavi` (`sendClusterTurnData_Linux`): `TBT_Direction = 0xFF`, `byte 6 = 0x0F` (`< 1000 m`) or `0x1F` (`>= 1000 m`), and `byte 7 = 0xF0 | tenths` (`TBT_BarLevel = 0xF` off), plus `bar_lvl << 4` in near mode and `0xFF` in `0x123` (`HU_CLU_PE_07`) byte 6 (`BAR_NOLANE`). Previously, far-mode maneuvers sent `TBT_Direction != 0xFF` with `byte 6 = 0x00 / 0x10` and `TBT_BarLevel = 0`, causing the 2D cluster to reject the maneuver card past 400 m.
  - Added 2D-specific maneuver opcodes in `look_for_profile(..., Profile::Classic2D)` while keeping `Profile::Gen3` (IONIQ 5/6) unchanged: near roundabouts use OEM 2D `0x21` (LHT clockwise) / `0x20` (RHT anticlockwise), highway forks and off-ramps use 2D `0xAD`/`0xAE` (far) and `0x19` + `0x0C`/`0x24` (near), LHT U-turns use `0x48` (far) + `0x1F`/`0x0C` (near), and empty 2D destination TP (`0x49B`) uses 4-byte `F4 00 00 00`.
  - Added `-pvv:0x55` detection and lazy first-guidance `/proc` re-check when `hud_profile=auto` started before `AppNavi`, and added 2D list CAN IDs `0x507`/`0x3CA` to `libhudshim.so`.
- **Release packaging guard & log privacy (`scripts/make-release.sh`, `third_party/ioniq5-mods/iap2-bridge/src/conf.rs`):**
  - `scripts/make-release.sh` now fails closed with rebuild instructions whenever `build/iap2-bridge/bundle/` is older than Rust/C/template sources or missing `libcpaac.so` / `libhudshim.so` when unit build inputs are present, preventing `git pull && ./scripts/make-release.sh` from silently re-packaging stale binaries.
  - Redacted `passphrase` in `Conf`'s `Debug` implementation so `iap2bt.log` never logs the car's Wi-Fi AP PSK in cleartext.

## 2026-12-19 (Cluster/HUD distances in yards/miles, tested on IONIQ 5)

- **Imperial cluster/HUD TBT distances (`src/hud.rs`, `src/conf.rs`, `src/main.rs` — contributed and car-verified on IONIQ 5 by `@thewillwilson`):**
  - Decoded the Gen3 cluster distance-unit encoding from factory-navigation captures on an IONIQ 5 (`260128`): unit nibble `0` = metres, `1` = km (whole + tenths), `2` = miles (whole + tenths), `4` = yards (the value is yards); `0x4E8` byte 6 is `0x60` metric / `0x50` imperial.
  - `hud.rs` now encodes `0x4CC`, `0x63E`, `0x641` and `0x4E8` distances in the unit the phone reports (`distance_to_maneuver_units` / `distance_remaining_units`, iAP2/LIVI `NavigationDistanceUnit`), with a magnitude fallback (yards below ~0.2 mi) when the phone sends none, instead of hardcoding metric. Metric output is unchanged.
  - Added `hud_units` (`auto` default: follow the phone; `metric`; `imperial`) in `src/conf.rs`; e.g. `hud_units=imperial` in `iap2_extra.conf` forces yards/miles.
  - Known limit: the compact near-maneuver `0x4CC` form has no unit field and stays in metres.
  - Added unit tests pinning the encoding to the captured IONIQ 5 frames (`enc()` / `sub_for()`).

## 2026-12-19 (Zero-restart early `libhudshim.so` filter, `>= 1 km` cluster/HUD TBT distances, and session stability)

- **Zero-restart early `libhudshim.so` cluster TBT filter (`om-hudshim-early.service`, default-on — car-verified by `@Kelyaenn`):**
  - Diagnosed and car-verified on IONIQ 6 (`260128`) by **`@Kelyaenn`** (Kelyan Pegeot Selme): while CarPlay guides, built-in `AppNavi` keeps writing `0x4CC 08 00 00 <heading>` (compass on heading changes / roundabouts) as well as passive junction-assist `0x640` countdowns and TP `0x680`/`0x681` lane splits through `micommanager_userspace` -> `/dev/ttyS1`, overriding CarPlay's TBT card and road names.
  - Added `build/iap2-bridge/out/om-hudshim-early.service` (`DefaultDependencies=no`, `After=rw_data.mount`, `Before=dbus-com.lge.car.micom.service`, ordering-only with no `Requires=`) and `hudshimearly` / `hudshimwait` in `templates/iap2_bridge.sh.in`: bind-mounts `libhudshim.so` over `/usr/lib/libdlt.so.2.17.0` before `micommanager_userspace` starts (~4.7 s), removes the bind as soon as `micommanager_userspace` maps it (~5.7 s) with **zero service restarts**, supports both `260128` and `260820` `libdlt.so.2.17.0` hashes, and falls back to stock after 2 incomplete boots (`hudshim.trial`).
  - Enabled by default on wireless CarPlay boots (`hudshim-off` / `nohudshim` / `iap2_nohudshim` to disable; `hudshim-on` to re-enable; skipped automatically when `autostart` is off or `wiredboot` is active).
- **Cluster & HUD `>= 1000 m` (`km`) TBT distance fix (`third_party/ioniq5-mods/iap2-bridge/src/hud.rs`, reported with drive traces by `@Kelyaenn`):**
  - Fixed `0x4CC` far-maneuver `km` byte 6 from `0x01` to `0xF1` (`(TBT_BarLevel=0xF << 4) | TBT_Scale=1`), matching OEM `AppNavi` (`sendClusterTurnData_3GEN_Linux`) so the cluster renders distances `>= 1.0 km` instead of leaving the distance field blank until `< 1000 m`.
  - Fixed `0x63E` (and companion `0x641` unit nibbles) to encode `>= 1000 m` entries as `(tenths << 4) | 0x01` + whole `km` LE and `0xF` / `0xFFFF` for absent following turns (`sendClusterTBTListInfo_Linux`).
- **Mid-drive `AppProjection` crash fix, readiness-gated `ConnectSPP`, zombie RFCOMM cleanup & flight recorder (`src/nowplaying.rs`, `src/main.rs`, `scripts/flight_watch.sh`, `scripts/flight_collect.sh`):**
  - Deduplicated 2-3 Hz `elapsed_ms`-only `0x5001` ticks in `nowplaying.rs` so `0x55FB` is only injected on real metadata/playback/app changes, preventing an OEM `AppProjection` `QString` race (`SIGABRT` double-free) on long drives.
  - Gated `ConnectSPP` on `receiver_ready` (`cpaac.pk` + `127.0.0.1:7000` listening) so iAP2 never starts before `AppProjection` finishes booting or while `AppManager` restarts `AppProjection` for reverse cameras; added `wlan0` MAC `device_id` fallback.
  - Added D-Bus `DisconnectSPP(uuid)` cleanup whenever a stale `SerialPort` remains open, `ConnectSPP` returns `Ok(6)` (`ALREADY_CONNECTED`), or BT bring-up fails before `CarPlayStartSession`.
  - Added optional low-wear `flight-box` / `flight-off` USB flight recorder (`flight_watch.sh` + `flight_collect.sh`) and 3-boot log history rotation (`/rw_data/om/history/prev-1..3`).

## 2026-12-12 (Hotfix: disable `libhudshim.so` by default)

- **Boot hotfix (`templates/iap2_bridge.sh.in`):**
  - Made `hudshim_up()` opt-in (`hudshim_on` / `iap2_hudshim_on`) instead of running by default.
  - On real units (reported on Hyundai Inster), restarting `dbus-com.lge.car.micom.service` during `bootrun` cascades systemd `Requires=` stops to `ApplicationLauncher.service`, `AudioManager.service`, `carplay_mdnsd.service`, and `usb-automount.service`, causing white UI flashes on boot and stopping `mdnsd` (breaking CarPlay).
  - Kept the long-route `hud.rs` maneuver-cache fix active by default; `libhudshim.so` will be re-enabled only after moving it to a zero-restart early-boot bind before `micommanager` starts.

## 2026-12-11 (Cluster TBT stability: `libhudshim.so` + long-route fix)

- **Built-in `AppNavi` compass filter (`libhudshim.so`, VM-verified — pending real-car test):**
  - Cross-compiled `third_party/ioniq5-mods/iap2-bridge/hudshim/hudshim.c` (`build/iap2-bridge/build_hudshim_zig.sh`, glibc 2.25) with both **3Gen** (`0x4CC/0x4E8/0x63E/0x640/0x641/0x642`, TP `0x6E7/0x680/0x681`) and **2D/Inster** (`0x115/0x123/0x1E7/0x1E8`, TP `0x49B/0x4E1/0x4CF`) nav IDs, tmpfs logging (`/run/iap2bt/hud-shim.log`, 256 KB cap), and `/run/iap2bt/hudshim.off` runtime kill switch.
  - Integrated into `make_bundle.sh`, `gen_iap2_bridge.py`, `templates/iap2_bridge.sh.in` (`hudshim_up()`/`hudshim_down()`, brief bind-mount over `/usr/lib/libdlt.so.2.17.0` during `dbus-com.lge.car.micom.service` restart then immediately unmounted, opt-out via `iap2_nohudshim`/`nohudshim`), `make-release.sh`, and `usb-control/payload.sh`.
  - **Live Gen5W_L VM verified:** 0 Smack denials; `0x4CC` and `0x115` dropped while `/run/om_hud_own` is active while non-nav `0x4AE` passes through; instant restore when `/run/om_hud_own` is removed.
- **Long-route TBT fix (`third_party/ioniq5-mods/iap2-bridge/src/hud.rs`):**
  - Fixed an upstream bug where `maneuvers` and `lanes` were capped at 60 entries using `pop_first()`: on long trips (> 60 maneuvers, e.g. 160+ km), incoming higher-indexed `0x5202` maneuvers evicted the active early maneuvers (`#0..#N`), causing `frames()` to return `None` and freezing the cluster at the start of the route.
  - Raised the cap to 2048 with current-index-safe eviction (never evicting the active maneuver), cleared stale maneuver/lane tables on route end (`state == 0` / `end()`), and skipped redundant `render()` passes on out-of-window `0x5202`/`0x5204` updates.

## 2026-12-10 / 2026-12-11 (Hyundai Inster / 2D Classic cluster TBT & AP SSID — car-verified)

- **Multi-cluster TBT profile (`src/hud.rs`, `src/conf.rs`, `src/main.rs`):**
  - Added `hud_profile` (`auto` default, or explicit `2d` / `3gen`) with automatic detection of 2D/Classic clusters (Hyundai Inster: `VBTConfig.json` name, `CANService ... 4`, or `-vv:85`) vs 3rd-gen E-GMP clusters (IONIQ 5/6, EV6).
  - Implemented the road-verified 2D/Inster CAN layout (informed by `cohaolain/ndg`): `0x115` (`HU_CLU_PE_02`, big-endian distances), `0x123` (`HU_CLU_PE_07`, approach bar with `FF FF FF` no-lane-distance idle), `0x1E7` (`HU_CLU_PE_13`, big-endian destination/ETA), and ISO-TP `0x49B` (UTF-16LE street/destination text), never touching `0x4E8` on 2D units.
  - **Car-verified on Hyundai Inster** (2026-12-11): wireless CarPlay, NowPlaying, cluster TBT, and `Inster-CarPlay` AP all working.
- **Per-model AP SSID (`templates/iap2_bridge.sh.in`) & build fix (`build/iap2-bridge/make_bundle.sh`):**
  - Auto-selects `Inster-CarPlay` (and migrates cached `boot.conf` / `boot-ap.conf`) when `VBTConfig.json` reports an Inster head unit, while keeping `IONIQ6-CarPlay` unchanged on IONIQ 6.
  - Fixed `make_bundle.sh` to automatically rebuild `iap2bt` whenever Rust sources are newer than the cached release binary.

## 2026-12-09 (NowPlaying + Artwork bridge — car-verified)

- **Preflight & Wi-Fi probe (`scripts/preflight.sh`, `scripts/probe-wifi.sh`, `usb-control/payload.sh`):**
  - Fixed `preflight.sh` falsely rejecting supported Gen5W_L units without `owner-access.service` loaded: Gen5W_L's Broadcom Wi-Fi chip (`14e4:43ef`) is PCIe (`class 0x028000`) and `bcmdhd` is blacklisted from autoload until `iap2_bridge.sh`'s `load_wifi()` loads it. `preflight.sh` now checks `wlan0`, Broadcom PCIe (`0x14e4:0x0280*`), and Broadcom SDIO (`0x02d0`).
  - Added read-only `scripts/probe-wifi.sh` (and USB marker `probe-wifi`) to inspect all network/PCIe/SDIO/USB/driver state into `WIFI-PROBE.log`.
- **Wireless NowPlaying & Album Artwork (`iap2bt` + `vendor/cpaac.c` + `templates/iap2_bridge.sh.in`):**
  - Added `third_party/ioniq5-mods/iap2-bridge/src/nowplaying.rs` to decode iAP2 `NowPlayingUpdate` (`0x5001`) and album artwork (`art_rx`) into OEM `libiAP2AppFramework-2.0.so` `/tmp/iAp2Socket` transactions (`0x55FB` NowPlayingUpdate + `0x5687` FileTransferUpdate artwork) over `/run/iap2bt/cpnp.down`.
  - Added a transparent `/tmp/iAp2Socket` `socketpair` proxy in `vendor/cpaac.c` that preserves stock wired `iAP2Service-2.0` traffic, captures `AppProjection`'s `app_handle` from `0x2AFD`, and injects wireless NowPlaying/Artwork frames with the live `app_handle`.
  - Updated `templates/iap2_bridge.sh.in` to create `/run/iap2bt/cpnp.down` (`chsmack -a '*'`, opt-out via `iap2_nonp`) and ensure `/app/data/AppProjection/CP-AlbumArt` exists with `App::projection` Smack label.
  - Verified end-to-end in the live Gen5W_L `260128` QEMU VM (`setNowplayingInfo`, cluster CAN-TP, `/app/data/AppProjection/CP-AlbumArt/artwork_0.jpg`, **0 Smack denials**) and **car-verified** on 2026-12-09.

## 2026-12-08

- **Shim (`vendor/cpaac.c`) hardening & bug fixes:**
  - Fixed 8 MB memory/thread/socket leak in `ds_thread` on reconnects (`poll()` shutdown check).
  - Fixed `g_session` use-after-free race between `tun_down_thread` and `AirPlayReceiverSessionPlatformFinalize` (recursive mutex).
  - Made `snd_pcm_delay` EMA state per-handle (`DlySlot[8]`) to prevent main/alt/mic cross-talk.
  - Preserved `P.rate` / `P.bpf` after first-read `memset` so exact-frame mode activates immediately.
  - Cached hot-path flags/configs (1 s refresh) to remove ~200+ file opens/sec from audio callbacks.
  - Replaced `strtok` with `strtok_r`, fixed 1000× `gap` unit bug in jump logs, hardened `/tmp/iAp2Socket` tracking, capped `cpaac.log` at 4 MB, and gated WAV/biquad diagnostics behind `cpaac.diag`.
  - Added `#if CPAAC_ALSA_WRITE_HOOKS` and `CPAAC_IAP2_LOG_MAX` compile-time flags, removing the fragile `awk`/`sed` source-stripping hack in `scripts/build-socketonly-shim.sh`.
- **Bridge & USB control (`templates/iap2_bridge.sh.in`, `usb-control/payload.sh`):**
  - Folded `/tmp/vbtd` real-file install directly into `templates/iap2_bridge.sh.in`, simplifying `gen_iap2_bridge.py`.
  - Fixed `lane_send()` regex wrapping the CAN byte in literal parentheses, 5 GHz second-candidate fallback, and `collected-prev` overwrite bug.
  - Reduced eMMC flash wear: UDP sniffing (`sniff-on`) and heavy diagnostics (`diag-on`) are now opt-in instead of running on every boot.
  - Hardened `deploy` to fail closed if `scripts/preflight.sh` is missing and to verify `SHA256SUMS` on the stick; split optional UI/rootfs probes into `usb-control/probes.sh`.
- **Build portability:** Fixed unquoted backticks in `make_bundle.sh`, portable LLVM tool discovery in `build_cpaac_zig.sh` / `mkpatch_mac.py`, and temp dir leak in `mkpatch_mac.py`.

## 2026-12-06

- **Audio stutter solved (`docs/fixAudio.md`):** Root-caused to 1 ms-quantised `snd_pcm_delay` swinging 18 ms under bursty writes. Shipped compiled defaults `frames=1` (exact-frame timeline) + `ema_ms=500` (smoothed delay), verified on the car at 0 AirPlay glitches and 0 sample-time jumps.
- **Google Maps & Apple Maps TBT** verified on cluster + HUD.

## 2026-12-02

- **Wireless CarPlay works end to end** on the IONIQ 6 (Gen5W 260128): BT iAP2 bootstrap, 5 GHz AP, IPv6 link-local, `CarPlayStartSession`, AirPlay to the car's receiver.
- **Media audio:** `libcpaac` bound before `AppProjection` at boot (AAC-LC 102 + GStreamer decode).
- **Start at boot:** `om-iap2-boot.service` + autostart flag; trial counter reset fixed.
- Added offline USB control payload (`usb-control/payload.sh`).

## 2026-12-01

- Rooted unit (SINON), Wi-Fi + SSH bring-up, first AP and `iap2bt` experiments.
