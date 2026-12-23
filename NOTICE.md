# Notices and attribution

- **LIVI** — https://github.com/f-io/LIVI (GPL-3.0-or-later): the iAP2 stack used by `iap2bt`
  (`livi-helper-stack`, `iap2-link`, `iap2-csm`, `iap2-mfi`, `livi-wifi`), and the car description
  `vspi.bplist` (vehicleStateProtocolInfo) and `iap2vs`, which `build/iap2-bridge/gen_vspi.sh` builds from LIVI's
  `livi-cp` vehicle-state source at the same revision. Based on LIVI by Lasse Heitgres
  (https://github.com/f-io/LIVI).
- **carplay-ultra-lite-gen5w** (SafariForest, GPL-3.0, Android Gen5W): reference for the
  vehicle-state approach (which SETUP/`/info` entries iOS needs); no code copied.
- **ioniq5-mods iap2-bridge share** (by **cloudpapi**) — upstream base for the orchestration script, the patched `vbtd`
  approach, the `cpaac` shim concept and the Owner-menu deploy; `templates/iap2_bridge.sh.in` and
  `vendor/cpaac.c` are modified copies from it. The cleaned source copy (2026-12-01,
  GPL-3.0-or-later) is vendored at `third_party/ioniq5-mods/` with its `SHARE-NOTES.md`.
  The car firmware inputs it expects (`firmware-inputs/`) are Hyundai/LG files and are **not**
  included; collect them from your own unit (`build/iap2-bridge/collect_from_unit.sh`).
- **cohaolain/ndg** — https://github.com/cohaolain/ndg: Hyundai Inster (`2D` classic) cluster CAN
  frame documentation (`0x115`, `0x123`, `0x1E7`, ISO-TP `0x49B`) used as reference for the `2d`
  profile in `third_party/ioniq5-mods/iap2-bridge/src/hud.rs`.
- **Open Android Auto** — https://github.com/mrmees/open-android-auto (GPL-3.0-or-later):
  Android Auto sensor channel (`SensorSourceService`, `SensorRequest`, `SensorBatch`,
  `FuelType`, `EVConnectorType`) protocol message definitions used as a clean-room reference for
  Android Auto EV telemetry in `vendor/aawireless.c` and `third_party/ioniq5-mods/iap2-bridge/src/ev.rs`.
- **Apple CarPlay / AirPlay frameworks** referenced in the documentation are the car's own vendor
  files; they are not redistributed in this repository.

Files that are deliberately **not** committed: `AP.txt`/WPA passphrase, `iap2bt`, `libcpaac.so`,
patched `vbtd`, the unit's framework libraries and firmware, `unit-bin/`, `logs/`, build outputs.

## USB Wi-Fi

The release builder extracts the [NDG USB Wi-Fi module](https://github.com/arvkmr/ndg/tree/479a5733e4376e5e0c899fab3dcdc16702d8a739/tooling/modules/usb-wifi)
from arvkmr/ndg. The NDG loader and selector retain their GPLv3 license.
The [driver source and build recipe](https://github.com/arvkmr/ndg/tree/479a5733e4376e5e0c899fab3dcdc16702d8a739/third_party/usb-wifi)
identify the Realtek and Linux driver sources. The package includes the GPLv2
text, Realtek notices and the Ralink license for unmodified rt2870.bin.
See [USB Wi-Fi](docs/USB-WIFI.md) for the corresponding source archive.
