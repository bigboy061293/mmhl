# Test plan: newly built MM8108 USB dongles

Checks a hand-soldered MM8108 dongle (the **DUT**) step by step, from "is it
shorted" to a 30-minute traffic soak, against **one known-good (golden)
dongle on the same Pi**. Each automated test prints PASS/FAIL with the reason
and saves its raw evidence, so a failing dongle points at what to rework.

Limits marked **[guess]** are starting values. The first dongles tested set
the real baseline: `report.py` compares every dongle with the batch median
(or with one you trust, `--ref nd01`), which matters more than the absolute
limits.

For running four links at once for hours (multi-dongle driver, lockups,
4 MHz join), see [soak4.md](soak4.md).

## Setup: one Pi, golden + DUT

```
            Raspberry Pi 4  ── powered USB hub
           /                         \
  golden dongle (fixed port)        DUT (fixed port)
  on a 2-3 m USB extension          antenna upright
  AP "dongle-test-<bw>M", 10.10.9.1       own network namespace, STA 10.10.9.2
           ~~~~~~~~~~~~ over the air, 2-3 m ~~~~~~~~~~~~
```

- The script runs the golden dongle as an AP and moves the DUT into its own
  Linux network namespace, so the Pi cannot shortcut traffic internally:
  every ping and iperf3 byte goes over the air between the two dongles.
- It retunes the golden AP for each bandwidth: 1 MHz ch 5 (904.5 MHz),
  2 MHz ch 10 (907), 4 MHz ch 24 (914), 8 MHz ch 44 (924). Ch 1 is not used
  because the US BCF disables it.
- **Separate the antennas by 2-3 m** with a USB extension cable on the golden
  dongle, and keep that geometry fixed (tape the positions). Side by side, the
  receivers saturate and every dongle looks the same, which hides weak RF
  joints.
- Use the **same hub port, antenna and cable** for every DUT.
- Use a **powered USB hub**: two dongles at full TX are close to the Pi 4's
  1.2 A USB budget.
- Needs on the Pi: `iperf3`, `iw`, `hostapd_s1g`, `wpa_supplicant_s1g`,
  `morse_cli` (all in the Mimohl image except iperf3: see
  `pi-image/two-pi-test-plan.md`, "Gap: iperf3"), and
  `options morse country=US bcf=bcf_mf15457.bin` in
  `/etc/modprobe.d/morse.conf` (the dongle OTP is blank).
- The driver must be this repo's build (`CONFIG_MORSE_USER_ACCESS` off,
  patches 0001 and 0002). Without 0002 the Pi freezes within seconds once
  both dongles carry traffic (dmesg: "yaps packet leak").

## How to run

From Windows Command Prompt, copy the scripts to the Pi (or `git pull` the
repo there):

```bat
scp -r tests\dongle pi@192.168.1.50:~/
ssh pi@192.168.1.50
```

Once, with **only the golden dongle** plugged in:

```bash
sudo ~/dongle/dongle-test.sh --set-golden     # remembers its USB port; label that port
```

For each new dongle (label = what is written on it), plug it into the DUT
port and run:

```bash
sudo ~/dongle/dongle-test.sh nd01                      # T1-T6, about 5 minutes
sudo ~/dongle/dongle-test.sh nd01 soak                 # T7, 30 minutes
sudo IDLE_MA=120 TX_MA=310 TEMP_C=48 NOTES="reworked U3" ~/dongle/dongle-test.sh nd01 soak
```

When the batch is done:

```bash
python3 ~/dongle/report.py                      # latest run of every dongle, median as reference
python3 ~/dongle/report.py --ref nd01 --csv batch.csv
```

Results: `~/dongle-results/<label>/<date-time>/` holds `verdict.txt`,
`result.env` (all numbers), `run.log`, and the raw evidence (dmesg, scans,
pings, iperf3 JSON, hostapd/wpa_supplicant logs). The exit code is 0 only if
every test passed. When the script ends (also on Ctrl-C) it stops the test
AP, returns the DUT to the normal namespace and restores any `mimohl-radio`
service it paused.

## Test cases

### Manual, before and around the scripts

| # | Test | How | Pass |
|---|---|---|---|
| T0a | Visual | Loupe/microscope: MM8108 (or module) pads, FEM, USB connector, crystal, RF path to the antenna connector. Look for bridges, tombstoned passives, cold joints, flux under the RF parts. | No bridges or lifted pins; RF path clean |
| T0b | Shorts, unpowered | Multimeter on the USB plug: VBUS to GND, then (if you have test points) 3V3/1V8 to GND. Let the reading settle (caps charge). | No rail under 1 kΩ to GND [guess] |
| T0c | First power, current-limited | Plug in through a USB power meter (or a bench supply at 5 V, 500 mA limit). Watch for 10 s. | Current settles, no climb, nothing gets hot to the touch |
| T8 | Power draw | USB meter inline: idle (associated, no traffic) and during the T7 soak. Enter as `IDLE_MA` / `TX_MA`. | Idle ≤ 200 mA, TX ≤ 500 mA [guess]; and within 20 % of the batch median (a leaky cap or marginal joint shows up as extra current) |
| T9 | Module temperature | IR thermometer / thermocouple on the module shield at the end of T7. Enter as `TEMP_C`. | ≤ 70 °C in still air [guess]; within 10 °C of the other dongles |
| T10 | Mechanical | During T7, gently flex the USB plug and the antenna cable for 30 s; check `soak-samples.txt` afterwards. | No disconnect, RSSI moves < 3 dB |
| T11 | Physical replug | Unplug/replug the DUT 3 times, run `dongle-test.sh <label> usb probe info` each time. | Same result every time |

### Automated (`dongle-test.sh`)

| # | Name | What it does | Pass | Failing points at |
|---|---|---|---|---|
| T1 | `usb` | Reads the DUT's USB speed, declared power, product/serial; scans `dmesg` for enumeration errors on its port and any over-current. | 480 Mb/s; 0 enumeration errors; no over-current | 12 Mb/s or enumeration errors: USB D+/D- joints, connector, crystal. Over-current: VBUS short or inrush |
| T2 | `probe` | Interface exists, bound to `morse_usb`; `dmesg` shows "Loaded firmware" for this port and no firmware/BCF/chip-ID/failsafe errors. | All present, no errors | Chip ID / firmware errors: chip power rails, crystal, reset |
| T3 | `info` | `morse_cli version / hw_version / macaddr / boardtype / health`. | FW contains 2.2.3, HW contains MM8108, health "success" | Chip not fully alive. OTP board type "not set" is expected (blank OTP) and only recorded |
| T4 | `reprobe` | Unbinds and rebinds the DUT's USB device 5 times: full firmware reload each time, then health check. | 5/5 back within 30 s, healthy, no new driver/USB errors | Marginal power or clock: intermittent boot |
| T5 | `link`, RX part | For each bandwidth, golden AP up, DUT scans 3 times: median RSSI of the golden beacon. | Beacon heard on every bandwidth | RX path. In `report.py`, > 6 dB weaker than the batch = antenna connector, matching network, FEM/LNA, filter joints |
| T6 | `link` | For each bandwidth: SAE association, operating width check (`morse_cli channel -j`), 50 pings, RSSI both ways (DUT hears golden, golden hears DUT), 10 s TCP iperf3 up (DUT TX) and down (DUT RX). | Associated ≤ 45 s; width matches; ping loss ≤ 2 %; TCP ≥ 1 / 2 / 4 / 6 Mbps at 1 / 2 / 4 / 8 MHz [guess], both directions | Golden-hears-DUT weak while DUT-hears-golden is fine, or up ≪ down: TX path (PA/FEM, TX matching). One bandwidth only failing: channel-specific RF issue |
| T7 | `soak` | 30 min bidirectional TCP on 8 MHz plus 1 ping/s; samples state, RSSI both ways, Pi temperature and throttling every 30 s. | No disconnects; ping loss ≤ 1 %; no 10 s interval below half the median; no driver/USB errors or HW restarts in `dmesg`; no Pi under-voltage | Thermal or power problems that only show under sustained TX |

Outlier rule for the batch (`report.py`): any RSSI more than **6 dB** below,
or throughput below **70 %** of, the reference (batch median, or
`--ref <label>`) is marked `!`. Treat a `!` as a fail for an RF joint even if
the absolute limits passed.

If a test fails with "golden AP would not start", or every DUT fails the same
bandwidth, suspect the golden dongle or the setup, not the DUT.

### Reading a failure

- **T1 at 12 Mb/s or descriptor errors** → reflow USB connector and the
  D+/D- series parts; check the reference crystal and its load caps.
- **T2/T3 fail, T1 passes** → USB works but the chip does not boot: check
  every supply rail at the chip or module, the reset line, the crystal.
- **T4 intermittent** → marginal rail or crystal; also try another hub port
  to rule out the hub.
- **RSSI low both ways on all bands** → antenna connector, RF trace, matching
  components, FEM. **TX-only weak** (golden hears the DUT weakly, or low up
  throughput) → PA side of the FEM, TX matching, FEM supply decoupling.
- **T7 fails after minutes** → ground/thermal pad under the chip, module or
  FEM not soldered (heat), bulk decoupling, hub power.

## Environment knobs

Set as `VAR=value` before the command (full list in the header of
`dongle-test.sh`): `GOLDEN_PORT`, `USB_PORT`, `LINKS`, `MIN_MBPS`,
`PING_MAX_LOSS`, `REPROBE_N`, `SCAN_N`, `IPERF_S`, `SOAK_LINK`, `SOAK_S`,
`EXPECT_FW`, `EXPECT_HW`, `NET`.

## Not covered

- Conducted RF measurements (TX power, EVM, spectral mask, RX sensitivity)
  need a spectrum analyser / signal generator and vendor RF test commands
  that the public `morse_cli` 2.2.3 does not have.
- True cold boot: T4 rebinds the driver but keeps VBUS on. Use T11.
- Not yet run on hardware. Field names parsed from `wpa_cli_s1g
  scan_results`, `iw` and `morse_cli` follow the 2.2.3 sources; adjust if the
  first run shows empty values.
