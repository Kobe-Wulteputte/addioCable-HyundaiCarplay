#!/bin/sh
# Download unmodified upstream sources for rebuilding or distributing the USB Wi-Fi modules.
set -eu
mkdir -p "$1"
cd "$1"
curl -fLsS --retry 3 https://codeload.github.com/morrownr/88x2bu-20210702/tar.gz/418d71cc00cd18b4a671f8c49ecce9b19cbfd3c9 -o 88x2bu.tar.gz
curl -fLsS --retry 3 https://cdn.kernel.org/pub/linux/kernel/v4.x/linux-4.1.27.tar.xz -o linux-4.1.27.tar.xz
echo 'cffc015ecf064fa3f71c9d206597671eaf3d2f6b6a8911f78eacea4ea476128b  88x2bu.tar.gz' | sha256sum -c -
echo 'bbcee06be527730439f9db48f64fa626a5bde3aae69284958191972087adf309  linux-4.1.27.tar.xz' | sha256sum -c -
curl -fLsS --retry 3 https://codeload.github.com/morrownr/8821au-20210708/tar.gz/1a819991f5b75e64dfcf922b96a6681f367cbba0 -o 8821au.tar.gz
curl -fLsS --retry 3 https://codeload.github.com/miftahfaridhh/rtl8851bu/tar.gz/de6d926fecd74a49a772eac90bb737e87af8e917 -o 8851bu.tar.gz
echo 'c97877fd86c051276e67ddbb4deee42fc59e7fe99d87a0f20e6aff53da210f38  8821au.tar.gz' | sha256sum -c -
echo '9407fa02932dd74eadfbff35a4262182b86e0bfc7dd4ad8e7d691f2d5982cd04  8851bu.tar.gz' | sha256sum -c -
# Unmodified RT5572 firmware, redistributed under the Ralink firmware terms.
curl -fLsS --retry 3 https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/rt2870.bin?h=20250613 -o rt2870.bin
echo '251b8918391eac6415d60dca239e415aad0177e885376f2a17782e64fcbbe317  rt2870.bin' | sha256sum -c -
