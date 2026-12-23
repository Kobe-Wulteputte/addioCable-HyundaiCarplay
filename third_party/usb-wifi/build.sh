#!/bin/sh
# Run in a disposable Ubuntu 22.04 build container, with the sources mounted in /input.
set -eu
cd /tmp
echo 'bbcee06be527730439f9db48f64fa626a5bde3aae69284958191972087adf309  /input/linux-4.1.27.tar.xz' | sha256sum -c -
echo 'cffc015ecf064fa3f71c9d206597671eaf3d2f6b6a8911f78eacea4ea476128b  /input/88x2bu.tar.gz' | sha256sum -c -
echo '9407fa02932dd74eadfbff35a4262182b86e0bfc7dd4ad8e7d691f2d5982cd04  /input/8851bu.tar.gz' | sha256sum -c -
echo 'c97877fd86c051276e67ddbb4deee42fc59e7fe99d87a0f20e6aff53da210f38  /input/8821au.tar.gz' | sha256sum -c -
tar xf /input/linux-4.1.27.tar.xz
cd linux-4.1.27
export ARCH=x86_64 CROSS_COMPILE=x86_64-linux-gnu-
kbuild() { make -s CC="x86_64-linux-gnu-gcc -fno-pie" "$@"; }
export KCFLAGS="-fno-pie -fcommon -Wno-pointer-sign -Wno-attributes -Wno-address-of-packed-member"
export HOSTCFLAGS="-O2 -fcommon"
# Match 4.1.27-abl struct module (504 bytes, init at 304 and exit at 488).
sed -i '/^[[:space:]]*int (\*init)(void);/i\    unsigned long ev6_lab_reserved;' include/linux/module.h
cp /recipe/upstream.config .config
kbuild olddefconfig
kbuild -j4 modules_prepare
# cfg80211 and USB core come from the head unit. Exclude host symbol tables.
kbuild -j4 net/mac80211/ drivers/net/wireless/rt2x00/
# Run modpost after mac80211 symbols exist, even with parallel compilation.
kbuild lib/crc-ccitt.ko
kbuild -j4 M=net/mac80211 modules
kbuild -j4 M=drivers/net/wireless/rt2x00 modules
for ko in net/mac80211/mac80211.ko drivers/net/wireless/rt2x00/*.ko lib/crc-ccitt.ko; do
    cp "$ko" "/out/$(basename "$ko" .ko).raw.ko"
done

for name in 8821au 88x2bu 8851bu; do
    srcdir=/tmp/$name
    mkdir "$srcdir"
    tar xf "/input/$name.tar.gz" --strip-components=1 -C "$srcdir"
    case $name in
        8851bu)
            # Match the reference build timestamp in core/rtw_debug.c.
            export SOURCE_DATE_EPOCH=1797529524
            option=CONFIG_RTL8851BU=m ;;
        8821au)
            option=CONFIG_RTL8821AU=m
            # 4.1 has strlcpy. This bounded name copy ignores the return value.
            file="$srcdir/os_dep/linux/os_intfs.c"
            grep -Fq 'strscpy(adapter->old_ifname, dev->name, IFNAMSIZ);' "$file"
            sed -i 's/strscpy(adapter->old_ifname/strlcpy(adapter->old_ifname/' "$file" ;;
        88x2bu) option=CONFIG_RTL8822BU=m ;;
    esac
    kbuild -j4 M="$srcdir" TopDIR="$srcdir" "$option" CONFIG_PLATFORM_I386_PC=y CONFIG_PLATFORM_AUTODETECT=n \
        CONFIG_PLATFORM_ARM64_JETSON=n CONFIG_MP_INCLUDED=n CONFIG_WIFI_MONITOR=n CONFIG_POWER_SAVE=n \
        CONFIG_PROC_DEBUG=n CONFIG_RTW_DEBUG=n CONFIG_AP_MODE=y modules
    # The older loader needs COMMON symbols allocated in .bss.
    x86_64-linux-gnu-ld -r -d "$srcdir/$name.ko" -o "/out/$name.raw.ko"
done
