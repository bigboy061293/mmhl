#!/usr/bin/env python3
"""mmhl-dash: read-only web dashboard for the Mimohl HaLow links.

Python 3.9+ standard library only. Serves one page and a JSON API:

    sudo python3 mmhl_dash.py                     # http://<pi>:8080/
    sudo python3 mmhl_dash.py --peer 192.168.1.51  # also show the far end
    python3 mmhl_dash.py --demo                    # fake radios, no hardware

It never changes anything on the box: it only runs `iw ... dump/info/link`,
`morse_cli channel`, `vcgencmd get_*`, reads sysfs/debugfs/procfs and the
linkd status file. Run as root to see radios inside network namespaces (the
soak tests put partner radios there), morse_cli and debugfs; without root it
shows what an ordinary user can see.
"""

from __future__ import annotations

import argparse
import collections
import csv
import io
import ipaddress
import json
import math
import os
import re
import shutil
import subprocess
import sys
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = "0.1"
HERE = os.path.dirname(os.path.abspath(__file__))
SBIN = "/usr/local/sbin:/usr/sbin:/sbin:/usr/local/bin:/usr/bin:/bin"
ENV = dict(os.environ, PATH=SBIN + ":" + os.environ.get("PATH", ""), LC_ALL="C")

# 802.11ah single-stream PHY rates in Mbit/s, long GI (same table as linkd).
S1G_RATES = {
    1: [0.3, 0.6, 0.9, 1.2, 1.8, 2.4, 2.7, 3.0, 3.6, 4.0, 0.15],
    2: [0.65, 1.3, 1.95, 2.6, 3.9, 5.2, 5.85, 6.5, 7.8],
    4: [1.35, 2.7, 4.05, 5.4, 8.1, 10.8, 12.15, 13.5, 16.2, 18.0],
    8: [2.925, 5.85, 8.775, 11.7, 17.55, 23.4, 26.325, 29.25, 35.1, 39.0],
}

# mac80211 width the Morse driver uses for each S1G width (seen on hardware:
# 8 MHz MCS9 SGI = 866.7 "VHT160", 4 MHz MCS7 SGI = 325 "VHT80", 2 MHz = 40, 1 MHz = 20).
STANDIN_BW = {20: 1, 40: 2, 80: 4, 160: 8}

THROTTLE_BITS = {
    0: "under-voltage now", 1: "ARM freq capped now", 2: "throttled now",
    3: "soft temp limit now", 16: "under-voltage since boot",
    17: "freq capped since boot", 18: "throttled since boot",
    19: "soft temp limit since boot",
}

# Kernel log lines worth surfacing (driver / USB / power trouble).
KLOG_RE = re.compile(
    r"morse|yaps|usb \d|under-?voltage|over-?current|watchdog|hung_task|"
    r"Call trace|BUG:|Oops|lockup", re.I)
KLOG_BAD = re.compile(
    r"error|fail|leak|disconnect|timeout|under-?voltage|over-?current|"
    r"hung|BUG|Oops|lockup|reset|stuck", re.I)


# "morse_usb 1-1.4:1.0: enable_fixed_rate : N" (parameter dump at probe time)
PARAM_DUMP_RE = re.compile(r"morse_\w+ \S+:\s+\w+\s+: \S*\s*$")
# patch 0003: "morse_usb 1-1.3:1.0: s1g_freq_shift: RF = channel -26000 kHz, ..."
SHIFT_RE = re.compile(r"morse_\w+ (\S+): s1g_freq_shift: RF = channel ([+-]?\d+) kHz")


def run(cmd, timeout=3.0, ns=None):
    """Run a read-only command, return stdout ('' on any failure)."""
    if ns:
        cmd = ["ip", "netns", "exec", ns] + cmd
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                           timeout=timeout, env=ENV, text=True)
        return p.stdout
    except (OSError, subprocess.SubprocessError):
        return ""


def read(path, default=""):
    try:
        with open(path) as f:
            return f.read()
    except OSError:
        return default


def num(s):
    try:
        return float(s)
    except (TypeError, ValueError):
        return None


# ------------------------------------------------------------------ parsers
def parse_iw_info(text):
    d = {}
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("type "):
            d["type"] = line[5:]
        elif line.startswith("wiphy "):
            d["phy"] = "phy" + line.split()[1]
        elif line.startswith("ssid "):
            d["ssid"] = line[5:]
        elif line.startswith("channel "):
            d["channel_line"] = line
            m = re.match(r"channel (\d+) \((\d+(?:\.\d+)?) MHz\)", line)
            if m:
                d["iw_channel"] = int(m.group(1))
                d["freq_mhz"] = float(m.group(2))
            m = re.search(r"width: (\d+) MHz", line)
            if m:
                d["width_mhz"] = int(m.group(1))
        elif line.startswith("txpower "):
            d["txpower_dbm"] = num(line.split()[1])
    return d


def parse_bitrate(s):
    """'tx bitrate: 26.0 MBit/s MCS 6 4MHz short GI NSS 1' -> dict."""
    out = {"text": s.strip()}
    m = re.search(r"([\d.]+) MBit/s", s)
    if m:
        out["mbps"] = float(m.group(1))
    m = re.search(r"MCS[ -]?(\d+)", s)
    if m:
        out["mcs"] = int(m.group(1))
    m = re.search(r"(\d+)\s*MHz", s)
    if m:
        out["bw_mhz"] = int(m.group(1))
    out["sgi"] = "short GI" in s or "SGI" in s
    m = re.search(r"NSS (\d+)", s)
    if m:
        out["nss"] = int(m.group(1))
    return out


def parse_station_dump(text):
    """iw dev X station dump -> list of peer dicts."""
    peers, cur = [], None
    for raw in text.splitlines():
        line = raw.strip()
        m = re.match(r"Station ([0-9a-f:]{17})", line)
        if m:
            cur = {"mac": m.group(1)}
            peers.append(cur)
            continue
        if cur is None or ":" not in line:
            continue
        k, _, v = line.partition(":")
        k, v = k.strip(), v.strip()
        if k in ("signal", "signal avg", "beacon signal avg", "last ack signal"):
            n = num(v.split()[0]) if v else None
            cur[k.replace(" ", "_")] = n
        elif k in ("tx bitrate", "rx bitrate"):
            cur[k.replace(" ", "_")] = parse_bitrate(v)
        elif k in ("inactive time", "connected time", "rx bytes", "tx bytes",
                   "rx packets", "tx packets", "tx retries", "tx failed",
                   "rx drop misc", "beacon loss", "expected throughput"):
            n = num(re.sub(r"[^\d.\-].*$", "", v))
            if k == "expected throughput":
                n = num(v.replace("Mbps", "").strip())
            cur[k.replace(" ", "_")] = n
        elif k in ("authorized", "associated", "authenticated"):
            cur[k] = v == "yes"
    return peers


def parse_link(text):
    """iw dev X link (station side)."""
    if not text or text.startswith("Not connected"):
        return None
    d = {}
    m = re.search(r"Connected to ([0-9a-f:]{17})", text)
    if m:
        d["mac"] = m.group(1)
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("SSID:"):
            d["ssid"] = line[5:].strip()
        elif line.startswith("freq:"):
            d["freq_mhz"] = num(line.split()[1])
        elif line.startswith("signal:"):
            d["signal"] = num(line.split()[1])
        elif line.startswith("tx bitrate:"):
            d["tx_bitrate"] = parse_bitrate(line[11:])
        elif line.startswith("rx bitrate:"):
            d["rx_bitrate"] = parse_bitrate(line[11:])
    return d


def parse_survey(text):
    """Return the in-use channel entry of iw survey dump."""
    best, cur = None, None
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("Survey data"):
            cur = {}
        elif cur is not None and ":" in line:
            k, _, v = line.partition(":")
            k, v = k.strip(), v.strip()
            if k == "frequency":
                cur["freq_mhz"] = num(v.split()[0])
                if "[in use]" in v:
                    cur["in_use"] = True
                    best = cur
            elif k == "noise":
                cur["noise_dbm"] = num(v.split()[0])
            elif k.startswith("channel ") and "time" in k:
                cur[k.replace("channel ", "").replace(" ", "_") + "_ms"] = num(v.split()[0])
    return best


def parse_throttled(text):
    m = re.search(r"throttled=(0x[0-9a-fA-F]+)", text)
    if not m:
        return None
    v = int(m.group(1), 16)
    return {"raw": m.group(1), "flags": [t for b, t in THROTTLE_BITS.items() if v >> b & 1],
            "now_bad": bool(v & 0xF), "ever_bad": bool(v & 0xF0000)}


def parse_mmrc_csv(text):
    """Summarise debugfs morse/mmrc_table_csv (one row per MCS/BW/GI per peer).

    Header (2.2.3): bandwidth,guard,evidence,rate_selection,mcs,ss,index,airtime,
    max_throughput,average_throughput,probability,last_retry,last_success,
    last_attempts,total_success,total_attempts,...,mac_address
    Returns {mac: {"chain": [rows with a rate_selection mark], "best": row}}."""
    text = text.strip()
    if not text or "," not in text:
        return None
    rows = list(csv.DictReader(io.StringIO(text)))
    peers = {}
    for r in rows:
        r = {(k or "").strip(): (v or "").strip() for k, v in r.items()}
        mac = r.get("mac_address") or "?"
        def f(k):
            return num(r.get(k))
        row = {"bw": r.get("bandwidth"), "gi": r.get("guard"), "mcs": r.get("mcs"),
               "sel": r.get("rate_selection"), "prob": f("probability"),
               "avg_tp": f("average_throughput"), "max_tp": f("max_throughput"),
               "attempts": f("total_attempts"), "success": f("total_success"),
               "evidence": f("evidence")}
        p = peers.setdefault(mac, {"chain": [], "best": None, "rows": 0})
        p["rows"] += 1
        if row["sel"] and row["sel"] not in ("0", "-", "none"):
            p["chain"].append(row)
        if row["avg_tp"] is not None and (p["best"] is None or row["avg_tp"] > (p["best"]["avg_tp"] or 0)):
            p["best"] = row
    return peers or None


def s1g_rate(bw, mcs, sgi=False):
    t = S1G_RATES.get(bw)
    if t is None or mcs is None or not 0 <= mcs < len(t):
        return None
    return round(t[mcs] * (10 / 9 if sgi else 1), 3)


def thermal_noise(bw_mhz, nf_db=6.0):
    return -174.0 + 10 * math.log10(bw_mhz * 1e6) + nf_db


# ------------------------------------------------------------------ collector
# One shell per network namespace per tick lists every Morse interface and dumps
# what we need, so a tick is a handful of processes, not dozens of Python forks.
NS_SCRIPT = r"""
for d in /sys/class/net/*; do
  IF=${d##*/}
  drv=$(readlink "$d/device/driver" 2>/dev/null) || continue
  case "$drv" in *morse*) ;; *) continue ;; esac
  echo "@@IF $IF"
  echo "@@drv ${drv##*/}"
  echo "@@usb $(basename "$(readlink -f "$d/device")")"
  echo "@@mac $(cat "$d/address")"
  echo "@@oper $(cat "$d/operstate")"
  s=$d/statistics
  echo "@@stats $(cat $s/rx_bytes $s/tx_bytes $s/rx_packets $s/tx_packets $s/rx_errors $s/tx_errors $s/rx_dropped $s/tx_dropped | tr '\n' ' ')"
  echo "@@ip $(ip -o -4 addr show dev "$IF" | awk '{print $4}' | tr '\n' ' ')"
  echo "@@info"; iw dev "$IF" info 2>/dev/null
  echo "@@sta"; iw dev "$IF" station dump 2>/dev/null
  echo "@@link"; iw dev "$IF" link 2>/dev/null
  echo "@@survey"; iw dev "$IF" survey dump 2>/dev/null
done
"""


def split_ns_dump(text):
    out, cur, sec = {}, None, None
    for line in text.splitlines():
        if line.startswith("@@IF "):
            cur = {"if": line[5:].strip(), "_sec": {}}
            out[cur["if"]] = cur
            sec = None
        elif cur is None:
            continue
        elif line.startswith("@@") and " " in line and line[2:line.index(" ")] in (
                "drv", "usb", "mac", "oper", "stats", "ip"):
            k, _, v = line[2:].partition(" ")
            cur[k] = v.strip()
            sec = None
        elif line.startswith("@@"):
            sec = line[2:].strip()
            cur["_sec"][sec] = []
        elif sec:
            cur["_sec"][sec].append(line)
    return out


class Collector:
    def __init__(self, args):
        self.args = args
        self.root = os.geteuid() == 0
        self.lock = threading.Lock()
        self.apply_lock = threading.Lock()
        self.status = {}
        self.prev = {}              # key -> (t, counters) for rate deltas
        self.hist = collections.defaultdict(lambda: collections.deque(maxlen=args.history))
        self.sys_hist = collections.deque(maxlen=args.history)
        self.events = collections.deque(maxlen=200)   # failover + link events
        self.klog = collections.deque(maxlen=60)
        self.klog_seen = 0
        self.freq_shift = {}        # usb interface (1-1.3:1.0) -> kHz, from dmesg
        self.slow = {}              # slow-tier cache
        self.slow_t = 0.0
        self.last_active = None
        self.last_state = {}
        self.peer_status = None
        self.conf = self._read_conf()
        self.linkd_ifaces = self._read_linkd_config()
        self.tick_ms = 0.0
        self.timing = {}
        self.last_links = []
        from settings import Settings
        self.settings = Settings(self, run)
        self._journal_history()

    # ---------- config / static
    def _read_conf(self):
        conf = {}
        for line in read(self.args.mimohl_conf).splitlines():
            m = re.match(r'\s*([A-Z0-9_]+)=("?)(.*)\2\s*$', line)
            if m:
                conf[m.group(1)] = m.group(3)
        return conf

    def _read_linkd_config(self):
        """linkd link name -> iface, from its config (status.json has no iface)."""
        m = {}
        path = self.args.linkd_config
        try:
            if path.endswith(".json"):
                with open(path) as f:
                    data = json.load(f)
            else:
                import tomllib   # Python 3.11+
                with open(path, "rb") as f:
                    data = tomllib.load(f)
            for l in data.get("links", []):
                if l.get("name") and l.get("iface"):
                    m[l["name"]] = l["iface"]
        except Exception:
            pass
        m.update(self.args.linkd_map)
        return m

    def _journal_history(self):
        """Seed failover history from linkd's journal (switch lines)."""
        if not shutil.which("journalctl", path=ENV["PATH"]):
            return
        out = run(["journalctl", "-u", "mmhl-failover", "--since", "-24h", "-o",
                   "short-unix", "-g", "switch ", "--no-pager", "-q"], timeout=5)
        for line in out.splitlines()[-50:]:
            m = re.match(r"([\d.]+) \S+ \S+: .*switch (\S+) -> (\S+): (.*)", line)
            if m:
                self.events.append({"t": float(m.group(1)), "kind": "failover",
                                    "from": m.group(2), "to": m.group(3),
                                    "reason": m.group(4), "src": "linkd journal"})

    # ---------- per tick
    def namespaces(self):
        if not self.root:
            return [None]
        names = [l.split()[0] for l in run(["ip", "netns", "list"]).splitlines() if l.strip()]
        return [None] + names

    def rate(self, key, now, vals):
        """Per-second deltas of monotonically increasing counters."""
        p = self.prev.get(key)
        self.prev[key] = (now, vals)
        if not p:
            return None
        dt = now - p[0]
        if dt <= 0:
            return None
        return [max(0.0, (a - b)) / dt if a is not None and b is not None else None
                for a, b in zip(vals, p[1])]

    def collect_links(self, now):
        links = []
        for ns in self.namespaces():
            text = run(["sh", "-c", NS_SCRIPT], timeout=6, ns=ns)
            for name, d in split_ns_dump(text).items():
                links.append(self.build_link(now, ns, d))
        return links

    def build_link(self, now, ns, d):
        sec = d["_sec"]
        info = parse_iw_info("\n".join(sec.get("info", [])))
        peers = parse_station_dump("\n".join(sec.get("sta", [])))
        link = parse_link("\n".join(sec.get("link", [])))
        survey = parse_survey("\n".join(sec.get("survey", [])))
        st = [num(x) for x in d.get("stats", "").split()] + [None] * 8
        key = (ns or "", d["if"])
        L = {
            "id": (ns + "/" if ns else "") + d["if"], "if": d["if"], "ns": ns,
            "driver": d.get("drv"), "usb": d.get("usb"), "mac": d.get("mac"),
            "oper": d.get("oper"), "ip": d.get("ip", "").split(),
            "mode": {"AP": "AP", "managed": "STA"}.get(info.get("type"), info.get("type")),
            "phy": info.get("phy"), "ssid": info.get("ssid") or (link or {}).get("ssid"),
            "txpower_dbm": info.get("txpower_dbm"),
            # The Morse driver shows S1G channels to mac80211 as 5 GHz stand-ins
            # (e.g. 5180 MHz, width 160); only morse_cli gives the real S1G channel.
            "freq_mhz": next((f for f in (info.get("freq_mhz"), (link or {}).get("freq_mhz"),
                              (survey or {}).get("freq_mhz")) if f and f < 2000), None),
            "width_mhz": info.get("width_mhz") if (info.get("freq_mhz") or 0) < 2000 else None,
            "channel_line": info.get("channel_line"),
            "counters": {"rx_bytes": st[0], "tx_bytes": st[1], "rx_errors": st[4],
                         "tx_errors": st[5], "rx_dropped": st[6], "tx_dropped": st[7]},
        }
        r = self.rate(key + ("if",), now, st[:4])
        if r:
            L["rx_mbps"] = r[0] * 8 / 1e6 if r[0] is not None else None
            L["tx_mbps"] = r[1] * 8 / 1e6 if r[1] is not None else None
            L["rx_pps"], L["tx_pps"] = r[2], r[3]

        # morse_cli/debugfs slow tier fills these in
        mc = self.slow.get("chan", {}).get(key) or {}
        if mc:
            L["freq_mhz"] = mc.get("channel_frequency", 0) / 1000 or L["freq_mhz"]
            L["width_mhz"] = mc.get("channel_op_bw") or L["width_mhz"]
            L["primary_bw_mhz"] = mc.get("channel_primary_bw")
            L["primary_index"] = mc.get("channel_index")
        L["s1g_channel"] = s1g_channel(L["freq_mhz"], L["width_mhz"])
        m = re.match(re.escape(self.conf.get("IF_PREFIX", "hl")) + r"(\d)$", L["if"])
        if m and self.conf.get("RADIO" + m.group(1)):
            L["plan"] = self.conf["RADIO" + m.group(1)]       # "<BW MHz> <channel>"

        # peers: AP side from station dump, STA side from station dump (+link)
        out_peers = []
        for p in peers:
            pk = key + ("sta", p["mac"])
            r = self.rate(pk, now, [p.get("tx_packets"), p.get("tx_retries"),
                                    p.get("tx_failed"), p.get("rx_bytes"), p.get("tx_bytes")])
            tb = p.get("tx_bitrate") or {}
            rb = p.get("rx_bitrate") or {}
            q = {
                "mac": p["mac"],
                "rssi_dbm": p.get("signal_avg") if p.get("signal_avg") is not None else p.get("signal"),
                "rssi_last_dbm": p.get("signal"),
                "beacon_rssi_dbm": p.get("beacon_signal_avg"),
                "ack_rssi_dbm": p.get("last_ack_signal"),
                "tx_rate": tb, "rx_rate": rb,
                "tx_mcs": tb.get("mcs"), "rx_mcs": rb.get("mcs"),
                "inactive_ms": p.get("inactive_time"),
                "connected_s": p.get("connected_time"),
                "expected_mbps": p.get("expected_throughput"),
                "tx_retries": p.get("tx_retries"), "tx_failed": p.get("tx_failed"),
                "tx_packets": p.get("tx_packets"),
            }
            if r and r[0]:
                q["retry_ratio"] = (r[1] or 0) / r[0] if r[1] is not None else None
                q["per"] = (r[2] or 0) / r[0] if r[2] is not None else None
            elif r is not None:
                q["retry_ratio"] = q["per"] = None
            if r:
                q["rx_mbps"] = r[3] * 8 / 1e6 if r[3] is not None else None
                q["tx_mbps"] = r[4] * 8 / 1e6 if r[4] is not None else None
            out_peers.append(q)
        if link and link.get("mac") and not any(q["mac"] == link["mac"] for q in out_peers):
            tb = link.get("tx_bitrate") or {}
            out_peers.append({"mac": link["mac"], "rssi_dbm": link.get("signal"),
                              "tx_rate": tb, "tx_mcs": tb.get("mcs"),
                              "rx_rate": link.get("rx_bitrate") or {},
                              "rx_mcs": (link.get("rx_bitrate") or {}).get("mcs")})
        L["peers"] = out_peers
        L["associated"] = bool(out_peers) if L["mode"] in ("AP", "STA") else None

        L["_survey_noise"] = (survey or {}).get("noise_dbm")
        if survey:
            busy, act, tx = survey.get("busy_time_ms"), survey.get("active_time_ms"), survey.get("transmit_time_ms")
            r = self.rate(key + ("survey",), now, [act, busy, tx])
            if r and r[0]:
                L["busy_ratio"] = min(1.0, (r[1] or 0) / r[0]) if r[1] is not None else None
                if r[2] is not None and r[1] is not None:
                    L["busy_others_ratio"] = max(0.0, min(1.0, (r[1] - r[2]) / r[0]))

        # headline numbers from the primary peer (most recently active)
        main = None
        if out_peers:
            main = min(out_peers, key=lambda q: q.get("inactive_ms") if q.get("inactive_ms") is not None else 1e9)
        L["peer"] = main
        if main:
            L["rssi_dbm"] = main.get("rssi_dbm")
            L["tx_mcs"], L["rx_mcs"] = main.get("tx_mcs"), main.get("rx_mcs")
            mm = (self.slow.get("mmrc", {}).get(info.get("phy")) or {}).get(main["mac"])
            if mm:
                L["mmrc"] = mm

        # linkd overlay
        ld = (self.slow.get("linkd") or {}).get("links", {})
        for lname, v in ld.items():
            smp = v.get("sample", {})
            if L["ns"]:
                continue
            if smp.get("extra", {}).get("iface") == L["if"] or lname == L["if"] or \
                    self.linkd_ifaces.get(lname) == L["if"]:
                L["linkd"] = {"name": lname, **v.get("score", {}),
                              "loss_ratio": smp.get("loss_ratio"), "rtt_ms": smp.get("rtt_ms")}
        return L

    # ---------- slow tier (every --slow seconds)
    def collect_slow(self, now, links):
        s = {}
        parts, mark = {}, [time.monotonic()]

        def lap(name):
            t = time.monotonic()
            parts[name] = round((t - mark[0]) * 1000)
            mark[0] = t
        s["_parts"] = parts
        s["throttled"] = parse_throttled(run(["vcgencmd", "get_throttled"]))
        t = read("/sys/class/thermal/thermal_zone0/temp").strip()
        s["temp_c"] = round(int(t) / 1000, 1) if t.isdigit() else None
        v = re.search(r"volt=([\d.]+)", run(["vcgencmd", "measure_volts", "core"]))
        s["core_v"] = float(v.group(1)) if v else None
        s["load"] = read("/proc/loadavg").split()[:3]
        mem = dict(re.findall(r"(\w+):\s+(\d+)", read("/proc/meminfo")))
        if mem:
            s["mem_used_pct"] = round(100 * (1 - int(mem["MemAvailable"]) / int(mem["MemTotal"])), 1)
        s["uptime_s"] = num(read("/proc/uptime").split(" ")[0])
        s["hostname"] = read("/proc/sys/kernel/hostname").strip()
        s["kernel"] = os.uname().release
        # USB / driver
        usb = []
        for dev in (os.listdir("/sys/bus/usb/devices") if os.path.isdir("/sys/bus/usb/devices") else []):
            p = "/sys/bus/usb/devices/" + dev
            if read(p + "/idVendor").strip() == "325b":
                usb.append({"port": dev, "product": read(p + "/idProduct").strip(),
                            "speed": read(p + "/speed").strip(),
                            "serial": read(p + "/serial").strip()})
        s["usb_morse"] = sorted(usb, key=lambda u: u["port"])
        s["morse_loaded"] = os.path.isdir("/sys/module/morse")
        s["morse_version"] = read("/sys/module/morse/version").strip() or None
        s["morse_refcnt"] = read("/sys/module/morse/refcnt").strip() or None
        s["phys"] = sorted(os.listdir("/sys/class/ieee80211")) if os.path.isdir("/sys/class/ieee80211") else []
        # services / mode
        svc = {}
        units = ("mmhl-failover", "soak4", "hostapd_s1g", "wpa_supplicant_s1g")
        states = run(["systemctl", "is-active"] + [u + ".service" for u in units]).split()
        for u, st in zip(units, states + ["?"] * len(units)):
            svc[u] = st
        for line in run(["systemctl", "list-units", "--no-legend", "--plain", "mimohl-radio@*"]).splitlines():
            parts = line.split()
            if parts:
                svc[parts[0].replace(".service", "")] = parts[2] if len(parts) > 2 else "?"
        s["services"] = svc
        lap("pi+services")
        s["procs"] = [l for l in run(["pgrep", "-af", "soak4|iperf3|hostapd|wpa_supplicant|mmhl_failover"]).splitlines()
                      if "pgrep" not in l][:20]
        # linkd
        try:
            with open(self.args.linkd_status) as f:
                ld = json.load(f)
            ld["_age_s"] = round(time.time() - os.path.getmtime(self.args.linkd_status), 1)
            s["linkd"] = ld
        except (OSError, ValueError):
            s["linkd"] = None
        # WireGuard
        s["wg"] = self.collect_wg(now)
        lap("linkd+wg")
        if self.root:
            s["chan"] = {}
            for L in links:
                out = run(["morse_cli", "-i", L["if"], "channel", "-j"], timeout=3, ns=L["ns"])
                try:
                    s["chan"][(L["ns"] or "", L["if"])] = json.loads(out)
                except ValueError:
                    pass
            lap("morse_cli channel")
            s["mmrc"] = {}
            for L in links:
                if not L.get("phy"):
                    continue
                txt = read("/sys/kernel/debug/ieee80211/%s/morse/mmrc_table_csv" % L["phy"])
                mm = parse_mmrc_csv(txt)
                if mm:
                    s["mmrc"][L["phy"]] = mm
            lap("debugfs")
            self.collect_klog()
            lap("dmesg")
        return s

    def collect_wg(self, now):
        out = run(["wg", "show", "all", "dump"]) if self.root else ""
        res = []
        for line in out.splitlines():
            f = line.split("\t")
            if len(f) == 9:     # peer line: if pub psk endpoint allowed hs rx tx ka
                ep = f[3]
                host = ep.rsplit(":", 1)[0].strip("[]") if ep != "(none)" else None
                dev = None
                if host:
                    m = re.search(r"dev (\S+)", run(["ip", "route", "get", host]))
                    dev = m.group(1) if m else None
                rx, tx = num(f[5]), num(f[6])
                r = self.rate(("wg", f[0], f[1]), now, [rx, tx])
                res.append({"iface": f[0], "endpoint": ep, "endpoint_dev": dev,
                            "handshake_age_s": (time.time() - int(f[4])) if f[4] not in ("0", "") else None,
                            "rx_mbps": r[0] * 8 / 1e6 if r and r[0] is not None else None,
                            "tx_mbps": r[1] * 8 / 1e6 if r and r[1] is not None else None})
        return res

    def collect_klog(self):
        out = run(["dmesg", "--time-format", "iso", "--nopager"], timeout=3)
        lines = out.splitlines()
        if len(lines) < self.klog_seen:   # ring wrapped / cleared
            self.klog_seen = 0
        for l in lines[self.klog_seen:]:
            m = SHIFT_RE.search(l)
            if m:
                self.freq_shift[m.group(1)] = int(m.group(2))
            if PARAM_DUMP_RE.search(l):      # driver prints every module param at probe
                continue
            if KLOG_RE.search(l):
                self.klog.append({"line": l[:300], "bad": bool(KLOG_BAD.search(l))})
        self.klog_seen = len(lines)

    # ---------- assemble
    def tick(self):
        t0 = time.monotonic()
        now = time.time()
        links = self.collect_links(now)
        self.last_links = links     # the slow thread works from these
        links = [self.build_link_refresh(L) for L in links]
        for L in links:
            self.finish(L)
        self.pair_links(links)
        active, active_src = self.find_active(links)
        for L in links:
            L["role"] = "active" if L["id"] == active else ("standby" if L.get("associated") else "down")
        self.track_events(now, links, active, active_src)
        system = self.system_view(now, links, active, active_src)
        for L in links:
            self.hist[L["id"]].append([round(now, 1), L.get("rssi_dbm"), L.get("est_mbps"),
                                       round((L.get("rx_mbps") or 0) + (L.get("tx_mbps") or 0), 3),
                                       L.get("tx_mcs"), L.get("snr_db")])
        self.sys_hist.append([round(now, 1), system.get("est_mbps"), system.get("measured_mbps")])
        self.tick_ms = round((time.monotonic() - t0) * 1000)
        self.timing["fast_ms"] = self.tick_ms
        slow = {k: v for k, v in self.slow.items() if k not in ("chan", "mmrc", "linkd")}
        st = {
            "version": VERSION, "time": now, "root": self.root, "tick_ms": self.tick_ms,
            "timing": dict(self.timing),
            "interval_s": self.args.interval, "host": slow.get("hostname"),
            "conf": {k: self.conf.get(k) for k in ("ROLE", "COUNTRY", "IF_PREFIX", "RADIO0", "RADIO1", "RADIO2", "RADIO3") if k in self.conf},
            "system": system, "pi": slow, "links": links,
            "linkd": self.slow.get("linkd"),
            "events": list(self.events)[-50:], "klog": list(self.klog)[-30:],
            "peer": self.peer_summary(),
        }
        with self.lock:
            self.status = st

    def shift_khz(self, L):
        if L.get("usb") in self.freq_shift:
            return self.freq_shift[L["usb"]]
        p = read("/sys/module/morse/parameters/s1g_freq_shift").strip()
        if re.fullmatch(r"[+-]?\d+", p or "x"):
            return int(p) or None
        for kv in re.split(r"[,; ]+", p or ""):
            mac, _, v = kv.partition("=")
            if mac.lower() == (L.get("mac") or "").lower() and re.fullmatch(r"[+-]?\d+", v):
                return int(v)
        return None

    def finish(self, L):
        """Numbers derived from channel width, which may only be known after the slow tier."""
        sh = self.shift_khz(L)
        if sh and L.get("freq_mhz"):
            # firmware reports the RF frequency; the channel is RF minus the shift
            L["freq_shift_mhz"] = sh / 1000
            L["chan_freq_mhz"] = round(L["freq_mhz"] - sh / 1000, 3)
        L["s1g_channel"] = s1g_channel(L.get("chan_freq_mhz") or L.get("freq_mhz"), L.get("width_mhz"))
        if L.get("_survey_noise") is not None:
            L["noise_dbm"], L["noise_src"] = L.pop("_survey_noise"), "survey"
        else:
            L.pop("_survey_noise", None)
            if L.get("width_mhz"):
                L["noise_dbm"], L["noise_src"] = round(thermal_noise(L["width_mhz"]), 1), "thermal estimate"
        main = L.get("peer")
        if not main:
            return
        if L.get("rssi_dbm") is not None and L.get("noise_dbm") is not None:
            L["snr_db"] = round(L["rssi_dbm"] - L["noise_dbm"], 1)
        tr = main.get("tx_rate") or {}
        # iw reports Morse rates as 5 GHz stand-ins (8 MHz MCS9 SGI shows as
        # "866.7 MBit/s ... 160MHz"), so rebuild the S1G rate from MCS and width.
        bw = L.get("width_mhz") or STANDIN_BW.get(tr.get("bw_mhz")) or tr.get("bw_mhz")
        phy = s1g_rate(bw, tr.get("mcs"), tr.get("sgi"))
        if phy is None and tr.get("mbps") and (tr.get("bw_mhz") or 0) <= 8:
            phy = tr["mbps"]
        L["phy_mbps"] = phy
        if phy:
            per = main.get("per") or 0.0
            L["est_mbps"] = round(phy * self.args.goodput_factor * (1 - min(per, 1.0)), 2)

    def build_link_refresh(self, L):
        """Second pass after the slow tier so the first page already has channel info."""
        mc = self.slow.get("chan", {}).get((L["ns"] or "", L["if"])) or {}
        if mc:
            L["freq_mhz"] = mc.get("channel_frequency", 0) / 1000 or L["freq_mhz"]
            L["width_mhz"] = mc.get("channel_op_bw") or L["width_mhz"]
            L["primary_bw_mhz"] = mc.get("channel_primary_bw")
            L["s1g_channel"] = s1g_channel(L["freq_mhz"], L["width_mhz"])
        return L

    def pair_links(self, links):
        """Attach the far end's view (RSSI of our signal = our power at the far end).
        Far end is either another local interface (soak tests: both ends on one Pi,
        partner in a netns) or a radio on the --peer dashboard."""
        far = {}
        for L in links:
            far[L.get("mac")] = (L, "local")
        ps = self.peer_status
        if ps:
            for L in ps.get("links", []):
                far.setdefault(L.get("mac"), (L, ps.get("host") or "peer"))
        for L in links:
            p = L.get("peer")
            if not p:
                continue
            f = far.get(p.get("mac"))
            if not f:
                continue
            F, where = f
            fp = next((q for q in F.get("peers", []) if q.get("mac") == L.get("mac")), None)
            L["far"] = {"id": F.get("id"), "where": where, "mode": F.get("mode"),
                        "rssi_dbm": fp.get("rssi_dbm") if fp else None,
                        "tx_mcs": fp.get("tx_mcs") if fp else None,
                        "txpower_dbm": F.get("txpower_dbm"), "noise_dbm": F.get("noise_dbm")}

    def find_active(self, links):
        ld = self.slow.get("linkd")
        if ld and ld.get("active") and (ld.get("_age_s") or 0) < 10:
            name = ld["active"]
            for L in links:
                if (L.get("linkd") or {}).get("name") == name:
                    return L["id"], "linkd"
        for w in self.slow.get("wg") or []:
            if w.get("endpoint_dev"):
                for L in links:
                    if L["if"] == w["endpoint_dev"] and not L["ns"]:
                        return L["id"], "wireguard endpoint"
        # heuristic: the radio moving the most traffic
        best, rate = None, 0.05
        for L in links:
            r = (L.get("rx_mbps") or 0) + (L.get("tx_mbps") or 0)
            if r > rate and not L["ns"]:
                best, rate = L["id"], r
        return best, ("busiest radio (no linkd/WireGuard)" if best else None)

    def track_events(self, now, links, active, src):
        if active != self.last_active and (active or self.last_active):
            if src != "linkd" or not any(e["src"] == "linkd journal" and abs(e["t"] - now) < 5 for e in self.events):
                reason = ((self.slow.get("linkd") or {}).get("reason") if src == "linkd" else src) or ""
                if self.last_active is not None or self.events:
                    self.events.append({"t": now, "kind": "failover", "from": self.last_active,
                                        "to": active, "reason": reason, "src": "dashboard"})
            self.last_active = active
        for L in links:
            st = "up" if L.get("associated") else ("no peer" if L.get("oper") == "up" else L.get("oper"))
            old = self.last_state.get(L["id"])
            if old is not None and old != st:
                self.events.append({"t": now, "kind": "link", "link": L["id"], "from": old, "to": st,
                                    "src": "dashboard"})
            self.last_state[L["id"]] = st
        gone = set(self.last_state) - {L["id"] for L in links}
        for g in gone:
            self.events.append({"t": now, "kind": "link", "link": g, "from": self.last_state.pop(g),
                                "to": "interface gone", "src": "dashboard"})

    def system_view(self, now, links, active, src):
        act = next((L for L in links if L["id"] == active), None)
        usable = sorted([L for L in links if L.get("associated") and L.get("est_mbps")],
                        key=lambda L: -L["est_mbps"])
        wg = self.slow.get("wg") or []
        if wg:
            meas = sum((w.get("rx_mbps") or 0) + (w.get("tx_mbps") or 0) for w in wg)
            meas_src = "WireGuard"
        else:
            meas = sum((L.get("rx_mbps") or 0) + (L.get("tx_mbps") or 0) for L in links if not L["ns"])
            meas_src = "sum of radios (this namespace)"
        ld = self.slow.get("linkd")
        if ld:
            mode = "linkd failover" + (" (status stale)" if (ld.get("_age_s") or 0) > 10 else "")
        elif any("soak4" in p for p in self.slow.get("procs", [])) or \
                (self.slow.get("services") or {}).get("soak4") == "active":
            mode = "soak test"
        elif wg:
            mode = "WireGuard, no linkd"
        else:
            mode = "radios only (no linkd, no WireGuard)"
        return {
            "mode": mode, "active": active, "active_src": src,
            "active_if": act["if"] if act else None,
            "est_mbps": act.get("est_mbps") if act else None,
            "best_mbps": usable[0]["est_mbps"] if usable else None,
            "backup_mbps": next((L["est_mbps"] for L in usable if L["id"] != active), None),
            "links_up": sum(1 for L in links if L.get("associated")),
            "links_total": len(links),
            "measured_mbps": round(meas, 3), "measured_src": meas_src,
            "floor_mbps": self.args.floor,
        }

    def peer_summary(self):
        ps = self.peer_status
        if not ps:
            return {"url": self.args.peer_url, "ok": False} if self.args.peer_url else None
        pi = ps.get("pi") or {}
        return {"url": self.args.peer_url, "ok": True, "host": ps.get("host"),
                "age_s": round(time.time() - ps.get("time", 0), 1),
                "throttled": pi.get("throttled"), "temp_c": pi.get("temp_c"),
                "links": len(ps.get("links", [])), "mode": (ps.get("system") or {}).get("mode")}

    def fetch_peer(self):
        if not self.args.peer_url:
            return
        try:
            with urllib.request.urlopen(self.args.peer_url + "/api/status?local=1", timeout=1.5) as r:
                self.peer_status = json.loads(r.read().decode())
        except Exception:
            self.peer_status = None

    def slow_loop(self):
        """morse_cli, debugfs, vcgencmd, dmesg and the settings reads run here, so
        a slow command never delays the 2 s radio poll."""
        while not self.status:      # let the first radio poll finish
            time.sleep(0.2)
        while True:
            now = time.time()
            try:
                if now - self.slow_t >= self.args.slow:
                    t0 = time.monotonic()
                    self.slow = self.collect_slow(now, list(self.last_links))
                    self.slow_t = now
                    self.timing["slow_ms"] = round((time.monotonic() - t0) * 1000)
                st = self.settings
                if self.last_links and (now - st.cache_t >= self.args.settings_interval or not st.cache_t):
                    t0 = time.monotonic()
                    st.collect(list(self.last_links), force=True)
                    self.timing["settings_ms"] = round((time.monotonic() - t0) * 1000)
            except Exception as e:
                print("slow poll failed: %s: %s" % (type(e).__name__, e), flush=True)
            time.sleep(1.0)

    def loop(self):
        threading.Thread(target=self.slow_loop, daemon=True).start()
        nxt = time.monotonic()
        while True:
            try:
                self.fetch_peer()
                self.tick()
            except Exception as e:   # never die; show the error on the page
                with self.lock:
                    self.status = dict(self.status, error="%s: %s" % (type(e).__name__, e))
            # Keep the dashboard's share of the CPU small: if a poll took longer than
            # the interval (many radios, slow Pi), wait at least as long as it took.
            nxt = max(nxt + self.args.interval, time.monotonic() + self.tick_ms / 1000)
            time.sleep(max(0.2, nxt - time.monotonic()))

    def snapshot(self, history=True):
        with self.lock:
            st = dict(self.status)
            if history:
                st["history"] = {k: list(v) for k, v in self.hist.items()}
                st["sys_history"] = list(self.sys_hist)
        return st


def s1g_channel(freq_mhz, bw):
    """US S1G channel number from centre frequency: ch = 2*(f - 902)."""
    if not freq_mhz:
        return None
    ch = (freq_mhz - 902.0) * 2
    return int(round(ch)) if abs(ch - round(ch)) < 0.01 and ch > 0 else None


# ------------------------------------------------------------------ http
class Handler(BaseHTTPRequestHandler):
    collector: Collector = None
    server_version = "mmhl-dash/" + VERSION

    def log_message(self, *a):
        pass

    def _send(self, code, body, ctype):
        b = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(b)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
        path = self.path.split("?")[0]
        if path in ("/", "/index.html"):
            self._send(200, read(os.path.join(HERE, "index.html"), "index.html missing"),
                       "text/html; charset=utf-8")
        elif path == "/api/settings":
            with self.collector.lock:
                snap = self.collector.settings.snapshot()
            self._send(200, json.dumps(snap, default=str), "application/json")
        elif path == "/api/status":
            hist = "local=1" not in self.path
            self._send(200, json.dumps(self.collector.snapshot(hist), default=str),
                       "application/json")
        else:
            self._send(404, "not found", "text/plain")

    def do_POST(self):
        from settings import SettingsError
        if self.path.split("?")[0] != "/api/settings":
            return self._send(404, "not found", "text/plain")
        # A custom header and JSON body: a plain cross-site form post cannot send either.
        if self.headers.get("X-Mimohl") != "1" or "json" not in (self.headers.get("Content-Type") or ""):
            return self._send(403, json.dumps({"error": "missing X-Mimohl header"}), "application/json")
        try:
            n = int(self.headers.get("Content-Length") or 0)
            req = json.loads(self.rfile.read(min(n, 65536)).decode() or "{}")
            with self.collector.apply_lock:
                res = self.collector.settings.apply(req)
            self._send(200, json.dumps({"results": res}), "application/json")
        except SettingsError as e:
            self._send(400, json.dumps({"error": str(e)}), "application/json")
        except Exception as e:
            self._send(500, json.dumps({"error": "%s: %s" % (type(e).__name__, e)}), "application/json")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--bind", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=8080)
    ap.add_argument("--interval", type=float, default=2.0, help="fast poll period, s (iw, sysfs)")
    ap.add_argument("--slow", type=float, default=10.0, help="slow poll period, s (morse_cli, debugfs, vcgencmd, dmesg)")
    ap.add_argument("--history", type=int, default=300, help="samples of history kept per link")
    ap.add_argument("--peer", help="far-end dashboard, e.g. 192.168.1.51 or http://host:8080")
    ap.add_argument("--goodput-factor", type=float, default=0.65,
                    help="estimated goodput / PHY rate (8 MHz bench: 22.9 Mbit/s iperf at 32.5 PHY ~ 0.7)")
    ap.add_argument("--floor", type=float, default=1.5, help="throughput floor shown on the page, Mbit/s")
    ap.add_argument("--linkd-status", default="/run/mmhl-failover/status.json")
    ap.add_argument("--linkd-config", default="/etc/mmhl-failover/config.toml",
                    help="linkd config, read for link name -> iface")
    ap.add_argument("--linkd-map", default="", help="override linkd link name -> iface, e.g. 'hl8=hl0,hl4=hl1'")
    ap.add_argument("--mimohl-conf", default="/etc/mimohl/mimohl.conf")
    ap.add_argument("--allow-config", action="store_true",
                    help="enable the settings panel's Apply buttons (needs root). Off by default: read-only")
    ap.add_argument("--settings-interval", type=float, default=30.0,
                    help="how often to re-read per-dongle settings, s")
    ap.add_argument("--demo", action="store_true", help="fake radios (for trying the page off the Pi)")
    ap.add_argument("--once", action="store_true", help="collect twice, print JSON, exit")
    a = ap.parse_args(argv)
    a.linkd_map = dict(kv.split("=", 1) for kv in a.linkd_map.split(",") if "=" in kv)
    a.peer_url = None
    if a.peer:
        a.peer_url = a.peer if a.peer.startswith("http") else \
            "http://" + (a.peer if ":" in a.peer else "%s:%d" % (a.peer, a.port))
        a.peer_url = a.peer_url.rstrip("/")

    if a.demo:
        from demo import DemoCollector   # noqa: E402  (only for --demo)
        col = DemoCollector(a)
    else:
        col = Collector(a)
    if a.once:
        col.tick()
        col.slow = col.collect_slow(time.time(), col.last_links)
        col.settings.collect(col.last_links, force=True)
        time.sleep(min(a.interval, 2))
        col.tick()
        json.dump(col.snapshot(False), sys.stdout, indent=1, default=str)
        print()
        return 0
    threading.Thread(target=col.loop, daemon=True).start()
    Handler.collector = col
    srv = ThreadingHTTPServer((a.bind, a.port), Handler)
    srv.daemon_threads = True
    print("mmhl-dash %s on http://%s:%d/ (root=%s, settings %s)" % (
        VERSION, a.bind, a.port, os.geteuid() == 0, "CHANGEABLE" if a.allow_config else "read-only"),
          flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
