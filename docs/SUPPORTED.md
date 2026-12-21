# Supported units

This release targets rooted **Linux-based Gen5W_L** head units on the **260128** and **260820**
builds from a single universal bundle. The fail-closed preflight enforces the exact stock hashes for
that firmware pair and a Broadcom Wi-Fi radio (PCIe `0x14e4` or SDIO `0x02d0`); anything else is
refused and nothing is changed.

| Vehicle / Unit | FW | Wi-Fi | Cluster TBT | Status |
|---|---|---|---|---|
| **Hyundai IONIQ 6** | `260128` / `260820` | Broadcom (`bcmdhd`) | `3gen` (`0x4CC`/`0x4E8`/`0x6E7`) | **Verified** (`260128`), **Supported** (`260820`) |
| **Hyundai Inster** (EU) | `260128` / `260820` | Broadcom PCIe (`14e4:43ef`) | `2D` (`0x115`/`0x123`/`0x1E7`/`0x49B`, auto-detected) | **Verified** (`260128`), **Supported** (`260820`) |
| **Hyundai IONIQ 5** | `260128` / `260820` | Broadcom (`bcmdhd`) | `3gen` (`0x4CC`/`0x4E8`/`0x6E7`) | **Potentially supported (untested)** |
| Other Gen5W_L with matching stock binaries | `260128` / `260820` | Broadcom PCIe/SDIO | auto (`3gen` default; `hud_profile=2d\|3gen` override) | Untested (allowed by preflight) |
| Any unit on another build | other | — | — | Refused: stock `vbtd`/framework differ; port per unit (`docs/REPRODUCE.md`) |
| Any Wi-Fi-less unit (e.g. some EV6 trims) | any | none | — | Refused: wireless CarPlay is impossible; wired CarPlay only |

Reference hashes (the preflight checks them as a consistent firmware pair):

| Firmware | `/app/bin/vbtd-51` (stock) | `/app/lib/libCarPlayAppFramework.so` (stock) | Patched `vbtd-51` (built on unit) |
|---|---|---|---|
| `260128` | `55e21d077082e97f56fb113a1d3b216c0f2e63aa02fc4cd754a6593bc6cec9e0` | `e3603e6b0744cf07724cc5cc79ea01ea3d9207d7eaf37c544c7ce26536ecd7a2` | `7be165556713dcd7529638a597fc735c0e28d00e1d689c388d4b8a397c8a91dc` |
| `260820` | `36276845dce4d3ff0e7236d30b6e011762f57a3333e22708b37ada248b630b16` | `ac95ce65edf575d278f8d89ba4b7d054da28b623d83ccc6c745d489288fd1793` | `20058e7f0c49842367907b760528464aaf7eb865ff65c893370c799b506a89d8` |

Note: `libCarPlayAppFramework.so` in `260128` and `260820` has byte-identical code, data, and ABI
(only the 20-byte `.note.gnu.build-id` and 4-byte `.gnu_debuglink` CRC differ), so one compiled
`libcpaac.so` serves both builds, while `iap2_bridge.sh` embeds both `vbtd-51` patch profiles and
selects the matching one at runtime.

The Android-based Gen5W/NEMESIS path is out of scope for this installer.

## Projection modes

- **Wireless Apple CarPlay (`carplay`):** car-verified on Hyundai IONIQ 6 and Hyundai Inster (`260128` / `260820`).
- **Wireless Android Auto (`aa`) & Dual-Mode (`both`):** host-tested and live Gen5W_L QEMU VM verified; ready for physical car testing.
