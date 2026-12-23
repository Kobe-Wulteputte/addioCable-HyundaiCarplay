# EV routing over CarPlay (Apple Maps) & Android Auto (Google Maps)

**Status: Implemented in `iap2bt` (`src/ev.rs`, `src/conf.rs`, `src/main.rs`) and `libcpaac.so` (`vendor/aawireless.c`) — CarPlay Apple Maps EV Routing car-verified on EU Hyundai IONIQ 6 (`v1.1.1`/`v1.1.2`, 2026-12-21, confirmed by `@Kelyaenn`) & Kia EV6 (`#15`, `@sjepper`); Android Auto Google Maps EV Routing implemented clean-room via GAL `SensorSource` (`Sensor 6 / 23 / 25`) for both Wireless and Wired Android Auto.**

- **Live SocketCAN telemetry (`can0` + `can1`, zero eMMC flash wear):** `iap2bt` opens a non-blocking `AF_CAN` `CAN_RAW` socket (`ev_can_iface=any`, `can_ifindex=0`, `CAN_RAW_FD_FRAMES` + OEM-matching `CAN_RAW_FILTER` masks `0x1FFF_FFFF` / `0x0000_07FF`, `off` to disable) and calls `com.lge.car.micom /Can SetGreenCarInitialRequest([1])` on bind for an immediate parked snapshot:
  - **29-bit CAN-FD sub-frames & `Gen3` 11-bit (`IONIQ 6`, `IONIQ 5`, `EV6`, `EV9`, `GV60`, `Inster` CAN-FD):** `0x0BC2_FA02` / `0x2FC` byte 7 (`xEV_SocDis`, 0.5% steps), `0x0C83_2001` (5 Hz `can1` `BMS_01_200MS` byte 7 0.5% immediate SoC fallback + `data[4] & 0x04` continuous charging/unplug state), `0x0EC3_B501` (5 Hz `can1` `OBC_01_200MS` `data[3] & 0x20` continuous AC charging/unplug state), `0x0EC3_B502` (`OBC_AcPwrDis` `0.1 kW` AC charging power), `0x0AC2_B502` / `0x2B7` bits `0..10` (`VCU_DteBaseVal`, 11-bit DTE), `0x0882_2501` / `0x226` (`CLU_DTEVal` 10-bit fallback + `CLU_TripUnitSta` auto km/miles), `0x0AC2_B501` / `0x2B6` (`VCU_LowSocAlertSta`), `0x0C83_2501` / `0x326` (`CHRG_ChrgSta` + `CHRG_StndChrgSta` AC), and `0x0942_5A02` / `0x25C` (`EV_FstChrgSta` DC `bits 5:4`).
  - **Classic `2D` 11-bit (`Hyundai Inster` / `Casper` fallback):** `0x55D` byte 6 (`CR_Bms_DisplaySoc`, 0.5% steps), `0x56A` (`CR_Vcu_DistEmpty_km` 10-bit km + `CF_Bms_FstCha` DC), and `0x5AE` (`CF_Bms_ChgSts` `data[1] bit 5`).
- **iAP2 wire-encoding layer (`EvChannel`):** Rewrites `0x1D01 IdentificationInformation` so multi-connector `[rep enum]` fields (`engine_types`, `supported_charging_connectors`) emit repeated 1-byte TLVs instead of a concatenated multi-byte list (preventing iOS `0x1D03` rejection of `VehicleInformationComponent`), enables `range_warning_electric` (`15`), withholds `0xA101` until a live/cached SoC exists (never sending a bogus `0%`), sorts all `0xA101` parameters strictly in ascending ID order (`3..30`), and re-sends `0xA101` every `10 s` while subscribed (`0xA100`..`0xA102`).
- **Pack & regional plug configuration (`iap2/extra.conf`, optional):**
  - Auto-defaults to `77.4 kWh` + `Combo2:235000,Mennekes:10900` on E-GMP `Gen3`, and `49.0 kWh` + `Combo2:85000,Mennekes:10900` on Hyundai Inster `2D`, scaling `0xA101` parameter `26` (`charging_model_json`) proportionally to match `max_battery_charge_wh` (`23`).
  - Optional overrides: `ev_battery_kwh=53.0` (or `42.0`, `58.0`, `84.0`), `ev_plugs=Combo1:235000,J1772:10900` (North America CCS1), `ev=0` (disable).
- **iPhone setup:** After updating, delete any stale/`(null)` vehicle card in **Apple Maps -> your profile picture -> Vehicles -> Remove Vehicle**, forget the car once in **iPhone Settings -> General -> CarPlay**, and re-pair so iOS caches the vehicle's EV identity and charging connectors; then open **Apple Maps -> profile picture -> Vehicles -> Connect**.
- **Android Auto (Google Maps) setup:** Works automatically over both Wireless (`:5288`) and Wired USB Android Auto (`libcpaac.so` advertises `FUEL_TYPE_ELECTRIC = 10`, regional `EVConnectorType` plugs, `FUEL_LEVEL (6)`, `VEHICLE_ENERGY_MODEL (23)`, and `RAW_VEHICLE_ENERGY_MODEL (25)` in `ServiceDiscoveryResponse` and streams live SI `VehicleEnergyModelData` + `FuelLevel` batches from `/run/iap2bt/aa_ev.bin`; opt-out via `/rw_data/om/iap2/no_aa_ev`). In Google Maps on Android Auto, make sure your vehicle powertrain is set to **Electric** with your compatible plugs enabled.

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
