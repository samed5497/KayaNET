#!/usr/bin/env python3
"""Ana sayfadaki CPU / RAM / disk kartlarına tıklayınca açılan ayrıntıları üretir (details.json).
Produces the detail data shown when you click the CPU / RAM / disk cards (details.json).
Kullanım / usage: details.py <çıktı.json>   (stats.sh 30 sn'de bir çağırır / called by stats.sh every 30 s)
Salt okunur; seri numarası gibi kimlik bilgisi yazmaz. / read-only; no serial numbers."""
import json, os, re, subprocess, sys, time

def run(cmd, t=8):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=t).stdout
    except Exception:
        return ""

def rd(path, default=""):
    try:
        with open(path) as f:
            return f.read().strip()
    except Exception:
        return default

def num(s, default=None):
    try:
        return float(s)
    except Exception:
        return default

def cpu():
    lsc = {}
    for line in run(["lscpu"]).splitlines():
        if ":" in line:
            k, v = line.split(":", 1); lsc[k.strip()] = v.strip()
    base = "/sys/devices/system/cpu/cpu0/cpufreq/"
    def khz(n):
        v = num(rd(base + n)); return int(v / 1000) if v else None
    la = rd("/proc/loadavg").split()
    thr = None
    t = run(["vcgencmd", "get_throttled"]).strip()
    if "=" in t:
        thr = int(t.split("=")[1], 16)
    procs = []
    for line in run(["ps", "-eo", "pcpu,comm", "--sort=-pcpu"]).splitlines()[1:6]:
        p = line.split(None, 1)
        if len(p) == 2: procs.append({"name": p[1], "pct": float(p[0])})
    percore = []
    for c in range(os.cpu_count() or 1):
        v = num(rd(f"/sys/devices/system/cpu/cpu{c}/cpufreq/scaling_cur_freq"))
        percore.append(int(v / 1000) if v else None)
    return {
        "model": rd("/proc/device-tree/model").replace("\0", ""),
        "core": lsc.get("Model name"), "arch": lsc.get("Architecture"), "cores": os.cpu_count(),
        "freq": khz("scaling_cur_freq"), "fmin": khz("cpuinfo_min_freq"), "fmax": khz("cpuinfo_max_freq"),
        "gov": rd(base + "scaling_governor"), "percore": percore,
        "load": la[:3], "temp": (num(rd("/sys/class/thermal/thermal_zone0/temp"), 0) / 1000.0),
        "throttled": thr, "top": procs,
        "l1d": lsc.get("L1d cache"), "l2": lsc.get("L2 cache"),
    }

def mem():
    m = {}
    for line in rd("/proc/meminfo").splitlines():
        k, v = line.split(":", 1); m[k] = int(v.split()[0]) // 1024  # MB
    swaps = []
    for line in rd("/proc/swaps").splitlines()[1:]:
        p = line.split()
        if len(p) >= 5:
            swaps.append({"name": p[0], "type": p[1], "size": int(p[2]) // 1024, "used": int(p[3]) // 1024, "prio": int(p[4])})
    procs = []
    for line in run(["ps", "-eo", "rss,comm", "--sort=-rss"]).splitlines()[1:6]:
        p = line.split(None, 1)
        if len(p) == 2: procs.append({"name": p[1], "mb": int(p[0]) // 1024})
    return {
        "total": m.get("MemTotal"), "free": m.get("MemFree"), "avail": m.get("MemAvailable"),
        "cached": m.get("Cached"), "buffers": m.get("Buffers"), "swap_total": m.get("SwapTotal"), "swap_free": m.get("SwapFree"),
        "swaps": swaps, "top": procs,
    }

_smart_cache = {}
def smart(dev):
    """SMART bilgisi 5 dk önbellekte (diski uyandırmamak için) / cached 5 min."""
    now = time.time()
    c = _smart_cache.get(dev)
    if c and now - c[0] < 300:
        return c[1]
    out = run(["smartctl", "-a", "-d", "sat", dev], 20) or run(["smartctl", "-a", dev], 20)
    r = {}
    m = re.search(r"overall-health.*?:\s*(\w+)", out)
    if m: r["health"] = m.group(1)
    for key, pat in (("model", r"Device Model:\s*(.+)"), ("rpm", r"Rotation Rate:\s*(.+)"), ("form", r"Form Factor:\s*(.+)")):
        m = re.search(pat, out)
        if m: r[key] = m.group(1).strip()
    for aid, name in (("9", "hours"), ("12", "cycles"), ("194", "temp"), ("5", "realloc"), ("197", "pending"), ("198", "uncorrectable")):
        m = re.search(rf"^\s*{aid}\s+\S+\s+\S+\s+\S+\s+\S+\s+\S+\s+\S+\s+\S+\s+\S+\s+(\d+)", out, re.M)
        if m: r[name] = int(m.group(1))
    _smart_cache[dev] = (now, r)
    return r

def disks():
    res = []
    for mp in ("/", "/library"):
        if not os.path.ismount(mp):
            continue
        st = os.statvfs(mp)
        total = st.f_blocks * st.f_frsize; free = st.f_bavail * st.f_frsize
        d = {"mount": mp, "total": total, "used": total - st.f_bfree * st.f_frsize, "free": free,
             "inodes": st.f_files, "inodes_free": st.f_ffree}
        src = ""; fstype = ""; opts = ""
        for line in rd("/proc/mounts").splitlines():
            p = line.split()
            if len(p) >= 4 and p[1] == mp:
                src, fstype, opts = p[0], p[2], p[3]
        d.update({"device": src, "fs": fstype, "opts": opts})
        base = re.sub(r"p?\d+$", "", os.path.basename(src)) if src.startswith("/dev/") else ""
        if base:
            stat = rd(f"/sys/block/{base}/stat").split()
            if len(stat) >= 7:
                d["io"] = {"read": int(stat[2]) * 512, "write": int(stat[6]) * 512}
            d["transport"] = "usb" if "usb" in os.path.realpath(f"/sys/block/{base}") else ("sd/mmc" if base.startswith("mmc") else "")
            if not base.startswith("mmc"):
                d["smart"] = smart(f"/dev/{base}")
        res.append(d)
    return res

out = {"ts": int(time.time()), "cpu": cpu(), "mem": mem(), "disks": disks()}
path = sys.argv[1]
tmp = path + ".tmp"
with open(tmp, "w") as f:
    json.dump(out, f)
os.chmod(tmp, 0o644)
os.replace(tmp, path)
