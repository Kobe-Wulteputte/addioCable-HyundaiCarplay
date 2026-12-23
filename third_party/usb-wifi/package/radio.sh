# Sourced by usb-wifi.sh: selects exactly one supported USB Wi-Fi adapter and
# checks that it, and nothing else, is bound to wlan0.

# Require the actual wlan0 USB interface and its parent. A loaded module alone
# says nothing about which radio, if any, is behind wlan0.
bound_radio() {
    dev=$(readlink -f "$1/class/net/wlan0/device") || return 1
    test -d "$1/class/net/wlan0/phy80211" || return 1
    test "$(cat "$dev/../idVendor"):$(cat "$dev/../idProduct")" = "$2" || return 1
    test "$(readlink -f "$dev/driver")" = "$1/bus/usb/drivers/$3" || return 1
    case "$3" in
        rtl*bu) test "$(cat "$dev/bInterfaceClass")/$(cat "$dev/bInterfaceSubClass")/$(cat "$dev/bInterfaceProtocol")" = ff/ff/ff || return 1 ;;
    esac
}

# Return exactly one known radio. Never use a USB name, serial, or descriptor
# as a filename, module parameter, or status string.
select_radio() {
    _uw_id=none _uw_module= _uw_driver=
    [ -s "$2" ] || return 1
    for _dev in "$1"/bus/usb/devices/*; do
        [ -r "$_dev/idVendor" ] && [ -r "$_dev/idProduct" ] || continue
        read -r _v < "$_dev/idVendor" && read -r _p < "$_dev/idProduct" || continue
        while read -r _id _module _driver; do
            [ "$_id" = "$_v:$_p" ] || continue
            case "$_module:$_driver" in
                8821au:rtl8821au|88x2bu:rtl88x2bu|8851bu:rtl8851bu|rt2800usb:rt2800usb) ;;
                *) return 1 ;;
            esac
            if [ "$_uw_id" != none ]; then
                _uw_id=multiple _uw_module= _uw_driver=
                return 2
            fi
            _uw_id=$_id _uw_module=$_module _uw_driver=$_driver
            break
        done < "$2"
    done
    [ "$_uw_id" != none ]
}
