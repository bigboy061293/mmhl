"""Fake radios for `mmhl_dash.py --demo`: try the page without a Pi.

Feeds synthetic `iw` text through the real parsers. A jammer sweeps across the
channels so the active link, failover history and graphs all move.
"""

import math
import random
import time

import os
import tempfile

from mmhl_dash import Collector, parse_mmrc_csv, s1g_rate, split_ns_dump
from settings import Settings, read_conf

DEMO_CONF = """# demo mimohl.conf
COUNTRY=US
ROLE=ap
IF_PREFIX=hl
SSID_BASE=mimohl
RADIO0="8 44"
RADIO1="4 24"
RADIO2="2 10"
RADIO3="1 5"
TXPOWER0="10"
TXPOWER1="5"
"""


class DemoSettings(Settings):
    """Pretends to run commands: keeps the radio state in memory."""

    def __init__(self, c):
        super().__init__(c, self.fake_run)
        self.state = {r[0]: {"tx": [10, 5, 10, 10][i], "ps": "off", "rts": "off", "rs": 7, "rl": 4,
                             "duty": 100.0, "bl": 15, "ack": 300} for i, r in enumerate(RADIOS)}
        self.phy2if = {"phy%d" % (13 + i): r[0] for i, r in enumerate(RADIOS)}

    def fake_run(self, cmd, timeout=3.0, ns=None):
        if cmd[:2] == ["iw", "dev"]:
            st = self.state.get(cmd[2], {})
            if cmd[3:] == ["get", "power_save"]:
                return "Power save: %s\n" % st.get("ps", "off")
        if cmd[:2] == ["iw", "phy"]:
            st = self.state.get(self.phy2if.get(cmd[2]), {})
            return "\tRetry short limit: %d\n\tRetry long limit: %d\n%s" % (
                st.get("rs", 7), st.get("rl", 4), "\tRTS threshold: %s\n" % st["rts"] if st.get("rts") != "off" else "")
        if cmd[0] == "morse_cli":
            st = self.state.get(cmd[2], {})
            if cmd[3] == "duty_cycle":
                return "Mode: spread\nConfigured duty cycle: %.2f%%\n" % st.get("duty", 100)
            if cmd[3] == "get":
                return "%s: %d \n" % (cmd[4], st.get({"beacon_loss_count": "bl", "ack_timeout_adjust": "ack"}[cmd[4]], 0))
        return ""

    def read_file(self, path):
        if path.endswith("mmrc_table_csv"):
            ifn = self.phy2if.get(path.split("/")[-3])
            r = next(x for x in RADIOS if x[0] == ifn)
            out = "bandwidth,guard,evidence,rate_selection,mcs,ss,index,airtime,max_throughput,average_throughput,probability,last_retry,last_success,last_attempts,total_success,total_attempts,mpdu_success,mpdu_attempts,ampdu_attempts,ampdu_success,ampdu_evidence,ampdu_prob,mac_address\n"
            i = 0
            for mcs in range(10 if r[1] != 2 else 9):
                for gi in ("LGI", "SGI"):
                    out += "%dMHz,%s,0,,%d,1,%d,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,18:9b:a5:19:20:%02x\n" % (
                        r[1], gi, mcs, i, RADIOS.index(r))
                    i += 1
            return out
        if "/sys/module/morse/parameters/" in path:
            return {"country": "US", "bcf": "bcf_mf15457.bin", "mcs10_mode": "0", "mcs_mask": "1023",
                    "enable_sgi_rc": "Y", "enable_fixed_rate": "N", "fixed_mcs": "4", "fixed_bw": "2",
                    "enable_ps": "N", "enable_watchdog": "Y", "max_txq_len": "32"}.get(path.rsplit("/", 1)[1], "")
        return ""

    def write_file(self, path, value):
        return True, ""

    def exec(self, cmd, ns=None, timeout=5):
        if cmd[:2] == ["iw", "dev"] and cmd[3:5] == ["set", "txpower"]:
            self.state[cmd[2]]["tx"] = int(cmd[6]) // 100 if cmd[5] == "fixed" else 22
        elif cmd[:2] == ["iw", "dev"] and cmd[3:5] == ["set", "power_save"]:
            self.state[cmd[2]]["ps"] = cmd[5]
        elif cmd[:2] == ["iw", "phy"]:
            st = self.state[self.phy2if[cmd[2]]]
            if cmd[4] == "rts":
                st["rts"] = cmd[5]
            else:
                a = dict(zip(cmd[5::2], cmd[6::2]))
                st["rs"] = int(a.get("short", st["rs"]))
                st["rl"] = int(a.get("long", st["rl"]))
        elif cmd[0] == "morse_cli" and cmd[3] == "duty_cycle":
            self.state[cmd[2]]["duty"] = 100.0 if cmd[4] == "disable" else float(cmd[5])
        elif cmd[0] == "morse_cli" and cmd[3] == "set":
            self.state[cmd[2]][{"beacon_loss_count": "bl", "ack_timeout_adjust": "ack"}[cmd[4]]] = int(cmd[5])
        return True, "(demo) " + " ".join(cmd)

RADIOS = [  # if, bw, freq MHz, base rssi, mac
    ("hl0", 8, 924.0, -62, "18:9b:a5:19:10:00"),
    ("hl1", 4, 914.0, -60, "18:9b:a5:19:10:07"),
    ("hl2", 2, 907.0, -58, "18:9b:a5:19:10:23"),
    ("hl3", 1, 904.5, -57, "18:9b:a5:19:10:4e"),
]
MCS_SNR = [2, 5, 8, 11, 15, 18, 20, 22, 26, 29]


class DemoCollector(Collector):
    def __init__(self, args):
        self.t0 = time.time()
        self.ctr = {r[0]: [0, 0, 0, 0, 0, 0] for r in RADIOS}
        self.active = "link8"
        fd, args.mimohl_conf = tempfile.mkstemp(prefix="mimohl-demo-", suffix=".conf")
        with os.fdopen(fd, "w") as f:
            f.write(DEMO_CONF)
        super().__init__(args)
        self.root = True
        self.conf = read_conf(args.mimohl_conf)
        self.settings = DemoSettings(self)

    def _journal_history(self):
        pass

    def jam(self, i, now):
        """Jammer sits 40 s on each channel, then rests 40 s."""
        k = int((now - self.t0) // 40) % 8
        return 25.0 if k < 4 and k == i else 0.0

    def collect_links(self, now):
        out = []
        for i, (ifn, bw, f, rssi0, mac) in enumerate(RADIOS):
            noise = -174 + 10 * math.log10(bw * 1e6) + 6 + self.jam(i, now) + random.gauss(0, 0.7)
            rssi = rssi0 + random.gauss(0, 1.5)
            snr = rssi - noise
            mcs = max([m for m, t in enumerate(MCS_SNR) if snr >= t] or [0])
            if bw == 2:
                mcs = min(mcs, 8)
            assoc = snr > 0
            fail = 0.6 if self.jam(i, now) else 0.01
            c = self.ctr[ifn]
            busy_rate = (8.0 if self.active == "link%d" % bw else 0.02) if assoc else 0
            c[0] += int(busy_rate * 1e6 / 8 * 2 * 0.3)
            c[1] += int(busy_rate * 1e6 / 8 * 2 * 0.7)
            c[2] += 400
            c[3] += int(400 * (1 + fail))
            c[4] += int(400 * fail)
            c[5] += int(400 * fail * 0.2)
            peer = "18:9b:a5:19:20:%02x" % i
            sta = ""
            if assoc:
                sta = ("Station %s (on %s)\n\tinactive time:\t%d ms\n\trx bytes:\t%d\n\ttx bytes:\t%d\n"
                       "\ttx packets:\t%d\n\ttx retries:\t%d\n\ttx failed:\t%d\n"
                       "\tsignal:  \t%d dBm\n\tsignal avg:\t%d dBm\n"
                       "\ttx bitrate:\t%.1f MBit/s MCS %d %dMHz NSS 1\n"
                       "\trx bitrate:\t%.1f MBit/s MCS %d %dMHz NSS 1\n"
                       "\tauthorized:\tyes\n\tassociated:\tyes\n\tconnected time:\t%d seconds\n") % (
                    peer, ifn, random.randint(0, 80), c[0], c[1], c[2], c[4], c[5],
                    rssi, rssi, 0, mcs, bw, 0, max(0, mcs - 1), bw, now - self.t0)
            text = ("@@IF %s\n@@drv morse_usb\n@@usb 1-1.%d:1.0\n@@mac %s\n@@oper up\n"
                    "@@stats %d %d %d %d 0 0 0 0\n@@ip 10.4%d.0.1/24\n@@info\nInterface %s\n"
                    "\ttype AP\n\twiphy %d\n\ttxpower %d.00 dBm\n@@sta\n%s@@link\n@@survey\n") % (
                ifn, i + 1, mac, c[0], c[1], c[2], c[2], i, ifn, 13 + i,
                self.settings.state[ifn]["tx"] if hasattr(self, "settings") and hasattr(self.settings, "state") else 10, sta)
            for name, d in split_ns_dump(text).items():
                L = self.build_link(now, None, d)
                L["freq_mhz"], L["width_mhz"] = f, bw
                L["s1g_channel"] = int(round((f - 902) * 2))
                # fill the PHY rate from the S1G table (demo writes 0 MBit/s)
                out.append(L)
        return out

    def collect_slow(self, now, links):
        # fake linkd: pick the best link, sticky
        def cap(L):
            if not L.get("associated"):
                return 0
            r = s1g_rate(L["width_mhz"], L.get("tx_mcs")) or 0
            return r * (0.2 if ((L.get("peer") or {}).get("retry_ratio") or 0) > 0.4 else 1)
        ranked = sorted(links, key=lambda L: -cap(L))
        cur = next((L for L in links if "link%d" % (L["width_mhz"] or 0) == self.active), None)
        reason = "steady"
        if cur is None or not cur.get("associated") or ((cur.get("peer") or {}).get("retry_ratio") or 0) > 0.4:
            self.active = "link%d" % ranked[0]["width_mhz"]
            reason = "failover: active link DOWN/DEGRADED"
        ld = {"active": self.active, "reason": reason, "backoff": 1, "_age_s": 0.4, "links": {}}
        for L in links:
            per = ((L.get("peer") or {}).get("retry_ratio") or 0) / 2
            health = "down" if not L.get("associated") else ("degraded" if per > 0.2 else "up")
            ld["links"]["link%d" % L["width_mhz"]] = {
                "score": {"score": round(max(0, 90 - per * 150 - (8 - L["width_mhz"]) * 4), 1),
                          "health": health, "est_goodput_mbps": L.get("est_mbps"),
                          "reasons": ["probe loss %.0f%%" % (per * 100)] if per > 0.2 else []},
                "sample": {"extra": {"iface": L["if"]}, "loss_ratio": per * 0.5,
                           "rtt_ms": 4 + random.random() * 3 + (8 / L["width_mhz"]) * 3}}
        mmrc = {}
        for L in links:
            if L.get("peer"):
                m = L.get("tx_mcs") or 0
                csv = ("bandwidth,guard,evidence,rate_selection,mcs,ss,index,airtime,max_throughput,"
                       "average_throughput,probability,last_retry,last_success,last_attempts,"
                       "total_success,total_attempts,mac_address\n")
                for k, mm in enumerate(range(max(0, m - 2), m + 1)):
                    csv += "%dMHz,LGI,10,%s,%d,1,%d,100,0,%d,%d,0,0,0,10,12,%s\n" % (
                        L["width_mhz"], ["", "prob", "best"][k] if k < 3 else "", mm, mm,
                        (mm + 1) * L["width_mhz"] * 300, 95 - 5 * k, L["peer"]["mac"])
                mmrc[L["phy"]] = parse_mmrc_csv(csv)
        return {
            "throttled": {"raw": "0x50000", "flags": ["under-voltage since boot", "throttled since boot"],
                          "now_bad": False, "ever_bad": True},
            "temp_c": round(52 + 3 * math.sin(now / 60), 1), "core_v": 0.85,
            "load": ["0.21", "0.18", "0.15"], "mem_used_pct": 14.2,
            "uptime_s": now - self.t0 + 2800, "hostname": "mimohl (demo)", "kernel": "6.18.60+rpt-rpi-v8",
            "usb_morse": [{"port": "1-1.%d" % (i + 1), "product": "8100", "speed": "480", "serial": ""}
                          for i in range(4)],
            "morse_loaded": True, "morse_version": None, "morse_refcnt": "0",
            "phys": ["phy0", "phy13", "phy14", "phy15", "phy16"],
            "services": {"mmhl-failover": "active", "soak4": "inactive", "mimohl-radio@hl0": "active",
                         "mimohl-radio@hl1": "active", "mimohl-radio@hl2": "active", "mimohl-radio@hl3": "active"},
            "procs": [], "linkd": ld, "wg": [], "chan": {}, "mmrc": mmrc,
        }

    def collect_wg(self, now):
        return []
