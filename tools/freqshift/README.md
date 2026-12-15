# Wider tuning range (850-950 MHz) for lab tests

The MM8108 / MF15457 is specified for 850-950 MHz, but the stock driver only
offers the channel plan of one country (US: 902-928 MHz). This folder and driver
patch `patches/morse_driver/0003-s1g-freq-shift-lab.patch` let a dongle run
anywhere in 850-950 MHz **for conducted or shielded lab tests**.

## Legal limits (read first)

In Thailand only **920-925 MHz** is open to this kind of radio without a licence
(up to 500 mW EIRP). 880-915 and 925-960 MHz are mobile-network bands. Any
other frequency must stay off the air: connect the two dongles with coax and
attenuators, or put them in a shielded box, or get an NBTC experimental licence.
While shifted the radio runs at full module power (about 24.75 dBm) on every
frequency; set `s1g_shift_max_dbm` to add a ceiling if you want one.

## Step 1: does the firmware accept the frequency? (no patch needed)

On a Pi with one idle dongle (no hostapd or wpa_supplicant on it; antenna port
terminated or attenuated):

    sudo tools/freqshift/probe-fw-range.sh wlan1 840000 960000 1000 1 > probe-1m.csv
    sudo tools/freqshift/probe-fw-range.sh wlan1 840000 960000 2000 8 > probe-8m.csv

`accepted` means the firmware took the frequency and reads it back. `invalid` or
`changed` means firmware 2.2.3 refuses or moves it, and the patch cannot get past
that. Setting a channel does not transmit by itself.

### Probe result (2026-12-14, pi-2, firmware 2.2.3, US BCF)

- 1 MHz: 840-950 MHz accepted at every 1 MHz step; 951-960 MHz refused (0x7ff3).
- 8 MHz: 840-950 accepted except centres 906 and 930 MHz (error 0x8000); above 950 refused.
- Off-plan frequencies log "power could not be set" via morse_cli: that is the
  driver failing to find the absolute frequency in its channel table, not the
  firmware. With patch 0003 the driver sees normal US channels, so this does not
  apply. Real output power off 902-928 MHz is still unmeasured.

### Cabled results (2026-12-14, pi-2, 1-1.1 <-> 1-1.2, patch 0003)

- Full power (22 dBm at 4/8 MHz, 24 dBm at 1 MHz, the module limits): one point per
  window and width linked except 8 MHz at 936 MHz. 8 MHz ~15/15 Mbps, 4 MHz ~7.6/6.5,
  1 MHz ~1.4/1.6 Mbps, flat from 864 to 940 MHz.
- 10 dBm sweep, every US channel x 4 shifts (192 points, 850.5-947.5 MHz, 1/2/4/8 MHz):
  all 192 associated, 188 passed traffic. Only 8 MHz at 936 MHz fails in both runs.
  Throughput flat across the band; RSSI ~6 dB lower at 947 than at 851 MHz
  (no BCF calibration off-band). The BCF "disabled" edge channels still associated
  (firmware returns 0x8000 on set_channel, then retunes via the mac80211 path).
- Isolation was only ~20-30 dB, not the 50 dB of pads: check pads/leakage before
  relying on a cabled setup.

## Step 2: run a link on shifted channels (patch 0003)

The driver, mac80211 and hostapd keep using normal US channels. Only the RF
frequency moves: RF = US channel + shift. **Both ends of a link need the same
shift.** In `/etc/modprobe.d/morse.conf`:

    # every dongle on this Pi
    options morse s1g_freq_shift=-52000
    # or per dongle (MAC=kHz), bare number = default for the rest
    options morse s1g_freq_shift=0c:bf:74:00:00:01=-52000,0c:bf:74:00:00:02=22000

Windows that cover the chip range with the US plan (902-928 MHz logical):

| Shift (kHz) | RF range (MHz) | Note |
|---|---|---|
| -52000 | 850-876 | bottom of chip spec |
| -26000 | 876-902 | |
| 0 | 902-928 | stock (no patch effect) |
| +20000 | 922-948 | top of chip spec (+22 MHz would put the 8 MHz ch 12 on 930, which firmware 2.2.3 refuses) |

The driver logs `s1g_freq_shift: RF = channel ... kHz` (kernel warning, not
subject to debug_mask) per dongle when a shift is
active. Monitor mode (radiotap) shows the real RF frequency.

## Step 3: cabled test

1. Two dongles, SMA coax between them with 60 dB or more of fixed attenuation
   (for example 2 x 30 dB). At full power (~25 dBm) the first attenuator must
   be rated for at least 1 W. Never connect two dongles directly.
2. Same `s1g_freq_shift` on both ends, reboot or reload the driver.
3. Bring the link up as usual (US channel in hostapd), run iperf3 for 60 s.
4. Confirm the real RF frequency with an SDR (an RTL-SDR covers 850-950 MHz) on
   a coupler or behind another attenuator.
5. Repeat for each window. Expect lower throughput and wrong power readings
   away from 902-928 MHz: the BCF has no calibration there.

### Scripts for step 3

    # on the test Pi, keeps a backup of the current morse.ko
    sudo tools/freqshift/pi-driver-0003.sh install patches/morse_driver/0003-s1g-freq-shift-lab.patch
    sudo tools/freqshift/cabled-link-test.sh 1-1.1 1-1.2      # cabled pair only, full power
    sudo TXPOWER=10 BASE_S=15 CHECK_S=0 PLANS="8:12 8:28 ..." tools/freqshift/cabled-link-test.sh 1-1.1 1-1.2
    sudo tools/freqshift/pi-driver-0003.sh restore            # back to the exact previous build

## How the patch works

Only the driver-firmware boundary changes: SET_CHANNEL and the hw-scan channel
list get +shift; RX status, channel survey, current channel and the disabled
channel list from the firmware get -shift. `morse_cli channel -c` and hostapd's vendor
set-channel take logical frequencies too (so with the patch loaded and a shift
set, morse_cli -c 920500 tunes 920.5 + shift). Default (parameter empty) is unchanged behaviour.
