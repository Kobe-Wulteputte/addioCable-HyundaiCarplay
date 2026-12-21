# EV routing over CarPlay (charging stops, battery on arrival)

**Status: Implemented in `iap2bt` (`src/ev.rs`, `src/conf.rs`, `src/main.rs`) — host & live Gen5W_L VM verified (2026-12-21); pending physical road-trip confirmation.**

- **Live SocketCAN telemetry (`can0`, zero eMMC flash wear):** `iap2bt` opens a non-blocking `AF_CAN` `CAN_RAW` socket (`CAN_RAW_FD_FRAMES` + kernel `rx_sff` `0xC000_07FF` filter) on `can0` (`ev_can_iface=can0`, `off` to disable):
  - **E-GMP `Gen3` (`IONIQ 6`, `IONIQ 5`, `EV6`, `EV9`, `GV60`):** `0x2FC` byte 7 (`xEV_SocDis`, 0.5% steps), `0x2B7` bits `0..10` (`VCU_DteBaseVal`, 11-bit km), `0x2B6` bits `34..36` (`VCU_LowSocAlertSta`), `0x326` (`CHRG_ChrgSta` + `CHRG_StndChrgSta` AC), and `0x25C` (`EV_FstChrgSta` DC).
  - **Classic `2D` (`Hyundai Inster` / `Casper`):** `0x55D` byte 6 (`CR_Bms_DisplaySoc`, 0.5% steps) and `0x56A` (`CR_Vcu_DistEmpty_km` 10-bit km + `CF_Bms_FstCha` DC).
- **Pack & regional plug configuration (`iap2/extra.conf`, optional):**
  - Auto-defaults to `77.4 kWh` + `Combo2:235000,Mennekes:10900` on E-GMP `Gen3`, and `49.0 kWh` + `Combo2:85000,Mennekes:10900` on Hyundai Inster `2D`, scaling `0xA101` parameter `26` (`charging_model_json`) proportionally to match `max_battery_charge_wh` (`23`).
  - Optional overrides: `ev_battery_kwh=53.0` (or `42.0`, `58.0`, `84.0`), `ev_plugs=Combo1:235000,J1772:10900` (North America CCS1), `ev=0` (disable).
- **iPhone setup:** After updating, if your iPhone was already paired before EV Routing had live charge, open **Apple Maps -> your profile picture -> Vehicles -> Connect to `<Car>`** (or forget & re-pair CarPlay once if iOS cached the old vehicle card).

## What the reference does (Android Gen5W / NEMESIS, Ultimate Wireless Projection)

- **CarPlay + Apple Maps** (`egmp-carplay-ev-routing`, GPL-3.0-or-later; vehicle identity from
  HMG-API's Wireless mod): the iPhone sees the car as an EV, Apple Maps → Vehicles can add it,
  and routing plans charging stops with battery % on arrival. Live battery %, range,
  consumption and charging data are sent every 10 s while Maps asks; the EV6 profile (77.4 kWh)
  supplies the charging/consumption dictionaries and the battery % curve. Setup: re-pair the
  phone, then add the car in Apple Maps. 77.4 kWh packs only.
- **Android Auto + Google Maps**: EV routing, battery preconditioning and EV logging
  (`egmp-aa-ev-feat`, permission; `egmp-aa-ev-hmg-api`, AGPL-3.0, for the energy model and
  charge learning). Preconditioning is AA-only; there is no Apple Maps signal for it yet
  (their feature table, 2026-12).

## Our path (Linux Gen5W_L, 260128)

1. **EV data** from the vehicle map (read-only first): SOC, remaining range, consumption,
   charging state/power, pack size; the dash % as the reference. Sources: `com.lge.car.micom`
   D-Bus + the OEM apps' DLT logs; OBD/opendbc for the powertrain/EV signals.
2. **iAP2 EV provider**: the vehicle identity + the 10 s EV-data subscription + the
   charging/consumption dictionaries + the battery % curve.
   - Wireless CarPlay: our `iap2bt` owns the BT iAP2 session — the natural injection point.
   - Wired CarPlay: the stock `iAP2Service` path (relevant for units with no Wi-Fi).
3. **Test**: re-pair the iPhone, add the car in Apple Maps → Vehicles, route with a charging
   stop, and compare the reported battery % with the dash over several drives.
4. **Pack profiles**: 77.4 kWh first (the reference profile); other packs need their own
   capacity/curve. The IONIQ 6 and EV6 share the E-GMP platform but not necessarily the numbers.

## Preconditioning

Not automatic from CarPlay (no Apple Maps signal; confirmed by the reference project). The
car-side preconditioning is a separate feature: the EV6 status work confirmed the
`/dev/ttyS1` + battery-conditioning page path; the `gen5w-preconditioning` reference documents
the command. It belongs with the vehicle-map write path (OEM-identical frames, allowlist),
not with the CarPlay bridge.

## Licence boundaries

- `egmp-carplay-ev-routing`: GPL-3.0-or-later → adaptable with attribution (NOTICE), compatible
  with this repo.
- HMG-API identity/`iap2.json`, `egmp-aa-ev-hmg-api` (AGPL-3.0), NEMESIS packages: **do not
  copy**. Implement the iAP2 EV messages independently from the documented protocol and the
  public iAP2/CarPlay behaviour; treat the AGPL sources as behavioural references only.
- UWP itself: GPL-3.0, with AGPL-3.0 parts (see its `NOTICE.md`); the EV energy-model files are
  AGPL. Its `src/carplay-ar` and the Java app layer do not apply to our Linux unit anyway.

## No-Wi-Fi units

The EV routing is an iAP2/app feature; it does not need the head unit's AP. On a unit without a
Wi-Fi radio (the EV6 case) the feature is still meaningful **over wired CarPlay**, provided the
identity/EV messages can be injected into the stock wired iAP2 path. This differs from the
Android CarPlay-app patch in the reference; verification is needed before claiming support.

## Priority

After the wireless audio stutter and the vehicle-map read-only inventory. The vehicle map is
the shared unlock: it also feeds CarPlay Ultra/LIVI climate/radio and cluster metadata.
