#!/usr/bin/env bash
# uninstall.sh - prepare a USB stick to completely uninstall addioCable and return to factory stock.
#
# Usage:
#   ./uninstall.sh                 (auto-detects your USB stick and asks before writing)
#   ./uninstall.sh /path/to/USB    (prepares a specific USB stick)
set -euo pipefail

D=$(cd "$(dirname "$0")" && pwd)

if [ $# -ge 1 ]; then
	case "$1" in
		-h|--help)
			echo "Usage: ./uninstall.sh [/path/to/USB]"
			echo ""
			echo "Prepares your USB stick to completely remove addioCable and reboot the car to factory stock."
			echo "No computer terminal? Just create an empty file named 'uninstall.txt' on your USB stick"
			echo "and plug it into the car."
			exit 0
			;;
	esac
	exec "$D/install.sh" --uninstall "$1"
fi

PRIORITY=()
OTHERS=()
for root in /Volumes /media/"${USER:-}" /run/media/"${USER:-}" /mnt; do
	[ -d "$root" ] || continue
	for v in "$root"/*; do
		[ -d "$v" ] && [ -w "$v" ] || continue
		case "$(basename "$v")" in
			"Macintosh HD"*|"Preboot"|"Recovery"|"Update"|"VM"|"Data"|"Time Machine"*|".timemachine"|"com.apple."*) continue ;;
		esac
		if [ -f "$v/payload.sh" ] || [ -d "$v/iap2" ] || [ -f "$v/sinon-busybox" ] || [ -f "$v/busybox" ]; then
			PRIORITY+=("$v")
		else
			OTHERS+=("$v")
		fi
	done
done

ALL=("${PRIORITY[@]+"${PRIORITY[@]}"}" "${OTHERS[@]+"${OTHERS[@]}"}")

if [ "${#ALL[@]}" -eq 0 ]; then
	echo "No USB stick was detected automatically."
	echo ""
	echo "Option 1: Plug in your USB stick and run ./uninstall.sh again"
	echo "          (or pass its path: ./uninstall.sh /Volumes/YOUR_USB_NAME)."
	echo ""
	echo "Option 2 (no script needed — works on Windows, Mac, Linux, or a phone):"
	echo "          Create an empty file named 'uninstall.txt' at the top level of"
	echo "          your addioCable USB stick and plug it into the car."
	exit 1
fi

STICK=""
if [ "${#PRIORITY[@]}" -eq 1 ] && [ "${#OTHERS[@]}" -eq 0 ]; then
	STICK="${PRIORITY[0]}"
	printf 'Prepare full addioCable uninstall on "%s"? [Y/n] ' "$STICK"
	read -r ans
	case "${ans:-y}" in
		[yY]|[yY][eE][sS]|"") exec "$D/install.sh" --uninstall "$STICK" ;;
		*) echo "Cancelled."; exit 1 ;;
	esac
fi

echo "Select the USB stick to arm for uninstall:"
i=1
for c in "${ALL[@]}"; do
	tag=""
	if [ -f "$c/payload.sh" ] || [ -d "$c/iap2" ] || [ -f "$c/sinon-busybox" ] || [ -f "$c/busybox" ]; then
		tag=" (detected addioCable/jailbreak stick)"
	fi
	echo "  $i) $c$tag"
	i=$((i + 1))
done
while :; do
	printf "Enter number [1-%d] (or q to quit): " "${#ALL[@]}"
	read -r sel
	case "$sel" in
		q|Q) echo "Cancelled."; exit 1 ;;
		''|*[!0-9]*) echo "Please enter a number between 1 and ${#ALL[@]}." ;;
		*)
			if [ "$sel" -ge 1 ] && [ "$sel" -le "${#ALL[@]}" ]; then
				exec "$D/install.sh" --uninstall "${ALL[$((sel - 1))]}"
			fi
			echo "Please enter a number between 1 and ${#ALL[@]}."
			;;
	esac
done
