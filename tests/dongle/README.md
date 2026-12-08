# Test plan: newly built MM8108 USB dongles

Checks a hand-soldered MM8108 dongle (the **DUT**) step by step, from "is it
shorted" to a 30-minute traffic soak, against a **golden box** of known-good
dongles. Each automated test prints PASS/FAIL with the reason and saves its
raw evidence, so a failing dongle points at what to rework.

Limits marked **[guess]** are starting values. After the first runs, test one
known-good dongle (for example `mm01`) the same way and tune them, or use
`report.py --ref mm01` to compare every new dongle with it.

## Setup

```
 golden Pi (ROLE=ap)                         DUT Pi (any role)
 hl0..hl3 = known-good dongles               only the DUT plugged in
 SSIDs mimohl-0..3, 10.10.N.1                joins mimohl-N as 10.10.N.2
 iperf3 server per link   ~~~~ 2-5 m ~~~~    tests/dongle/dongle-test.sh
```

- **Golden Pi:** the existing AP box from the two-Pi test (see
  [bring-up](../../docs/bring-up.md)), four known-good dongles,
  `ROLE=ap`, the normal `mimohl-radio@hlN` services running.
  Default link plan, matching `LINKS="0:1 1:2 2:4 3:8"`:

  | Link | Golden iface | BW | Suggested `RADIOn` | SSID |
  |---|---|---|---|---|
  | 0 | hl0 | 1 MHz | `"1 5"` (904.5 MHz) | mimohl-0 |
  | 1 | hl1 | 2 MHz | `"2 10"` (907 MHz) | mimohl-1 |
  | 2 | hl2 | 4 MHz | `"4 24"` (914 MHz) | mimohl-2 |
  | 3 | hl3 | 8 MHz | `"8 44"` (924 MHz) | mimohl-3 |

  Do not use 1 MHz ch 1 (902.5 MHz): the US BCF disables it, so link 0 would
  never come up. `golden-prep.sh` warns about this.
- **DUT Pi:** the second Pi, same image. Plug in **only the DUT** (or set
  `USB_PORT=`). Use the same hub port and the same antenna type and cable for
  every DUT, so RSSI numbers are comparable.
- **Distance:** fixed, 2 to 5 m, antennas upright, nothing moved between
  dongles. Close range (under 1 m) saturates the receivers and hides weak RF
  joints.
- Both Pis need `iperf3` (see `pi-image/two-pi-test-plan.md`, "Gap: iperf3").
- Both Pis: `options morse country=US bcf=bcf_mf15457.bin` in
  `/etc/modprobe.d/morse.conf` (the dongle OTP is blank).

## How to run

From Windows Command Prompt, copy the scripts to both Pis (or `git pull` the
repo there):

```bat
scp -r tests\dongle pi@192.168.1.50:~/
scp -r tests\dongle pi@192.168.1.51:~/
```

On the **golden** Pi, once per session:

```bash
sudo ~/dongle/golden-prep.sh          # checks radios, adds 10.10.N.1, starts iperf3 servers
```

On the **DUT** Pi, for each new dongle (label = what is written on it):

```bash
sudo ~/dongle/dongle-test.sh nd01            # T1-T6, about 5 minutes
sudo SOAK_S=1800 ~/dongle/dongle-test.sh nd01 soak   # T7, 30 minutes (or "all" for everything)
sudo GOLDEN_SSH=pi@192.168.1.50 ~/dongle/dongle-test.sh nd01   # also checks the DUT's TX at the golden end
```

Add manual readings to the same run, for the report:
`sudo IDLE_MA=120 TX_MA=310 TEMP_C=48 NOTES="reworked U3" ~/dongle/dongle-test.sh nd01 soak`.

When the batch is done, compare all dongles:

```bash
python3 ~/dongle/report.py                    # latest run of every dongle, median as reference
python3 ~/dongle/report.py --ref mm01 --csv batch.csv
```

Results: `~/dongle-results/<label>/<date-time>/` holds `verdict.txt`,
`result.env` (all numbers), `run.log`, and the raw evidence (dmesg, scans,
pings, iperf3 JSON, wpa_supplicant logs). The exit code is 0 only if every
test passed. Ending the script (Ctrl-C) restores the DUT's normal radio
service.

## Test cases

### Manual, before and around the scripts

| # | Test | How | Pass |
|---|---|---|---|
| T0a | Visual | Loupe/microscope: MM8108 (or module) pads, FEM, USB connector, crystal, RF path to the antenna connector. Look for bridges, tombstoned passives, cold joints, flux under the RF parts. | No bridges or lifted pins; RF path clean |
| T0b | Shorts, unpowered | Multimeter on the USB plug: VBUS to GND, then (if you have test points) 3V3/1V8 to GND. Let the reading settle (caps charge). | No rail under 1 kΩ to GND [guess] |
| T0c | First power, current-limited | Plug in through a USB power meter (or a bench supply at 5 V, 500 mA limit). Watch for 10 s. | Current settles, no climb, nothing gets hot to the touch |
| T8 | Power draw | USB meter inline: idle (associated, no traffic) and during T7 soak. Enter as `IDLE_MA` / `TX_MA`. | Idle ≤ 200 mA, TX ≤ 500 mA [guess]; and within 20 % of the batch median (a leaky cap or marginal joint shows up as extra current) |
| T9 | Module temperature | IR thermometer / thermocouple on the module shield at the end of T7. Enter as `TEMP_C`. | ≤ 70 °C in still air [guess]; within 10 °C of known-good dongles |
| T10 | Mechanical | During a 2-minute `ping -I hlN` (or watching `iw dev <if> link`), gently flex the USB plug and the antenna cable. | No ping loss, RSSI moves < 3 dB, no USB disconnect in `dmesg` |
| T11 | Physical replug | Unplug/replug the DUT 5 times, re-run `dongle-test.sh <label> usb probe info` each time. | Same results every time (T3 below does the software version of this) |

### Automated (`dongle-test.sh`)

| # | Name | What it does | Pass | Failing points at |
|---|---|---|---|---|
| T1 | `usb` | Finds the 325b:8100 device, reads speed, declared power, product/serial; scans `dmesg` for enumeration errors on that port and any over-current. | 480 Mb/s; 0 enumeration errors; no over-current | 12 Mb/s or enumeration errors: USB D+/D- joints, connector, crystal. Over-current: VBUS short or inrush |
| T2 | `probe` | Interface exists, bound to `morse_usb`; `dmesg` shows "Loaded firmware" for this port and no firmware/BCF/chip-ID/failsafe errors. | All present, no errors | Chip ID / firmware errors: MM8108 power rails, crystal, reset; BCF errors: modprobe options, not the board |
| T3 | `info` | `morse_cli version / hw_version / macaddr / boardtype / health`. | FW contains 2.2.3, HW contains MM8108, health "success" | Chip not fully alive. OTP board type "not set" is expected (blank OTP) and only recorded |
| T4 | `reprobe` | Unbinds and rebinds the USB device `REPROBE_N` (5) times: full firmware reload each time, then health check. | 5/5 back within 30 s, healthy, no new driver/USB errors | Marginal power or clock: intermittent boot |
| T5 | `scan` | Scans `SCAN_N` (3) times with `wpa_supplicant_s1g`, median RSSI per golden SSID. | All four golden SSIDs heard | RX path. Compare RSSI with other dongles in `report.py`: > 6 dB weaker = antenna connector, matching network, FEM/LNA, filter joints |
| T6 | `link` | For each golden link (1, 2, 4, 8 MHz): SAE association, checks the chip's operating width (`morse_cli channel -j`), 50 pings, RSSI, then 10 s TCP iperf3 up (DUT TX) and down (DUT RX). With `GOLDEN_SSH`, also reads the DUT's RSSI as heard by the golden radio. | Associated ≤ 45 s; width matches; ping loss ≤ 2 %; TCP ≥ 1.5 / 3 / 8 / 15 Mbps at 1 / 2 / 4 / 8 MHz [guess], both directions | Up much lower than down, or golden-side RSSI weak while DUT-side RSSI is fine: TX path (PA/FEM, TX matching). A single bandwidth failing: channel-specific RF issue or golden radio problem (cross-check with a known-good DUT) |
| T7 | `soak` | `SOAK_S` (1800 s) bidirectional TCP on `SOAK_LINK` (the 8 MHz link by default) plus 1 ping/s; samples state, RSSI, Pi temperature and throttling every 30 s. | No disconnects; ping loss ≤ 1 %; no 10 s interval below half the median; no driver/USB errors or HW restarts in `dmesg`; no Pi under-voltage | Thermal or power problems that only show under sustained TX (dropouts, firmware restarts, USB resets) |

Outlier rule for the batch (`report.py`): any RSSI more than **6 dB** below,
or throughput below **70 %** of, the reference (median of the batch, or
`--ref <known-good label>`) is marked `!`. Treat a `!` as a fail for an RF
joint even if the absolute limits passed.

### Reading a failure

- **T1 at 12 Mb/s or descriptor errors** → reflow USB connector and the
  D+/D- series parts; check the reference crystal and its load caps.
- **T2/T3 fail, T1 passes** → USB works but the chip does not boot: check
  every supply rail at the chip or module, the reset line, the crystal.
- **T4 intermittent** → marginal rail or crystal; also try a different hub
  port to rule out the hub.
- **T5/T6 RSSI low on all bands** → antenna connector, RF trace, matching
  components, FEM. **TX-only weak** (low up throughput or low golden-side
  RSSI) → PA side of the FEM, TX matching, FEM supply decoupling.
- **T7 fails after minutes** → ground/thermal pad under the chip, module or
  FEM not soldered (heat), bulk decoupling, hub power.

## Environment knobs

All set as `VAR=value` before the command (see the header of
`dongle-test.sh` for the full list): `USB_PORT`, `LINKS`, `MIN_MBPS`,
`PING_MAX_LOSS`, `REPROBE_N`, `SCAN_N`, `IPERF_S`, `SOAK_LINK`, `SOAK_S`,
`GOLDEN_SSH`, `EXPECT_FW`, `EXPECT_HW`, `NET`, `PEER_HOST`, `DUT_HOST`.

## Not covered

- Conducted RF measurements (TX power, EVM, spectral mask, RX sensitivity)
  need a spectrum analyser / signal generator and the vendor RF test
  commands, which the public `morse_cli` 2.2.3 does not have.
- Hub-port power cycling (true cold boot): T4 rebinds the driver but keeps
  VBUS on. Use T11, or `uhubctl` if the hub supports per-port power.
- Nothing here has run on hardware yet. Field names parsed from
  `wpa_cli_s1g scan_results`, `iw dev link` and `morse_cli` follow the 2.2.3
  sources; adjust if the first run shows empty values.
