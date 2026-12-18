#!/bin/sh
# Show or set the on-dongle LED triggers for every Morse (HaLow) radio.
#
# Needs the driver loaded with:  options morse enable_hw_leds=1 enable_ps=0
# (2.2.3 only registers the chip LEDs when power save is compiled/configured off.)
#
# Vantron VT-USB-AH-8108 LEDs, driver names (kernel adds _1, _2 ... on the
# 2nd, 3rd ... dongle):
#   morse_led0  GPIO4  not fitted on the Vantron board (left alone)
#   morse_led1  GPIO5  "HaLow" LED          driver default: <phy>tpt
#   morse_led2  GPIO6  power LED            driver default: default-on
#
# Usage:
#   mmhl-leds.sh status          list each radio's LEDs and current trigger
#   mmhl-leds.sh apply           HaLow LED (led1): STA = assoc (on while
#                                associated), AP = tpt (blinks faster with
#                                traffic); power LED (led2) = default-on
#   mmhl-leds.sh set <iface> <led0|led1|led2> <trigger>
#                                e.g. set hl0 led0 none   (none, default-on,
#                                <phy>tx, <phy>rx, <phy>assoc, <phy>radio, <phy>tpt)
set -eu

radios() {
	for n in /sys/class/net/*; do
		[ -e "$n/device/driver" ] || continue
		case "$(basename "$(readlink -f "$n/device/driver")")" in
		morse*) basename "$n" ;;
		esac
	done
}

phy_of() { basename "$(readlink -f "/sys/class/net/$1/phy80211")"; }

# leds_of <iface>: prints "<slot> <sysfs led dir>" for LEDs on that dongle
leds_of() {
	dev=$(readlink -f "/sys/class/net/$1/device")
	for l in /sys/class/leds/morse_led*; do
		[ -e "$l" ] || continue
		[ "$(readlink -f "$l/device")" = "$dev" ] || continue
		name=$(basename "$l")
		slot=$(echo "$name" | sed -n 's/^morse_\(led[0-9]\).*/\1/p')
		echo "$slot $l"
	done
}

cur_trigger() { sed -n 's/.*\[\([^]]*\)\].*/\1/p' "$1/trigger"; }

iftype() { iw dev "$1" info 2>/dev/null | awk '$1=="type"{print $2}'; }

cmd=${1:-status}
case "$cmd" in
status)
	found=0
	for i in $(radios); do
		found=1
		echo "$i ($(phy_of "$i"), $(iftype "$i"), $(basename "$(readlink -f "/sys/class/net/$i/device")"))"
		leds_of "$i" | while read -r slot l; do
			echo "  $slot $(basename "$l"): trigger=$(cur_trigger "$l") brightness=$(cat "$l/brightness")"
		done
	done
	[ $found = 1 ] || echo "no morse radios found"
	ls /sys/class/leds/ | grep -q '^morse_led' ||
		echo "no morse LEDs registered: load with enable_hw_leds=1 enable_ps=0" >&2
	;;
apply)
	for i in $(radios); do
		p=$(phy_of "$i")
		t1=${p}tpt
		[ "$(iftype "$i")" = managed ] && t1=${p}assoc
		leds_of "$i" | while read -r slot l; do
			case $slot in
			led1) t=$t1 ;;
			led2) t=default-on ;;
			*) continue ;;
			esac
			echo "$t" > "$l/trigger" && echo "$i $slot -> $t"
		done
	done
	;;
set)
	[ $# -eq 4 ] || { echo "usage: $0 set <iface> <led0|led1|led2> <trigger>" >&2; exit 2; }
	l=$(leds_of "$2" | awk -v s="$3" '$1==s{print $2}')
	[ -n "$l" ] || { echo "no $3 on $2" >&2; exit 1; }
	echo "$4" > "$l/trigger"
	echo "$2 $3 -> $(cur_trigger "$l")"
	;;
*) sed -n '2,23p' "$0"; exit 2 ;;
esac
