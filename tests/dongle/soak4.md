# Soak test: four HaLow links at once on one Pi

Runs four MM8108 links side by side on one Pi 4 for hours, each on its own
channel and width, with TCP traffic both ways on all of them. It answers
three questions:

1. Does the multi-dongle driver fix (patch 0002, "yaps packet leak") hold
   with many dongles busy at once?
2. Does the rare lockup (~1 run in 20, nothing in dmesg) come back, and if
   it does, what did the kernel say just before?
3. Does 4 MHz join? If not with a 2 MHz primary channel, does it with a
   1 MHz primary?

It also measures how much the links slow each other down when they share one
box: each link runs alone for 30 s first, then all together.

## Layout

There is one Pi, so both ends of every link sit on it. Each link is a **box**
radio (AP, normal network namespace) and a **partner** radio (station, in its
own namespace `soak4-s<i>`), so all traffic has to cross the air.
Four links = 8 dongles.

```
   side A (next to the Pi)                         side B (2-3 m away)
   powered hub A                                   powered hub B, on a 3 m USB cable
   box0  hlmm03  8 MHz ch 44 (924 MHz)  ~~~~~~~~~  partner0 hl_gs
   box1  hlmm05  4 MHz ch 24 (914 MHz)  ~~~~~~~~~  partner1 hlmm02
   box2  hlmm07  2 MHz ch 10 (907 MHz)  ~~~~~~~~~  partner2 hlmm06
   box3  hlmm08  1 MHz ch 5  (904.5 MHz) ~~~~~~~~  partner3 hlmm01
```

- **Box = the four best dongles** from the 2026-12-11 batch (03, 05, 07, 08).
  Side A behaves like the real Mimohl box: four radios with antennas close
  together, all transmitting at once.
- **Partners:** the golden dongle, 02, 06 and the marginal 01 (on the
  1 MHz link, the only width it was tested at). Keep hlmm04 as a spare.
- The 1 MHz link uses ch 5, not ch 1: the US BCF disables ch 1.
- The kernel sees 8 dongles, twice as many as the real box. That makes it a
  harder test of the driver, which is what we want here.

## Two Pis (recommended once you have them)

Put the 4 box radios on Pi A and the 4 partners on Pi B, so each link goes Pi
to Pi over the air and each Pi carries 4 dongles, like the real box. Pi A runs
the script and drives Pi B over SSH:

- Pi B: copy `soak4.sh`, run `sudo ~/dongle/soak4.sh prep`, reboot. It needs
  passwordless sudo for `pi`.
- Pi A: its `pi` user needs an SSH key that Pi B accepts
  (`ssh-keygen -t ed25519` on A, then append `~/.ssh/id_ed25519.pub` to B's
  `~/.ssh/authorized_keys`).
- On Pi A: `sudo PEER=pi@<Pi B address> ~/dongle/soak4.sh learn`. It asks for
  each box dongle on A and each partner on B, and writes `PEER=` into the
  conf. `check`, `start`, `status`, `stop` then work as below, all on Pi A.
- If Pi B locks up, its own prep reboots it; Pi A logs `PEER REBOOTED`,
  saves B's previous kernel log and pstore in `segNN/peer-crash-N/`, and
  rejoins the links. B's live kernel log is `segNN/peer-kmsg.txt`.

## What you need

- **Powered USB hubs.** 8 dongles at full TX need about 2.5 A; the Pi 4 gives
  1.2 A for all its USB ports, and it already logged under-voltage with 2.
  Easiest: two 4-port powered hubs, each with its own 5 V ≥ 2.5 A adapter, one
  per side, with hub B on a 2-3 m USB extension. One 7-port powered hub with
  four extension cables for side B works too.
- The Pi on its own 5.1 V 3 A supply.
- Antennas upright, side A and side B 2-3 m apart, positions taped.
- This repo's driver build (patches 0001 + 0002) and `iperf3` on the Pi,
  as for `dongle-test.sh`.

With fewer dongles or hub ports, run fewer links, e.g.
`PLAN="8:44 4:24"` before `learn` gives 2 links (4 dongles).

## Steps

From Command Prompt on your PC:

```bat
scp tests\dongle\soak4.sh tests\dongle\soak4-report.py pi@192.168.1.50:~/dongle/
ssh pi@192.168.1.50
```

On the Pi:

```bash
chmod +x ~/dongle/soak4.sh
sudo ~/dongle/soak4.sh prep        # once; then:
sudo reboot
```

`prep` makes a lockup leave evidence and recover by itself:

- hung task or oops -> panic -> reboot after 10 s (the Pi kernel has no
  soft-lockup detector, so a CPU stuck in the driver is left to the watchdog);
- hardware watchdog (15 s), for the silent freeze where the kernel cannot
  even panic;
- ramoops: the kernel log survives the reset in RAM and is saved to
  `/var/lib/systemd/pstore/` at the next boot;
- journal on disk, flushed every 10 s;
- a boot service (`soak4.service`) that resumes a scheduled soak after a
  reboot.

`sudo ~/dongle/soak4.sh prep --undo` removes all of it.

After the reboot, with the hubs connected:

```bash
sudo ~/dongle/soak4.sh learn       # asks you to plug the 8 dongles in one at a time
sudo ~/dongle/soak4.sh check       # all links up, alone then together: about 5 minutes
sudo ~/dongle/soak4.sh start 4     # 4-hour soak in the background; you can log out
sudo ~/dongle/soak4.sh status      # any time
sudo ~/dongle/soak4.sh stop        # to end early
```

`learn` asks for the dongles in this order: box0, partner0, box1,
partner1, and so on. Type the label written on each one, then plug it in.
It saves the USB port of each in `/etc/mimohl/soak4.conf` (edit by hand if
you move a dongle). `sudo ~/dongle/soak4.sh ports` lists what is plugged in.

Run `check` first and send me its report. If it is clean, do a 4-hour soak,
then an overnight one (`start 12`).

## Results

Everything goes to `~/soak-results/<run>/`. A run is split into segments
(`seg01`, `seg02`, ...), one per boot. The report runs by itself at the end,
and any time with:

```bash
python3 ~/dongle/soak4-report.py                # newest run
python3 ~/dongle/soak4-report.py ~/soak-results/soak-20261212-090000
```

It prints one line per link:

| Column | Meaning |
|---|---|
| join | seconds to associate, primary channel width (`p2` = 2 MHz, `p1` = 1 MHz), `xN` = number of boots |
| alone / togeth | median Mbps (up + down) of the link on its own / with all links busy |
| ratio | together ÷ alone. Under 0.7 means the radios on side A get in each other's way |
| worst | worst 10 s interval |
| <floor, <1.5 | share of 10 s intervals below the link's floor (1/2/4/6 Mbps at 1/2/4/8 MHz [guess]) or below 1.5 Mbps |
| ping | ping loss (1 per second during the soak) |
| disc | station disconnects |
| rssi box/ptnr | median signal the box hears from its partner / the partner hears |

Then the kernel lines that matter (yaps leak, HW restart, USB errors, soft
lockup, hung task, oops), the Pi's temperature, under-voltage and memory,
and a verdict list.

**If the Pi locks up**, the segment shows `crash`, and `segNN/crash/` holds:

- `info.env`: time of the last sample before the freeze;
- `prev-boot-kernel.txt`: the end of the kernel log from the boot that died;
- `pstore/`: the ramoops dump (the last kernel messages, also from a silent
  freeze if the watchdog caught it).

After 6 lockup reboots in one run it stops resuming.

Send me the report text and zip the run folder. From Command Prompt:

```bat
scp -r pi@192.168.1.50:soak-results E:\projects\mmhl\
```

## Files in each segment

`events.log` (what happened, including every join attempt), `meta.env`,
`intervals.csv` (10 s throughput per link), `samples.csv` (every 30 s: state,
RSSI both ways, bitrates), `pi.csv` (temperature, throttling, memory, dongle
count), `ping-L<i>.txt`, `kmsg.txt` (live kernel log), `hostapd-L<i>-p*.log`,
`wpa-L<i>-p*.log`.

## Knobs

Put them after `sudo`, e.g. `sudo RATE=2M ~/dongle/soak4.sh start 4`: `PLAN` (for `learn`), `CHUNK_S` (iperf3 run
length, 300), `RATE` (cap per direction per link, e.g. `RATE=2M` for a
link-budget test closer to real use; default flat out), `BASE_S` (30),
`CHECK_S` (120), `MAX_REBOOTS` (6), `TXPOWER` (dBm on every radio, e.g.
`TXPOWER=5`; default = the driver's regulatory maximum, about 19-21 dBm).

### Radios close together: lower the TX power

With side A's four antennas a few cm apart, each box radio's transmitter
lands in its neighbours' receivers at a very high level and can saturate them,
even on another channel. `TXPOWER` sets a fixed power on every radio
(`iw dev <if> set txpower fixed`; the driver keeps it across channel changes).
Lowering it also weakens each link, so check the `rssi` column of the
report: aim for links around -50 to -65 dBm, and move side B closer if they
fall below about -75 dBm. Compare runs at default and at e.g. `TXPOWER=5`:
if `ratio` (together ÷ alone) improves, the radios were desensing each other.

Measured 2026-12-14, two dongles on the same hub, 8 MHz ch 44, both at the
same power (signal each way): 19 dBm (default) -34/-34, 10 dBm -47/-47,
5 dBm -54/-53, 3 dBm -56/-59, 0 dBm -59/-62. The 13 dB drop for the first
9 dB of power cut shows the receivers were compressed at full power. 0 dBm
is the floor; the power only applies once the radio is on a channel (AP up
or station joined).

2-link check on the Pi the same day (bidirectional TCP, alone / together):

| Link | Default power | 5 dBm |
|---|---|---|
| 8 MHz ch 44 | 25.6 / 26.0 Mbps, -40/-44 dBm, MCS 8-9 | 14.9 / 14.6 Mbps, -56/-57 dBm, MCS 4-5 |
| 4 MHz ch 24 | 11.1 / 10.2 Mbps, -31/-31 dBm | 13.2 / 13.7 Mbps, -42/-42 dBm |

The 4 MHz link was overloaded at its default 22 dBm (and gained 20 % at
5 dBm); the 8 MHz link (default 19 dBm) lost 40 % at 5 dBm. So set the power
per link, as a 7th field in `/etc/mimohl/soak4.conf`, e.g.
`LINK0="8 44 1-1.1 1-1.2 boxA ptnrA 10"` and `LINK1="4 24 1-1.3 1-1.4 boxB ptnrB 5"`.
`TXPOWER` applies to links without one.
`start` saves them in `/etc/mimohl/soak4.env`, so they also apply after a
lockup reboot.

## Not yet run on hardware

The script is new. If `check` stalls or a column stays empty, send me
`events.log` from the segment.
