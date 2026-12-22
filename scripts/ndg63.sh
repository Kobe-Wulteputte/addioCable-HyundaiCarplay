# NDG Gen5W_L 260128 Bluetooth profile. Do not select by file existence:
# the EV6 ships both vbtd binaries. Identity includes the process start time.
ndg63_identity() (
    root=${1:-}
    target=$root/app/bin/vbtd-63
    [ "$(readlink -f "$root/tmp/vbtd" 2>/dev/null)" = "$target" ] || exit 1
    set -- $(pidof vbtd-63 vbtd-51 vbtd 2>/dev/null | tr " " "\n" | sort -u)
    [ "$#" = 1 ] || exit 1
    case "$1" in ''|*[!0-9]*) exit 1 ;; esac
    proc=$root/proc/$1
    [ "$(readlink "$proc/exe" 2>/dev/null)" = "$target" ] || exit 1
    start=$(awk '{print $22}' "$proc/stat") || exit 1
    [ -n "$start" ] || exit 1
    echo "$1:$start"
)

ndg63_verify() (
    root=${1:-}
    before=$(ndg63_identity "$root") || exit 1
    sum=$(sha256sum "$root/proc/${before%:*}/exe") || exit 1
    [ "${sum%% *}" = c56b68fdd35b16b95688ab54a48ffb9f18034d925c057e86f8b9fe304f8b26b9 ] || exit 1
    [ "$(ndg63_identity "$root")" = "$before" ] || exit 1
    echo "$before"
)

# Consume only an already-running, Bluetooth-only NDG provider. An old log,
# a leftover FIFO or another projection worker is insufficient.
ndg63_ready() (
    id=$1 root=${2:-}
    [ -n "$id" ] && [ "$(ndg63_identity "$root")" = "$id" ] || exit 1
    dir=$root/run/ndg_aa
    [ -p "$dir/vbtd_cmd" ] && [ -f "$dir/vbtd.log" ] || exit 1
    for f in "$root/tmp/.ndg_aa76.pid" "$root/tmp/.ndg_carplay.pid" "$root/run/ndg_projection_ap"; do
        [ ! -e "$f" ] || exit 1
    done
    pid=${id%:*}
    found=0
    for fd in "$root/proc/$pid/fd/"*; do
        [ "$(readlink "$fd" 2>/dev/null)" = "$dir/vbtd_cmd" ] && { found=1; break; }
    done
    [ "$found" = 1 ] || exit 1
    OWNER="$pid" awk '
        /ndg_vbtd_bridge loaded into pid / { live=index($0, "pid " ENVIRON["OWNER"] " exe=/app/bin/vbtd-63 ") > 0; armed=0 }
        /arm: HOOKED|arm: already/ { armed=live }
        /disarm:|arm: REFUSED|landmarks FAILED/ { armed=0 }
        END { exit !armed }
    ' "$dir/vbtd.log"
)

# CarPlay uses the existing rx/tx FIFOs. NDG connects AA directly to the
# receiver's stream socket. Never replace another worker's socket.
ndg63_link(){
    [ "$WMODE" != carplay ] || return 0
    [ -S "$R/aa_spp.sock" ] || return 1
    ln -s "$R/aa_spp.sock" /run/ndg_aa/spp.sock || return 1
    : > "$R/ndg63-link"
}
ndg63_unlink(){
    if [ -f "$R/ndg63-link" ] && [ "$(readlink /run/ndg_aa/spp.sock)" = "$R/aa_spp.sock" ]; then
        rm -f /run/ndg_aa/spp.sock "$R/ndg63-link"
    fi
}
