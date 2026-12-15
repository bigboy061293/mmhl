#!/bin/bash
# Install mmhl-dash on this Pi. Usage: sudo bash install-dash.sh <far-end Pi IP>
# Does not touch drivers, radios or running services other than mmhl-dash.
set -euo pipefail
PEER=${1:?far-end Pi IP}
D=$(cd "$(dirname "$0")" && pwd)
PORT=8080
if ss -ltnH "sport = :$PORT" | grep -q . && ! systemctl is-active --quiet mmhl-dash; then
	echo "port $PORT already in use by something else; not installing" >&2; exit 1
fi
mkdir -p /opt/mmhl/dashboard
install -m644 "$D"/mmhl_dash.py "$D"/settings.py "$D"/demo.py "$D"/index.html "$D"/README.md /opt/mmhl/dashboard/
sed "s#^ExecStart=.*#ExecStart=/usr/bin/python3 /opt/mmhl/dashboard/mmhl_dash.py --port $PORT --peer $PEER --allow-config#" \
	"$D"/mmhl-dash.service > /etc/systemd/system/mmhl-dash.service
# Radio service script: replace only the stock version (keeps a backup).
# Works from a flat bundle (files next to this script) or from the repo.
NEW="$D"/mimohl-radio-run; [ -e "$NEW" ] || NEW="$D"/../../pios/rootfs/usr/local/sbin/mimohl-radio-run
ORIG="$D"/mimohl-radio-run.orig
cur=/usr/local/sbin/mimohl-radio-run
if [ -e "$cur" ] && cmp -s "$cur" "$NEW"; then
	echo "mimohl-radio-run: already new"
elif [ ! -e "$cur" ] || { [ -e "$ORIG" ] && cmp -s "$cur" "$ORIG"; }; then
	[ -e "$cur" ] && cp "$cur" "$cur.bak-dash"
	install -m755 "$NEW" "$cur"
	echo "mimohl-radio-run: updated (old copy $cur.bak-dash); running radios not restarted"
else
	echo "mimohl-radio-run: local copy differs from stock, NOT replaced"
fi
systemctl daemon-reload
systemctl enable mmhl-dash >/dev/null 2>&1
systemctl restart mmhl-dash
systemctl is-active mmhl-dash
python3 - "$PORT" <<'PY'
import json, sys, time, urllib.request
for _ in range(20):          # first poll takes a few seconds
    time.sleep(1.5)
    try:
        d = json.load(urllib.request.urlopen("http://127.0.0.1:%s/api/status" % sys.argv[1], timeout=5))
    except OSError:
        continue
    if "system" in d and d.get("host"):
        break
print("host", d.get("host"), "| mode", d["system"]["mode"], "| radios", len(d["links"]),
      "| tick ms", d.get("tick_ms"), "| error", d.get("error"))
for L in d["links"]:
    print("  %-22s %-4s up=%s rssi=%s mcs=%s tx=%s bw=%s f=%s" % (L["id"], L.get("mode"), L.get("associated"),
          L.get("rssi_dbm"), L.get("tx_mcs"), L.get("txpower_dbm"), L.get("width_mhz"), L.get("freq_mhz")))
PY
