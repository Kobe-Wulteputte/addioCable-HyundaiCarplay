# EV6 standalone wireless Android Auto

The stock 260128 EV6 with active `vbtd-63` is **not ready for installation**.
The USB driver bound to `wlan0` on the car. That result does not establish
a Bluetooth data path or an Android Auto projection session.

## Remaining work

- [ ] Check the two samples in `EV6-PROFILE.log` from the read-only stick.
  Look for a stable daemon, a system-bus ProfileManager1, one powered
  adapter and an unclaimed Android Auto UUID. Unknowns need investigation.
  A missing idle receiver listener alone does not disprove support.
- [ ] Confirm an authenticated phone can hand off a Bluetooth stream on
  real hardware. The VM uses a simulated profile manager. If the standard
  service is absent, a standalone vendor-supported bidirectional transport
  for `vbtd-63` remains unresolved. The existing external NDG provider
  does not meet the standalone requirement. No vendor binary patch or
  runtime injection is included in the new transport.
- [ ] Verify the receiver independently with real Android Auto negotiation.
  The bench wrapper expects an existing addioCable USB AP, DHCP worker,
  receiver readiness file and listening socket. It does not create them.
  Build a temporary integrated launcher only once this path is confirmed.
  Ensure cleanup on timeout, unplug and cancellation restores stock behavior.
- [ ] In one parked session, verify cold start, wireless Android Auto UI
  with phone USB disconnected, audio, reconnect and clean teardown.
  Record results without phone identifiers, credentials or firmware files.
- [ ] Keep standalone activation out of release installers until validated.
  Recheck stock boots with no dongle, unsupported and multiple dongles,
  native Wi-Fi and both supported `vbtd-51` profiles. Validate CarPlay
  separately. The BlueZ experiment only covers Android Auto.
- [ ] Submit the USB Wi-Fi changes separately from experimental Bluetooth
  changes for upstream review. Include test results, driver source and
  license information. No upstream PR has been opened.

See [USB Wi-Fi testing and bench prerequisites](docs/USB-WIFI.md).
