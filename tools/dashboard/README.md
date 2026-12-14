# mmhl-dash: link status dashboard

A small read-only web page that shows what every HaLow radio on a Pi is doing,
which link carries traffic, and how healthy the Pi is. Python 3.9+ standard
library and one HTML file: no pip, no CDN, works on a Pi with no internet.

```
sudo python3 tools/dashboard/mmhl_dash.py                 # http://<pi>:8080/
sudo python3 tools/dashboard/mmhl_dash.py --peer 192.168.1.51   # add the far-end Pi
python3 tools/dashboard/mmhl_dash.py --demo --port 8099   # fake radios, any PC
sudo python3 tools/dashboard/mmhl_dash.py --once          # print one JSON snapshot
```

## What it shows

**System**: working mode (linkd failover / WireGuard only / soak test / radios
only), the active link and how it was determined, estimated throughput of the
active link and of the best standby, measured throughput (WireGuard counters,
or the radios' byte counters), links associated, and a 10-minute graph against
the 1.5 Mbit/s floor.

**Per radio** (every Morse interface, including ones the soak tests moved into
network namespaces): role (active / standby / down), AP or STA, bandwidth,
primary BW, S1G channel and frequency, USB port, MAC, TX power, RSSI of the
peer, RX power at the far end, noise, SNR, MCS tx/rx, PHY rate, estimated and
measured throughput, retry %, PER, channel busy time, linkd score, health,
probe loss and RTT, the rate-control (MMRC) best rate and retry chain, and
RSSI and throughput graphs.

**Pi health**: under-voltage / throttling flags (now and since boot), CPU
temperature and core voltage, load and memory, Morse USB dongles on the bus
and their link speed, driver loaded, services (mmhl-failover, soak4,
mimohl-radio@), linkd and WireGuard state, the far-end Pi's summary.

**History**: every switch of the active link (from linkd's journal and from
what the dashboard sees), link up/down changes, and kernel log lines about the
driver, USB, power and lockups.

## Where the numbers come from

| Field | Source |
|---|---|
| Active link | linkd `status.json` → WireGuard peer endpoint route → busiest radio (labelled a guess) |
| RSSI, MCS, PHY rate, retries, failed | `iw dev X station dump` (and `iw dev X link` on a STA) |
| RX power at far end | the far end's RSSI of us: the partner interface on this Pi (soak tests) or the `--peer` dashboard |
| TX power | `iw dev X info` |
| BW, primary BW, frequency | `morse_cli -i X channel -j` (root, interface up) |
| Noise | `iw survey dump` if the driver reports it; else thermal floor kTB + 6 dB (shown as "est.") |
| Est. throughput | PHY rate × `--goodput-factor` (0.65) × (1 − PER) |
| Measured throughput | `/sys/class/net/X/statistics`, WireGuard transfer counters |
| MMRC | `/sys/kernel/debug/ieee80211/phyN/morse/mmrc_table_csv` |
| linkd score, health, loss, RTT | `/run/mmhl-failover/status.json` |
| Pi health | `vcgencmd get_throttled / measure_volts`, thermal zone, `/proc`, `/sys/bus/usb` |

The Morse driver did not report noise in `iw survey dump` during the first
sample (radios idle). If that stays so, a jammer shows up in retries, PER,
busy time and linkd probe loss, not in the noise column.

## Load and safety

- Read-only: it runs only `iw ... info/link/station dump/survey dump`,
  `morse_cli channel`, `vcgencmd get_*/measure_*`, `dmesg`, `wg show`,
  `systemctl is-active`, and reads files. There are no buttons and no write
  endpoints.
- Fast poll every 2 s: one shell per network namespace that dumps every Morse
  interface. Slow poll every 10 s: morse_cli, debugfs, vcgencmd, dmesg,
  services. The systemd unit runs it at nice 10, idle I/O, 15 % CPU cap.
- No authentication. Keep it on the bench LAN.

## Install as a service

```
sudo mkdir -p /opt/mmhl && sudo cp -r tools/dashboard /opt/mmhl/
sudo cp tools/dashboard/mmhl-dash.service /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now mmhl-dash
```

Edit `ExecStart` to add `--peer <other Pi>`. If linkd names its links
differently from the interfaces, the dashboard reads the name -> iface mapping from `/etc/mmhl-failover/config.toml` (`--linkd-config`); `--linkd-map hl8=hl0,...` overrides it.

## Files

- `mmhl_dash.py`: collector, parsers and HTTP server
- `index.html`: the page (plain JS, canvas graphs, light and dark)
- `demo.py`: synthetic radios with a sweeping jammer, for `--demo`
- `mmhl-dash.service`: systemd unit
