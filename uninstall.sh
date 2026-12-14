#!/usr/bin/env bash
# uninstall.sh - arm a USB stick to completely uninstall addioCable from the head unit.
# usage: ./uninstall.sh [/Volumes/<STICK>]
# Without an argument, auto-detects a mounted USB stick that has payload.sh or iap2/ and asks first.
set -euo pipefail

D=$(cd "$(dirname "$0")" && pwd)

if [ $# -ge 1 ]; then
	exec "$D/install.sh" --uninstall "$1"
fi

CANDIDATES=()
for root in /Volumes /media/"${USER:-}" /run/media/"${USER:-}" /mnt; do
	[ -d "$root" ] || continue
	for v in "$root"/*; do
		[ -d "$v" ] && [ -w "$v" ] || continue
		case "$(basename "$v")" in
			"Macintosh HD"*|"Preboot"|"Recovery"|"Update"|"VM"|"Data") continue ;;
		esac
		if [ -f "$v/payload.sh" ] || [ -d "$v/iap2" ] || [ -f "$v/sinon-busybox" ] || [ -f "$v/busybox" ]; then
			CANDIDATES+=("$v")
		fi
	done
done

if [ "${#CANDIDATES[@]}" -eq 0 ]; then
	echo "usage: $0 /Volumes/<STICK>"
	echo "(no mounted CarPlay/jailbreak USB stick auto-detected)"
	echo
	echo "Tip: you do not even need a script — on any computer (Windows, Mac, Linux),"
	echo "create an empty file named 'uninstall' or 'uninstall.txt' at the root of your"
	echo "CarPlay USB stick and plug it into the car."
	exit 1
elif [ "${#CANDIDATES[@]}" -gt 1 ]; then
	echo "Multiple USB volumes found; pass the one you want explicitly:"
	for c in "${CANDIDATES[@]}"; do echo "  $0 \"$c\""; done
	exit 1
fi

STICK="${CANDIDATES[0]}"
printf 'Arm full addioCable uninstall on "%s"? [y/N] ' "$STICK"
read -r ans
case "$ans" in
	[yY]|[yY][eE][sS]) exec "$D/install.sh" --uninstall "$STICK" ;;
	*) echo "cancelled."; exit 1 ;;
esac
