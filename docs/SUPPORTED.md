# Supported Cars & Software Versions

## How to Check Your Car in 10 Seconds

On your car's infotainment screen, open:
**Settings -> General -> Version Info**

Check **Software Version**:
- Look for **`S5W_L`** (Linux Gen5W_L) ending in **`260128`**, **`260319`**, or **`260820`** (for example: `CE_E.EUR.S5W_L.001.001.260128`, `...260319`, or `...260820`).
- Your head unit also needs to be **rooted/jailbroken** (able to run `payload.sh` from a USB stick, e.g. `SINON` or `ERIS`).

> [!TIP]
> **Not sure?** It is completely safe to try — the USB installer checks your exact system files and Wi-Fi chip *before* touching anything. If your car isn't supported, it stops cleanly, explains why in `INSTALL.log`, and changes nothing.

---

## Compatibility Table

| Car | Software Version | Wireless CarPlay | Wireless Android Auto | Dashboard / HUD Directions | Status |
|---|---|:---:|:---:|:---:|---|
| **Hyundai IONIQ 6** | `260128` / `260820` | Verified | Working | Gen3 cluster + HUD (km & miles) | **Verified** |
| **Hyundai IONIQ 5 (`NE`, incl. EU MY21–MY22)** | `260128` / `260820` | Verified *(incl. CarPlay Ultra & Apple Maps EV routing)* | Verified | Gen3 cluster + Windscreen HUD (CarPlay & Android Auto, km & miles) | **Verified** |
| **Hyundai Inster (EU)** | `260128` / `260820` | Verified | Working | 2D cluster (auto-detected) | **Verified** |
| **Kia EV6 (Wi-Fi-equipped trims)** | `260128` / `260820` | Verified | Working | Gen3 cluster + HUD + Apple Maps EV Routing | **Verified** |
| **Hyundai i30 Sedan / i30 Sedan N / Elantra (`CN7_PE` / `CN7N_PE`)** | `260128` / `260820` | Verified | Verified | 2D cluster (auto-detected via `CANService` / `VBTConfig`) | **Verified** |
| **Hyundai Tucson (`NX4` ICE & HEV, EU)** | `260820` (`260128` supported) | Verified | Verified | Cluster TBT verified (CarPlay & Android Auto; IONIQ Tools verified on `NX4AS.S5BLC.ARU`) | **Verified** |
| **Kia Sportage (`NQ5`)** | `260319` (`260128` / `260820` also supported) | Pending road test | Pending road test | Auto-detected (`2d` vs `3gen` via `CANService`) | **Experimental** (`#180`, hashes & on-unit `vbtd` patcher verified; road-test pending) |
| **Other Linux Gen5W_L cars** with matching software & Wi-Fi chip | `260128` / `260319` / `260820` | Supported | Supported | Auto-detected (`2d` vs `3gen` via `CANService`) | Allowed by safety check |
| **Older or newer Gen5W_L builds** (not `260128` / `260319` / `260820`) | Other | — | — | — | **Blocked by safety check** *(update car firmware or port via `docs/REPRODUCE.md`)* |
| **[USB Wi-Fi fallback](USB-WIFI.md)** *(e.g. non-Wi-Fi Kia EV6)* | Matching pair (`260128`, `260319`, or `260820`) and active `vbtd-51` or `vbtd-63` | Car-verified (EV6, 260128, iPhone XS iOS 17) | Car-verified (EV6 260128 Archer T3U `88x2bu`; EV6 260820 Archer T2U `2357:011f` `8821au` `v1.2.90+` through a USB hub) | Early HUD filter skipped | **Experimental (EV6 260128 & 260820 `vbtd-63` car-verified)**. See [vbtd-63 receive-tap patch](USB-WIFI.md#vbtd-63-receive-tap-patch-ev6). |
| **Android-based Gen5W** or **ccNC** head units | Any | — | — | — | **Not supported** *(completely different OS/hardware)* |

---

## Technical Reference (For Developers)

One universal addioCable bundle covers `260128`, `260319`, and `260820`. The fail-closed preflight (`scripts/preflight.sh`) verifies a Broadcom Wi-Fi radio (PCIe `0x14e4` or SDIO `0x02d0`) or a compatible USB fallback and checks that stock `/app/bin/vbtd-51` and `/app/lib/libCarPlayAppFramework.so` match one consistent firmware pair:

| Firmware | `/app/bin/vbtd-51` (stock SHA-256) | `/app/lib/libCarPlayAppFramework.so` (stock SHA-256) | Patched `vbtd-51` (built on unit) |
|---|---|---|---|
| `260128` | `55e21d077082e97f56fb113a1d3b216c0f2e63aa02fc4cd754a6593bc6cec9e0` | `e3603e6b0744cf07724cc5cc79ea01ea3d9207d7eaf37c544c7ce26536ecd7a2` | `7be165556713dcd7529638a597fc735c0e28d00e1d689c388d4b8a397c8a91dc` |
| `260319` | `e3347501b573d90e533ee915268d9cbe0a00931d8063d082e427c2af3061a387` | `a19b62aea8cb6ca08a4dfd344856676e04910028713391492e4b5d0c3e4e513f` | `ce8b9a52654dcf3736c98fcb6a69903e0dfc7545b9210fe6fc5f6c9a2e9afd7c` |
| `260820` | `36276845dce4d3ff0e7236d30b6e011762f57a3333e22708b37ada248b630b16` | `ac95ce65edf575d278f8d89ba4b7d054da28b623d83ccc6c745d489288fd1793` | `20058e7f0c49842367907b760528464aaf7eb865ff65c893370c799b506a89d8` |

*Additional `260319` hashes (`#180`):* stock `/app/bin/vbtd-63` `056b3f1474d528c664dc433934112fd3113526801c1ac9f132ee82ef0565eff9` (verified dynamically via `iap2bt patch-vbtd --verify`), stock `/usr/lib/libdlt.so.2.17.0` `c761a3fdfb256554e39ae0e24d3374275d89747f6d17940dc7ad7a62c99d14da`.

*Technical note:* `libCarPlayAppFramework.so` across `260128`, `260319`, and `260820` is ABI-compatible, so a single compiled `libcpaac.so` serves all three builds while `iap2_bridge.sh` selects the matching `vbtd` patch profile at runtime (using on-unit `iap2bt patch-vbtd` for `260319` and `260820` `vbtd-63`).
