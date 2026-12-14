#!/usr/bin/env python3
"""Summarise a soak4.sh run (all its segments, i.e. all boots).

    python3 soak4-report.py [run_dir]       default: newest ~/soak-results/*

A run is split into segments seg01, seg02, ...: one per boot. A segment whose
state is "crash" ended with the Pi going down under it (lockup -> panic or
watchdog reboot, or a power cut); its crash/ folder holds the previous boot's
kernel log and any ramoops (pstore) dump.
"""
import csv
import glob
import os
import re
import statistics
import sys
import time

# Per-link floor for up+down together (Mbps) [guess, same as dongle-test MIN_MBPS],
# plus the project's own floor for a usable link.
FLOOR = {1: 1.0, 2: 2.0, 4: 4.0, 8: 6.0}
PROJECT_FLOOR = 1.5

KERNEL_PATTERNS = [
    ("yaps packet leak", r"yaps packet leak"),
    ("HW restart", r"Restarting HW|HW restart|restart required|driver reset"),
    ("USB read/cmd error", r"morse_usb_mem_read error|YAPS read_pkts fail|morse_usb_cmd error|timed out"),
    ("fw/bcf error", r"failsafe|Firmware .* not found|BCF .* not found|FW magic mismatch|secure boot failed|Chip ID read|morse_mac_create failed"),
    ("morse cmd failed", r"morse_cmd.*failed"),
    ("USB error", r"device descriptor read|not accepting address|unable to enumerate|over-current|reset high-speed USB device|cannot reset|MORSE_USB_RESET|USB disconnect"),
    ("under-voltage", r"Under-voltage|Undervoltage"),
    ("soft lockup", r"soft lockup|watchdog: BUG"),
    ("hung task", r"blocked for more than|hung_task"),
    ("oops/BUG/panic", r"Internal error|Oops|BUG:|Kernel panic"),
    ("kernel WARNING", r"WARNING: CPU"),
]


def read_env(path):
    d = {}
    if os.path.exists(path):
        for line in open(path, errors="replace"):
            if "=" in line:
                k, v = line.rstrip("\n").split("=", 1)
                d[k] = v
    return d


def read_csv(path):
    if not os.path.exists(path):
        return []
    with open(path, errors="replace") as f:
        return [r for r in csv.DictReader(f) if None not in r.values()]


def fnum(s):
    try:
        return float(s)
    except (TypeError, ValueError):
        return None


def hhmm(t):
    return time.strftime("%m-%d %H:%M:%S", time.localtime(t)) if t else "?"


def med(v):
    return statistics.median(v) if v else None


def fmt(x, nd=1):
    return "-" if x is None else f"{x:.{nd}f}"


def main():
    if len(sys.argv) > 1:
        run = sys.argv[1]
    else:
        runs = sorted(glob.glob(os.path.expanduser("~/soak-results/*/")), key=os.path.getmtime)
        if not runs:
            sys.exit("no runs under ~/soak-results")
        run = runs[-1]
    run = run.rstrip("/")
    segs = sorted(glob.glob(os.path.join(run, "seg*")))
    if not segs:
        sys.exit(f"{run}: no segments yet")

    links = {}      # i -> description
    iv = {}         # (i, phase) -> list of (up, down)
    samples = {}    # i -> list of rows
    pis = []
    ping = {}       # i -> [ok, noanswer]
    disc = {}
    joins = {}
    kern = {name: 0 for name, _ in KERNEL_PATTERNS}
    kern_first = {}
    crashes = []
    peer_reboots = []
    rebuilds = {}
    print(f"Run {os.path.basename(run)}: {len(segs)} segment(s)")
    for s in segs:
        meta = read_env(os.path.join(s, "meta.env"))
        state = open(os.path.join(s, "state")).read().strip() if os.path.exists(os.path.join(s, "state")) else "?"
        for k, v in meta.items():
            m = re.fullmatch(r"link(\d+)", k)
            if m:
                links[int(m.group(1))] = v
            m = re.fullmatch(r"link(\d+)_(join_s|prim_mhz|join_tries)", k)
            if m:
                joins.setdefault(int(m.group(1)), []).append((m.group(2), v))
        rows = read_csv(os.path.join(s, "intervals.csv"))
        for r in rows:
            up, dn = fnum(r["up_mbps"]), fnum(r["down_mbps"])
            if up is not None and dn is not None:
                iv.setdefault((int(r["link"]), r["phase"]), []).append((up, dn))
        for r in read_csv(os.path.join(s, "samples.csv")):
            samples.setdefault(int(r["link"]), []).append(r)
        p = read_csv(os.path.join(s, "pi.csv"))
        pis += p
        for f in glob.glob(os.path.join(s, "ping-L*.txt")):
            i = int(re.search(r"ping-L(\d+)", f).group(1))
            txt = open(f, errors="replace").read()
            c = ping.setdefault(i, [0, 0])
            c[0] += txt.count(" bytes from ")
            c[1] += txt.count("no answer yet")
        for f in glob.glob(os.path.join(s, "wpa-L*-*.log")):
            i = int(re.search(r"wpa-L(\d+)", f).group(1))
            # skip our own teardown (AP or station going down, reason=3) at the end
            td = fnum(meta.get("teardown_epoch"))
            for ln in open(f, errors="replace"):
                if "CTRL-EVENT-DISCONNECTED" not in ln:
                    continue
                ts = fnum(ln.split(":", 1)[0])
                if "reason=3" in ln and (td is None or ts is None or ts >= td - 3):
                    continue
                disc[i] = disc.get(i, 0) + 1
        klogs = [os.path.join(s, "kmsg.txt"), os.path.join(s, "crash", "prev-boot-kernel.txt"),
                 os.path.join(s, "peer-kmsg.txt")]
        klogs += glob.glob(os.path.join(s, "crash", "pstore*", "*"))
        klogs += glob.glob(os.path.join(s, "peer-crash-*", "*"))
        ev = os.path.join(s, "events.log")
        if os.path.exists(ev):
            for ln in open(ev, errors="replace"):
                if "PEER REBOOTED" in ln:
                    peer_reboots.append(f"{os.path.basename(s)}: {ln.strip()}")
                m = re.search(r"link(\d+): LINK DOWN", ln)
                if m:
                    rebuilds[int(m.group(1))] = rebuilds.get(int(m.group(1)), 0) + 1
        seen = set()
        for f in klogs:
            if not os.path.isfile(f):
                continue
            for line in open(f, errors="replace"):
                key = line.strip()[-160:]
                for name, pat in KERNEL_PATTERNS:
                    if re.search(pat, line) and key not in seen:
                        seen.add(key)
                        kern[name] += 1
                        kern_first.setdefault(name, line.strip()[:200])
        t0 = fnum(p[0]["epoch"]) if p else None
        t1 = fnum(p[-1]["epoch"]) if p else None
        dur = (t1 - t0) / 3600 if t0 and t1 else 0
        line = f"  {os.path.basename(s)}: {state:7s} {hhmm(t0)} -> {hhmm(t1)} ({dur:.2f} h), links up {meta.get('links_up', '?')}/{meta.get('links', '?')}"
        pw = [f"L{m.group(1)} {v}" for k, v in sorted(meta.items()) if (m := re.fullmatch(r"link(\d+)_txpower_dbm", k))]
        line += ("\n      TX power (dBm): " + "; ".join(pw)) if pw else f", TX power {meta.get('txpower', 'default')}"
        if state == "crash":
            ci = read_env(os.path.join(s, "crash", "info.env"))
            pst = glob.glob(os.path.join(s, "crash", "pstore*", "*"))
            line += f"\n      PI WENT DOWN after last sample {ci.get('last_sample', '?')}; rebooted {ci.get('boot_now', '?')}; ramoops dump: {'yes, ' + str(len(pst)) + ' file(s)' if pst else 'none'}"
            crashes.append(s)
        print(line)

    print(f"\nLockups / unexpected reboots during the run: {len(crashes)} on this Pi, {len(peer_reboots)} on the partner Pi")
    for ln in peer_reboots:
        print("  " + ln)

    print("\nLinks (Mbps are up+down of a bidirectional TCP test, per 10 s interval):")
    hdr = f"{'L':>2} {'link':24s} {'join':14s} {'alone':>6s} {'togeth':>6s} {'ratio':>5s} {'worst':>6s} {'<floor':>7s} {'<1.5':>6s} {'ping':>6s} {'disc':>4s} {'rssi box/ptnr':>13s}"
    print(hdr)
    verdict = []
    for i in sorted(set(links) | {k[0] for k in iv}):
        desc = links.get(i, "?")
        m = re.match(r"(\d+) MHz ch (\d+) box (\S+?)@\S+ partner (\S+?)@", desc)
        if m:
            desc = f"{m.group(1)}M ch{m.group(2)} {m.group(3)}>{m.group(4)}"
        m = re.match(r"(\d+)", desc)
        bw = int(m.group(1)) if m else 0
        alone = [u + d for u, d in iv.get((i, "alone"), [])]
        tog = [u + d for u, d in iv.get((i, "soak"), [])]
        ma, mt = med(alone), med(tog)
        ratio = (mt / ma) if ma and mt else None
        floor = FLOOR.get(bw, 0)
        below = 100.0 * sum(x < floor for x in tog) / len(tog) if tog else None
        below_p = 100.0 * sum(x < PROJECT_FLOOR for x in tog) / len(tog) if tog else None
        ok, na = ping.get(i, [0, 0])
        loss = 100.0 * na / (ok + na) if ok + na else None
        rs = samples.get(i, [])
        ap_r = med([fnum(r["ap_rssi"]) for r in rs if fnum(r["ap_rssi"]) is not None])
        st_r = med([fnum(r["sta_rssi"]) for r in rs if fnum(r["sta_rssi"]) is not None])
        jl = joins.get(i, [])
        js = [v for k, v in jl if k == "join_s"]
        pm = [v for k, v in jl if k == "prim_mhz"]
        jtxt = ("FAIL" if js and all(v == "fail" for v in js) else f"{js[-1] if js else '?'}s p{pm[-1] if pm else '?'}") + (f" x{len(js)}" if len(js) > 1 else "")
        print(f"{i:>2} {desc[:24]:24s} {jtxt:14s} {fmt(ma):>6s} {fmt(mt):>6s} {fmt(ratio, 2):>5s} {fmt(min(tog) if tog else None):>6s} "
              f"{fmt(below):>6s}% {fmt(below_p):>5s}% {fmt(loss, 2):>5s}% {disc.get(i, 0):>4d} {fmt(ap_r, 0):>6s}/{fmt(st_r, 0):<6s}")
        if js and all(v == "fail" for v in js):
            verdict.append(f"FAIL link{i} ({bw} MHz): never joined (see hostapd-L{i}-p*.log / wpa-L{i}-p*.log)")
        elif pm and pm[-1] == "1" and bw > 1:
            verdict.append(f"NOTE link{i} ({bw} MHz): joined only with a 1 MHz primary channel (2 MHz primary failed)")
        if below is not None and below > 1:
            verdict.append(f"FAIL link{i}: {below:.1f}% of 10 s intervals under {floor} Mbps")
        if ratio is not None and ratio < 0.7:
            verdict.append(f"WARN link{i}: together only {ratio:.0%} of alone (co-located interference or USB/CPU limit)")
        if loss is not None and loss > 1:
            verdict.append(f"FAIL link{i}: ping loss {loss:.2f}%")
        if rebuilds.get(i):
            verdict.append(f"FAIL link{i}: down for 90 s+ and rebuilt {rebuilds[i]} time(s) (events.log)")
        if disc.get(i, 0):
            verdict.append(f"WARN link{i}: {disc[i]} disconnects")

    print("\nKernel log (unique lines, all boots of this run):")
    for name, _ in KERNEL_PATTERNS:
        if kern[name]:
            print(f"  {name:16s} {kern[name]:5d}   first: {kern_first[name]}")
    if not any(kern.values()):
        print("  nothing alarming")

    temps = [fnum(r["soc_c"]) for r in pis if fnum(r["soc_c"]) is not None]
    thr = [int(r["throttled"], 16) for r in pis if r["throttled"].startswith("0x")]
    uv_now = sum(1 for t in thr if t & 0x1)
    uv_ever = any(t & 0x10000 for t in thr)
    mem = [fnum(r["memavail_kb"]) for r in pis if fnum(r["memavail_kb"]) is not None]
    usb = [fnum(r["usb_dongles"]) for r in pis if fnum(r["usb_dongles"]) is not None]
    print(f"\nPi: max SoC {fmt(max(temps) if temps else None)} C; under-voltage in {uv_now}/{len(thr)} samples (ever since boot: {'yes' if uv_ever else 'no'}); "
          f"MemAvailable {fmt(min(mem) / 1024 if mem else None, 0)}-{fmt(max(mem) / 1024 if mem else None, 0)} MB; dongles on USB {fmt(min(usb) if usb else None, 0)}-{fmt(max(usb) if usb else None, 0)}")
    if mem and len(mem) > 20 and mem[-1] < 0.8 * mem[0]:
        verdict.append(f"WARN MemAvailable fell from {mem[0] / 1024:.0f} to {mem[-1] / 1024:.0f} MB (leak?)")
    if usb and min(usb) < max(usb):
        verdict.append("FAIL a dongle dropped off USB during the run")
    pthr = [int(r["peer_throttled"], 16) for r in pis if (r.get("peer_throttled") or "").startswith("0x")]
    ptemps = [fnum(r.get("peer_soc_c")) for r in pis if fnum(r.get("peer_soc_c")) is not None]
    pusb = [fnum(r.get("peer_usb_dongles")) for r in pis if fnum(r.get("peer_usb_dongles")) is not None]
    if pthr:
        puv = sum(1 for t in pthr if t & 0x1)
        print(f"Partner Pi: max SoC {fmt(max(ptemps) if ptemps else None)} C; under-voltage in {puv}/{len(pthr)} samples "
              f"(ever: {'yes' if any(t & 0x10000 for t in pthr) else 'no'}); dongles on USB {fmt(min(pusb) if pusb else None, 0)}-{fmt(max(pusb) if pusb else None, 0)}")
        if puv or any(t & 0x10000 for t in pthr):
            verdict.append("FAIL partner Pi under-voltage seen: fix its power first")
        if pusb and min(pusb) < max(pusb):
            verdict.append("FAIL a dongle dropped off USB on the partner Pi")
    if peer_reboots:
        verdict.append(f"FAIL {len(peer_reboots)} partner Pi lockup/reboot(s): see peer-crash-*/")
    if uv_now or uv_ever:
        verdict.append("FAIL Pi under-voltage seen: fix power (powered hub / 5.1 V 3 A PSU) before trusting the rest")
    if crashes:
        verdict.append(f"FAIL {len(crashes)} lockup/reboot(s): see {', '.join(os.path.basename(c) + '/crash' for c in crashes)}")
    if kern["yaps packet leak"]:
        verdict.append("FAIL 'yaps packet leak' is back: is patch 0002 installed?")
    for k in ("HW restart", "USB read/cmd error", "soft lockup", "hung task", "oops/BUG/panic", "USB error"):
        if kern[k]:
            verdict.append(f"FAIL kernel: {kern[k]} x {k}")

    print("\nVerdict:")
    print("\n".join("  " + v for v in verdict) if verdict else "  PASS: no lockups, no driver/USB errors, every link above its floor")


if __name__ == "__main__":
    main()
