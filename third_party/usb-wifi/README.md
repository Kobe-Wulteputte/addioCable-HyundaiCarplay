# Gen5W USB Wi-Fi modules

addioCable builds x86-64 modules for Linux `4.1.27-abl` from these sources.
The [manifest](package/etc/SHA256SUMS) pins every
module, the USB profile table and the RT5572 firmware. The builder checks
the entire set. The loader verifies the table and selected files before
inserting any module.

| Module | Source |
|---|---|
| 8821au | [morrownr 8821au-20210708](https://github.com/morrownr/8821au-20210708/tree/1a819991f5b75e64dfcf922b96a6681f367cbba0) |
| 88x2bu | [morrownr 88x2bu-20210702](https://github.com/morrownr/88x2bu-20210702/tree/418d71cc00cd18b4a671f8c49ecce9b19cbfd3c9) |
| 8851bu | [miftahfaridhh rtl8851bu](https://github.com/miftahfaridhh/rtl8851bu/tree/de6d926fecd74a49a772eac90bb737e87af8e917) |
| rt2800usb and support modules | [Linux 4.1.27](https://cdn.kernel.org/pub/linux/kernel/v4.x/linux-4.1.27.tar.xz) |

See the Realtek notices for [8821au](LICENSE.8821au), [88x2bu](LICENSE)
and [8851bu](LICENSE.8851bu) and the [GPL text](package/GPL-2.0.txt).
RT5572 additionally uses unmodified [rt2870.bin](https://gitlab.com/kernel-firmware/linux-firmware/-/blob/20250613/rt2870.bin)
under the [Ralink firmware terms](package/LICENCE.ralink-firmware.txt).

## Building

`scripts/build-usb-wifi-drivers.sh OUT` runs the whole recipe: `fetch.sh`
downloads the pinned archives (and `rt2870.bin`) into `OUT/input`, the
Dockerfile's Ubuntu 22.04 image runs `build.sh` with no network, `compat.py`
prepares each module, and every result is checked against
[`package/etc/SHA256SUMS`](package/etc/SHA256SUMS). Any difference fails the
build. The release workflow does the same and publishes the recipe with the
source archives as `usb-wifi-source.tar.gz`. To run the steps by hand:

```sh
mkdir -p out
sh fetch.sh out/input
docker build -t addiocable-usb-wifi - < Dockerfile
docker run --rm --network none \
  -v "$PWD/out/input:/input:ro" -v "$PWD:/recipe:ro" -v "$PWD/out:/out" \
  addiocable-usb-wifi sh /recipe/build.sh
for f in out/*.raw.ko; do
    python3 compat.py "$f" "${f%.raw.ko}.ko"
done
```

The reference build used Ubuntu 22.04, GCC 11.4.0 and GNU ld 2.38. The 8851bu
source embeds the build time, so the recipe fixes it to the original build.

`upstream.config` is the Linux 4.1.27 configuration used for EU 260128.
`build.sh` adjusts the kernel header for the observed module layout,
adapts one 8821au interface-name copy for Linux 4.1 and allocates COMMON
symbols. `compat.py` converts x86-64 PLT32 relocations to PC32 for the older
loader and checks the module layout. Only the final files belong on the stick.

`package/radio.sh` selects exactly one supported adapter from the profile
table and `package/_car_load.sh` verifies the manifest and inserts the modules
on the car. Both are GPL-3.0-or-later, like the rest of addioCable.
