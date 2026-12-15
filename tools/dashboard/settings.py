"""Per-dongle settings for mmhl-dash: read the current values, and (only when
the dashboard runs with --allow-config) change them.

Two kinds of setting:

live   applied at once with iw / morse_cli / the rate-control debugfs file,
       no restart. TX power, fixed or auto rate, duty cycle, RTS threshold,
       retry limits, power save, beacon-loss count, ACK timeout.
radio  written to /etc/mimohl/mimohl.conf as per-radio keys, then
       `systemctl restart mimohl-radio@<if>` regenerates the hostapd_s1g /
       wpa_supplicant_s1g config. Mode (AP/STA), bandwidth, channel, primary
       channel width and index, short GI, beacon interval, DTIM. Only for
       radios that mimohl-radio@ manages (not soak-test radios).

Driver module parameters apply to every dongle at once and need a driver
reload, so they are shown read-only.
"""

from __future__ import annotations

import os
import re
import time

DEBUGFS = "/sys/kernel/debug/ieee80211"

# US S1G channels (docs/research.md 5, driver table s1g_channels_rules.c).
# Centre frequency = 902 + ch/2 MHz. The US BCF disables 902.5/927.5 MHz
# (1 MHz ch 1, 51) and 903/927 MHz (2 MHz ch 2, 50): left out.
US_CHANNELS = {
    1: [c for c in range(3, 50, 2)],
    2: [c for c in range(6, 50, 4)],
    4: [8, 16, 24, 32, 40, 48],
    8: [12, 28, 44],
}

# Global driver parameters worth seeing (all dongles share them).
MODULE_PARAMS = [
    "country", "bcf", "mcs10_mode", "mcs_mask", "enable_sgi_rc", "max_rates",
    "enable_fixed_rate", "fixed_mcs", "fixed_bw", "fixed_ss", "fixed_guard",
    "enable_ps", "enable_dynamic_ps_offload", "enable_twt", "enable_raw",
    "enable_mbssid_ie", "enable_watchdog", "watchdog_interval_secs",
    "enable_airtime_fairness", "enable_bcn_change_seq_monitor", "max_txq_len",
    "tx_queued_lifetime_ms", "tx_status_lifetime_ms", "channelization_scheme",
]

CHIP_PARAMS = {  # morse_cli get/set name -> (min, max, help)
    "beacon_loss_count": (1, 255, "lost beacons before the STA reports beacon loss"),
    "ack_timeout_adjust": (0, 20000, "extra wait for ACK / control responses, us"),
}

RADIO_KEYS = ("RADIO", "ROLE", "PRIM", "PRIMIDX", "SGI", "BEACON_INT", "DTIM", "TXPOWER")


def freq_of(bw, ch):
    return 902.0 + ch / 2.0


class SettingsError(ValueError):
    pass


def _int(v, lo, hi, name):
    try:
        n = int(v)
    except (TypeError, ValueError):
        raise SettingsError("%s: not a whole number" % name)
    if not lo <= n <= hi:
        raise SettingsError("%s: must be %s..%s" % (name, lo, hi))
    return n


def _float(v, lo, hi, name):
    try:
        n = float(v)
    except (TypeError, ValueError):
        raise SettingsError("%s: not a number" % name)
    if not lo <= n <= hi:
        raise SettingsError("%s: must be %s..%s" % (name, lo, hi))
    return n


# ------------------------------------------------------------------ conf file
def read_conf(path):
    conf = {}
    try:
        with open(path) as f:
            for line in f:
                m = re.match(r'\s*([A-Z0-9_]+)=("?)(.*)\2\s*$', line)
                if m:
                    conf[m.group(1)] = m.group(3)
    except OSError:
        pass
    return conf


def write_conf_keys(path, updates):
    """Set KEY="value" lines in a shell-syntax conf, keeping comments and order.
    Keys whose value is None are removed. Keeps one backup (<path>.bak)."""
    try:
        with open(path) as f:
            lines = f.read().splitlines()
    except OSError:
        lines = []
    done = set()
    out = []
    for line in lines:
        m = re.match(r"\s*([A-Z0-9_]+)=", line)
        if m and m.group(1) in updates:
            k = m.group(1)
            done.add(k)
            if updates[k] is not None:
                out.append('%s="%s"' % (k, updates[k]))
            continue
        out.append(line)
    new = [k for k in updates if k not in done and updates[k] is not None]
    if new:
        out.append("")
        out.append("# Per-radio settings written by mmhl-dash %s" % time.strftime("%Y-%m-%d %H:%M"))
        out += ['%s="%s"' % (k, updates[k]) for k in new]
    if os.path.exists(path):
        try:
            with open(path) as f, open(path + ".bak", "w") as b:
                b.write(f.read())
        except OSError:
            pass
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write("\n".join(out) + "\n")
    os.replace(tmp, path)


# ------------------------------------------------------------------ parsers
def parse_phy_info(text):
    d = {}
    m = re.search(r"Retry short limit: (\d+)", text)
    if m:
        d["retry_short"] = int(m.group(1))
    m = re.search(r"Retry long limit: (\d+)", text)
    if m:
        d["retry_long"] = int(m.group(1))
    m = re.search(r"RTS threshold: (\w+)", text)
    d["rts"] = m.group(1) if m else "off"
    m = re.search(r"Fragmentation threshold: (\w+)", text)
    if m:
        d["frag"] = m.group(1)
    return d


def parse_duty(text):
    d = {}
    m = re.search(r"Mode: (\w+)", text)
    if m:
        d["mode"] = m.group(1)
    m = re.search(r"Configured duty cycle: ([\d.]+)%", text)
    if m:
        d["pct"] = float(m.group(1))
        d["enabled"] = d["pct"] < 100.0
    return d


def mmrc_rows(text):
    """All rows of mmrc_table_csv: [{index, mcs, bw, gi, prob, mac}]."""
    import csv
    import io
    rows = []
    for r in csv.DictReader(io.StringIO(text or "")):
        try:
            rows.append({"index": int(r["index"]), "mcs": r["mcs"].strip(),
                         "bw": r["bandwidth"].strip(), "gi": r["guard"].strip(),
                         "prob": r.get("probability", "").strip(),
                         "mac": (r.get("mac_address") or "").strip()})
        except (KeyError, ValueError, AttributeError):
            continue
    return rows


# ------------------------------------------------------------------ manager
class Settings:
    """Mixed into Collector. Needs self.args, self.root, self.events, run()."""

    def __init__(self, collector, run):
        self.c = collector
        self.run = run
        self.cache = {}          # link id -> settings dict
        self.cache_t = 0.0
        self.fixed = {}          # link id -> {"index", "label", "t", "connected_s"}

    # --- command hook (demo overrides) --------------------------------------
    def exec(self, cmd, ns=None, timeout=5):
        """Run a changing command. Returns (ok, output)."""
        import subprocess
        from mmhl_dash import ENV
        if ns:
            cmd = ["ip", "netns", "exec", ns] + cmd
        try:
            p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               timeout=timeout, env=ENV, text=True)
            return p.returncode == 0, p.stdout.strip()[-400:]
        except (OSError, subprocess.SubprocessError) as e:
            return False, str(e)

    def write_file(self, path, value):
        try:
            with open(path, "w") as f:
                f.write(str(value))
            return True, ""
        except OSError as e:
            return False, str(e)

    def read_file(self, path):
        try:
            with open(path) as f:
                return f.read()
        except OSError:
            return ""

    # --- reading ---------------------------------------------------------------
    def radio_index(self, L):
        if L.get("ns"):
            return None
        pre = self.c.conf.get("IF_PREFIX", "hl")
        m = re.match(re.escape(pre) + r"(\d)$", L["if"])
        return m.group(1) if m else None

    def managed(self, L):
        idx = self.radio_index(L)
        if idx is None:
            return False, "not an %s0..3 radio in the main namespace (soak test or unmapped port)" % self.c.conf.get("IF_PREFIX", "hl")
        svc = (self.c.slow.get("services") or {}).get("mimohl-radio@" + L["if"])
        if svc != "active":
            return False, "mimohl-radio@%s is not running (radio set up by another tool)" % L["if"]
        return True, ""

    def read_link(self, L):
        ns, ifn, phy = L.get("ns"), L["if"], L.get("phy")
        s = {"id": L["id"], "if": ifn, "ns": ns, "phy": phy}
        # live values
        s["txpower_dbm"] = L.get("txpower_dbm")
        ps = self.run(["iw", "dev", ifn, "get", "power_save"], ns=ns)
        m = re.search(r"Power save: (\w+)", ps)
        s["power_save"] = m.group(1) if m else None
        if phy:
            s.update(parse_phy_info(self.run(["iw", "phy", phy, "info"], ns=ns, timeout=4)))
        if self.c.root and L.get("oper") != "down":   # morse_cli needs the interface up
            s["duty"] = parse_duty(self.run(["morse_cli", "-i", ifn, "duty_cycle"], ns=ns))
            for p in CHIP_PARAMS:
                out = self.run(["morse_cli", "-i", ifn, "get", p], ns=ns)
                m = re.search(r"%s:\s*(-?\d+)" % p, out)
                s[p] = int(m.group(1)) if m else None
            if phy:
                rows = mmrc_rows(self.read_file("%s/%s/morse/mmrc_table_csv" % (DEBUGFS, phy)))
                peer = (L.get("peer") or {}).get("mac")
                s["rate_rows"] = [r for r in rows if not peer or r["mac"] in ("", peer)][:120]
        # rate mode: fixed until the peer re-associates (driver resets the table)
        fx = self.fixed.get(L["id"])
        con = (L.get("peer") or {}).get("connected_s")
        if fx and con is not None and fx.get("connected_s") is not None and con < fx["connected_s"]:
            self.fixed.pop(L["id"], None)
            fx = None
        s["rate"] = {"mode": "fixed", **fx} if fx else {"mode": "auto"}
        # radio config (persisted in mimohl.conf)
        idx = self.radio_index(L)
        conf = self.c.conf
        if idx is not None:
            bw_ch = (conf.get("RADIO" + idx) or "").split()
            s["conf"] = {
                "bw": int(bw_ch[0]) if len(bw_ch) == 2 else None,
                "ch": int(bw_ch[1]) if len(bw_ch) == 2 else None,
                "role": conf.get("ROLE" + idx) or conf.get("ROLE"),
                "prim": int(conf.get("PRIM" + idx) or (1 if bw_ch[:1] == ["1"] else 2)) if bw_ch else None,
                "primidx": int(conf.get("PRIMIDX" + idx) or 0),
                "sgi": (conf.get("SGI" + idx) or "1") == "1",
                "beacon_int": int(conf.get("BEACON_INT" + idx) or 100),
                "dtim": int(conf.get("DTIM" + idx) or 1),
                "txpower": conf.get("TXPOWER" + idx) or None,
            }
        ok, why = self.managed(L)
        s["radio_editable"], s["radio_why"] = ok, why
        return s

    def collect(self, links, force=False):
        now = time.time()
        if not force and now - self.cache_t < self.c.args.settings_interval and self.cache:
            return self.cache
        self.c.conf = read_conf(self.c.args.mimohl_conf) or self.c.conf
        out = {}
        for L in links:
            try:
                out[L["id"]] = self.read_link(L)
            except Exception as e:  # one bad radio must not hide the rest
                out[L["id"]] = {"id": L["id"], "error": str(e)}
        self.cache, self.cache_t = out, now
        return out

    def module_params(self):
        d = {}
        base = "/sys/module/morse/parameters/"
        for p in MODULE_PARAMS:
            v = self.read_file(base + p).strip()
            if v:
                d[p] = v
        return d

    def snapshot(self):
        return {
            "allow": bool(self.c.args.allow_config) and self.c.root,
            "allow_why": "" if self.c.args.allow_config and self.c.root else
                         ("dashboard started without --allow-config" if self.c.root else "dashboard not running as root"),
            "links": self.cache, "module": self.module_params(),
            "channels": {str(k): [{"ch": c, "freq": freq_of(k, c)} for c in v] for k, v in US_CHANNELS.items()},
            "chip_params": {k: {"min": v[0], "max": v[1], "help": v[2]} for k, v in CHIP_PARAMS.items()},
            "conf_path": self.c.args.mimohl_conf, "country": self.c.conf.get("COUNTRY"),
        }

    # --- applying --------------------------------------------------------------
    def apply(self, req):
        if not (self.c.args.allow_config and self.c.root):
            raise SettingsError("changes are off: start the dashboard as root with --allow-config")
        lid, group, vals = req.get("id"), req.get("group"), req.get("values") or {}
        L = next((x for x in self.c.status.get("links", []) if x["id"] == lid), None)
        if not L:
            raise SettingsError("no radio %r" % lid)
        if group == "live":
            res = self.apply_live(L, vals)
        elif group == "radio":
            res = self.apply_radio(L, vals)
        else:
            raise SettingsError("unknown group %r" % group)
        self.c.events.append({"t": time.time(), "kind": "settings", "link": lid,
                              "from": group, "to": "; ".join("%s: %s" % (k, "ok" if ok else "FAILED " + msg)
                                                            for k, ok, msg in res), "src": "dashboard"})
        print("settings %s %s %s -> %s" % (lid, group, vals, res), flush=True)
        self.cache_t = 0.0      # re-read on next poll
        return [{"what": k, "ok": ok, "msg": msg} for k, ok, msg in res]

    def apply_live(self, L, v):
        ns, ifn, phy = L.get("ns"), L["if"], L.get("phy")
        res = []
        if "txpower" in v:
            tp = v["txpower"]
            idx = self.radio_index(L)
            if tp == "auto":
                ok, msg = self.exec(["iw", "dev", ifn, "set", "txpower", "auto"], ns)
                saved = "auto"
            else:
                dbm = _int(tp, 0, 30, "TX power (dBm)")
                ok, msg = self.exec(["iw", "dev", ifn, "set", "txpower", "fixed", str(dbm * 100)], ns)
                saved = str(dbm)
            # mimohl-radio-run re-applies TXPOWER<n> after association, so keep it in step
            if ok and idx is not None and self.managed(L)[0]:
                write_conf_keys(self.c.args.mimohl_conf, {"TXPOWER" + idx: saved})
                msg = (msg + " saved as TXPOWER%s" % idx).strip()
            res.append(("TX power", ok, msg))
        if "rate" in v:
            r = v["rate"]
            if r == "auto":
                # MMRC only drops a fixed rate when the table is rebuilt at (re)association
                peers = [p["mac"] for p in L.get("peers", [])]
                if L.get("mode") == "AP":
                    oks = [self.exec(["iw", "dev", ifn, "station", "del", m], ns) for m in peers]
                    ok = all(o for o, _ in oks) if oks else True
                    msg = "deauthenticated %d peer(s) to re-associate" % len(oks)
                else:
                    ok, msg = self.exec(["iw", "dev", ifn, "disconnect"], ns)
                    msg = (msg + " disconnected; wpa_supplicant reconnects").strip()
                self.fixed.pop(L["id"], None)
            else:
                if not phy:
                    raise SettingsError("no phy for %s" % ifn)
                index = _int(r, 0, 1000, "rate row")
                rows = mmrc_rows(self.read_file("%s/%s/morse/mmrc_table_csv" % (DEBUGFS, phy)))
                row = next((x for x in rows if x["index"] == index), None)
                if rows and not row:
                    raise SettingsError("rate row %d is not in this radio's rate table" % index)
                ok, msg = self.write_file("%s/%s/morse/fixed_rate" % (DEBUGFS, phy), index)
                label = "MCS %s %s %s" % (row["mcs"], row["bw"], row["gi"]) if row else "row %d" % index
                if ok:
                    self.fixed[L["id"]] = {"index": index, "label": label, "t": time.time(),
                                           "connected_s": (L.get("peer") or {}).get("connected_s")}
                msg = (msg + " fixed to " + label + " for all peers of " + phy).strip()
            res.append(("rate", ok, msg))
        if "duty" in v:
            d = v["duty"]
            if d in ("off", "disable", None, ""):
                ok, msg = self.exec(["morse_cli", "-i", ifn, "duty_cycle", "disable"], ns)
            else:
                pct = _float(d.get("pct") if isinstance(d, dict) else d, 0.01, 100.0, "duty cycle %")
                mode = "1" if isinstance(d, dict) and d.get("mode") == "burst" else "0"
                ok, msg = self.exec(["morse_cli", "-i", ifn, "duty_cycle", "enable", "%.2f" % pct, "-m", mode], ns)
            res.append(("duty cycle", ok, msg))
        if "rts" in v:
            if not phy:
                raise SettingsError("no phy for %s" % ifn)
            val = "off" if v["rts"] in ("off", "", None) else str(_int(v["rts"], 0, 65535, "RTS threshold"))
            res.append(("RTS threshold",) + self.exec(["iw", "phy", phy, "set", "rts", val], ns))
        if "retry_short" in v or "retry_long" in v:
            if not phy:
                raise SettingsError("no phy for %s" % ifn)
            cmd = ["iw", "phy", phy, "set", "retry"]
            if "retry_short" in v:
                cmd += ["short", str(_int(v["retry_short"], 1, 255, "short retry limit"))]
            if "retry_long" in v:
                cmd += ["long", str(_int(v["retry_long"], 1, 255, "long retry limit"))]
            res.append(("retry limits",) + self.exec(cmd, ns))
        if "power_save" in v:
            ps = v["power_save"]
            if ps not in ("on", "off"):
                raise SettingsError("power save: on or off")
            res.append(("power save",) + self.exec(["iw", "dev", ifn, "set", "power_save", ps], ns))
        for p, (lo, hi, _) in CHIP_PARAMS.items():
            if p in v:
                n = _int(v[p], lo, hi, p)
                res.append((p,) + self.exec(["morse_cli", "-i", ifn, "set", p, str(n)], ns))
        if not res:
            raise SettingsError("nothing to change")
        return res

    def apply_radio(self, L, v):
        ok, why = self.managed(L)
        if not ok:
            raise SettingsError("radio settings: " + why)
        idx = self.radio_index(L)
        bw = _int(v.get("bw"), 1, 8, "bandwidth")
        if bw not in US_CHANNELS:
            raise SettingsError("bandwidth must be 1, 2, 4 or 8 MHz")
        if (self.c.conf.get("COUNTRY") or "US") != "US":
            raise SettingsError("channel list is for US only; edit mimohl.conf by hand")
        ch = _int(v.get("ch"), 1, 51, "channel")
        if ch not in US_CHANNELS[bw]:
            raise SettingsError("channel %d is not a usable US %d MHz channel" % (ch, bw))
        role = v.get("role")
        if role not in ("ap", "sta"):
            raise SettingsError("mode must be ap or sta")
        prim = _int(v.get("prim", 1 if bw == 1 else 2), 1, 2, "primary width")
        if prim > bw:
            raise SettingsError("primary width cannot exceed the channel width")
        primidx = _int(v.get("primidx", 0), 0, bw - 1, "primary 1 MHz index")
        upd = {
            "RADIO" + idx: "%d %d" % (bw, ch), "ROLE" + idx: role,
            "PRIM" + idx: str(prim), "PRIMIDX" + idx: str(primidx),
            "SGI" + idx: "1" if v.get("sgi", True) else "0",
            "BEACON_INT" + idx: str(_int(v.get("beacon_int", 100), 15, 1000, "beacon interval (TU)")),
            "DTIM" + idx: str(_int(v.get("dtim", 1), 1, 255, "DTIM period")),
        }
        write_conf_keys(self.c.args.mimohl_conf, upd)
        self.c.conf = read_conf(self.c.args.mimohl_conf)
        ok, msg = self.exec(["systemctl", "restart", "mimohl-radio@" + L["if"]], timeout=20)
        return [("mimohl.conf", True, ", ".join("%s=%s" % kv for kv in upd.items())),
                ("restart mimohl-radio@" + L["if"], ok, msg)]
