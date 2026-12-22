# EV6 standalone wireless Android Auto

The stock 260128 EV6 runs `vbtd-63` as its active Bluetooth daemon. The USB
driver binds `wlan0` on the car. As of 2026-12-22 the tested `vbtd-51`
receive-tap patch has been **ported to `vbtd-63`** so the EV6 no longer needs
an external NDG provider for a Bluetooth data path. The port is build- and
emulation-verified but **not yet car-verified** (see status below).

## vbtd-63 patch port (2026-12-22)

- [x] Extract `vbtd-51` / `vbtd-63` from the 260128 rootfs; hashes match the
  pinned values (`55e21d07…` / `c56b68fd…`).
- [x] Resolve every patch point for `vbtd-63` from its own dynamic symbol
  table and confirm by disassembly (`VBTSppReceivedDataCfm` 0x491C90 / 853 B,
  `BrcmSpp_uipc_cback` 0x7884F0, `BrcmSppRxOpenEvt` call site 0x7844FE, the
  UIPC/SPP symbols and the two PLT stubs). All `vbtd-51` values cross-checked.
- [x] Add the `vbtd-63` profile to `mkpatch_mac.py`, generate the tracked blob
  `build/iap2-bridge/vbtd_patch_vbtd63.inc`, and wire it through
  `make_bundle.sh`, `gen_iap2_bridge.py` and `templates/iap2_bridge.sh.in`
  (`select_vbtd_profile`, `patch_vbtd`, `unbind_vbtd`, `vbtd_pid`).
- [x] `preflight.sh` now accepts a standalone `vbtd-63` unit (no NDG) and
  routes it to the patch path; it still prefers an already-running NDG
  provider when one is present.
- [x] Patched binary verified: control flow lands in the cave and returns to
  `BrcmSpp_uipc_cback+6`; `open_kick` calls the real `UIPC_Open_Client` and
  returns; stock vs patched start up identically under amd64 emulation.
- [ ] **Car test still required.** The tapped code only runs during a live
  phone SPP session, which emulation cannot drive. On the parked EV6 verify:
  cold start, wireless Android Auto UI with phone USB disconnected, audio,
  reconnect and clean teardown. Record results without phone identifiers,
  credentials or firmware files.

## Remaining work (NDG path and general)

- [ ] Check the two samples in `EV6-PROFILE.log` from the read-only stick.
  Look for a stable daemon, a system-bus ProfileManager1, one powered
  adapter and an unclaimed Android Auto UUID. Unknowns need investigation.
  A missing idle receiver listener alone does not disprove support.
- [ ] Verify the receiver independently with real Android Auto negotiation.
  The bench wrapper expects an existing addioCable USB AP, DHCP worker,
  receiver readiness file and listening socket. It does not create them.
  Build a temporary integrated launcher only once this path is confirmed.
  Ensure cleanup on timeout, unplug and cancellation restores stock behavior.
- [ ] In one parked session, verify cold start, wireless Android Auto UI
  with phone USB disconnected, audio, reconnect and clean teardown.
  Record results without phone identifiers, credentials or firmware files.
- [ ] The `vbtd-63` patch path is now reachable from the standard installer,
  gated to the verified stock hash. Until the car test above passes, treat an
  EV6 install as experimental. Recheck stock boots with no dongle, unsupported
  and multiple dongles, native Wi-Fi and both supported `vbtd-51` profiles, and
  that teardown restores `/tmp/vbtd -> /app/bin/vbtd-63` on the EV6. Validate
  CarPlay separately. The BlueZ experiment only covers Android Auto.
- [ ] Submit the USB Wi-Fi changes separately from experimental Bluetooth
  changes for upstream review. Include test results, driver source and
  license information. No upstream PR has been opened.

See [USB Wi-Fi testing and bench prerequisites](docs/USB-WIFI.md).
