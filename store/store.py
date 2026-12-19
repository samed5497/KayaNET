#!/usr/bin/env python3
"""KayaNET İçerik Mağazası servisi: sade "İçerik Ekle" sayfasının arka ucu. Port 8084.
KayaNET Content Store service: backend of the simple "Add content" page. Port 8084.

- Yalnızca config/content.conf içindeki ZIM'leri indirebilir (başka adres/komut kabul etmez).
  Only ZIMs listed in config/content.conf can be downloaded (no other URL or command accepted).
- Yazma işlemleri yönetici PIN'i ister (/etc/kayanet/pin). Okuma (durum, liste) açıktır.
  Writes need the admin PIN (/etc/kayanet/pin). Reading status/catalog is open.
- /system (yeniden başlat/kapat) ve /setpin (PIN değiştir) da PIN ister.
- İndirmeyi scripts/download-content.sh yapar (devam ettirme, sha256, boş yer kontrolü).
  The actual download is done by scripts/download-content.sh (resume, sha256, free-space check).
Yalnızca standart kütüphane / standard library only.
"""
import glob, hmac, json, os, re, shutil, subprocess, tempfile, threading, time, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

REPO = os.environ.get("REPO", os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
CONF = os.path.join(REPO, "config", "content.conf")
DEST = os.environ.get("DEST", "/library/zims/content")
PIN_FILE = "/etc/kayanet/pin"
PORT = int(os.environ.get("PORT", "8084"))

def catalog():
    items = []
    for line in open(CONF, encoding="utf8"):
        m = re.match(r"^(\S+)\s+(\S+)\s*(?:#\s*(.*))?$", line.strip())
        if not m or line.lstrip().startswith("#"): continue
        folder, prefix, note = m.group(1), m.group(2), (m.group(3) or "")
        sz = re.search(r"~?\s*([\d.,]+)\s*(GB|MB)", note)
        mb = None
        if sz: mb = float(sz.group(1).replace(",", ".")) * (1024 if sz.group(2) == "GB" else 1)
        items.append({"folder": folder, "prefix": prefix, "note": note.strip(), "mb": mb})
    return items

CAT = catalog()
CAT_BY = {c["prefix"]: c for c in CAT}
JOB = {"running": False, "items": [], "log": [], "started": 0, "rc": None}
LOCK = threading.Lock()
FAILS = {}

def installed():
    names = [os.path.basename(f) for f in glob.glob(os.path.join(DEST, "*.zim"))]
    return sorted({c["prefix"] for c in CAT for n in names if n.startswith(c["prefix"] + "_")})

def internet():
    try: urllib.request.urlopen("https://download.kiwix.org/", timeout=5); return True
    except Exception: return False

def check_pin(ip, pin):
    if FAILS.get(ip, (0, 0))[0] >= 5 and time.time() - FAILS[ip][1] < 300: return False
    try: real = open(PIN_FILE).read().strip()
    except OSError: return False
    ok = bool(real) and hmac.compare_digest(str(pin).strip(), real)
    if ok: FAILS.pop(ip, None)
    else: FAILS[ip] = (FAILS.get(ip, (0, 0))[0] + 1, time.time())
    return ok

POWER = {"busy": False, "msg": ""}
GUARD_CONF = "/etc/kayanet/power-guard.conf"
def saver_state():
    try:
        r = subprocess.run([os.path.join(REPO, "scripts", "power-save.sh"), "status"], capture_output=True, text=True, timeout=5)
        return json.loads(r.stdout)
    except Exception: return {"on": False}
def power_state():
    parked = not os.path.ismount("/library")
    uv = False
    try:
        t = subprocess.run(["vcgencmd", "get_throttled"], capture_output=True, text=True, timeout=3).stdout.strip().split("=")[-1]
        uv = bool(int(t, 16) & 1)
    except Exception: pass
    auto = True
    try: auto = "AUTO=off" not in open(GUARD_CONF).read()
    except OSError: pass
    return {"parked": parked, "undervoltage": uv, "auto": auto, "saver": saver_state(), "busy": POWER["busy"], "msg": POWER["msg"]}
def ts(*args, t=30):
    return subprocess.run(["tailscale", *args], capture_output=True, text=True, timeout=t)
def vpn_status():
    try:
        d = json.loads(ts("status", "--json", t=8).stdout)
    except Exception:
        return {"installed": False}
    me = d.get("Self") or {}
    peers = [{"name": (p.get("HostName") or ""), "ip": (p.get("TailscaleIPs") or [""])[0], "online": bool(p.get("Online"))} for p in (d.get("Peer") or {}).values()]
    ips = d.get("TailscaleIPs") or me.get("TailscaleIPs") or []
    return {"installed": True, "state": d.get("BackendState"), "auth_url": d.get("AuthURL") or "", "ips": ips,
            "name": me.get("HostName") or "", "dns": (me.get("DNSName") or "").rstrip("."), "tailnet": (d.get("CurrentTailnet") or {}).get("Name", ""),
            "peers": sorted(peers, key=lambda x: (not x["online"], x["name"]))[:30], "health": d.get("Health") or []}
def run_power(act):
    POWER.update(busy=True, msg="")
    try:
        r = subprocess.run([os.path.join(REPO, "scripts", "disk-power.sh"), act], capture_output=True, text=True, timeout=180)
        POWER["msg"] = (r.stdout + r.stderr).strip().splitlines()[-1][:200] if (r.stdout + r.stderr).strip() else ""
    except Exception as e: POWER["msg"] = f"hata/error: {e}"
    finally: POWER["busy"] = False

def run_job(sel):
    conf = tempfile.NamedTemporaryFile("w", suffix=".conf", delete=False)
    for p in sel: conf.write(f"{CAT_BY[p]['folder']} {p}\n")
    conf.close()
    try:
        pr = subprocess.Popen([os.path.join(REPO, "scripts", "download-content.sh"), conf.name], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        for line in pr.stdout:
            line = line.rstrip()[-300:]
            if line: JOB["log"] = (JOB["log"] + [line])[-40:]
        JOB["rc"] = pr.wait()
    except Exception as e:
        JOB["log"].append(f"hata/error: {e}"); JOB["rc"] = 1
    finally:
        os.unlink(conf.name); JOB["running"] = False

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def _json(self, code, obj):
        b = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Access-Control-Allow-Origin", "*"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_OPTIONS(self):
        self.send_response(204); self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Headers", "Content-Type"); self.end_headers()
    def do_GET(self):
        if self.path.startswith("/catalog"): return self._json(200, CAT)
        if self.path.startswith("/status"):
            du = shutil.disk_usage(DEST if os.path.isdir(DEST) else "/")
            return self._json(200, {"internet": internet(), "free_mb": du.free // 2**20, "installed": installed(), "job": JOB})
        if self.path.startswith("/power"): return self._json(200, power_state())
        if self.path.startswith("/vpn"): return self._json(200, vpn_status())
        if self.path.startswith("/swap"):
            r = subprocess.run([os.path.join(REPO, "scripts", "swap-set.sh"), "status"], capture_output=True, text=True, timeout=20)
            try: return self._json(200, json.loads(r.stdout))
            except Exception: return self._json(500, {"error": "okunamadı"})
        self._json(404, {"error": "yok"})
    def do_POST(self):
        try: d = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0)) or 0))
        except Exception: return self._json(400, {"error": "geçersiz istek"})
        if not check_pin(self.client_address[0], d.get("pin", "")): return self._json(403, {"error": "PIN yanlış ya da çok fazla deneme"})
        if self.path.startswith("/auth"): return self._json(200, {"ok": True})
        if self.path.startswith("/download"):
            sel = [p for p in d.get("items", []) if p in CAT_BY]
            if not sel: return self._json(400, {"error": "geçerli içerik seçilmedi"})
            with LOCK:
                if JOB["running"]: return self._json(409, {"error": "bir indirme zaten sürüyor"})
                JOB.update(running=True, items=sel, log=[], started=int(time.time()), rc=None)
            threading.Thread(target=run_job, args=(sel,), daemon=True).start()
            return self._json(200, {"started": sel})
        if self.path.startswith("/system"):
            act = d.get("action")
            cmd = {"reboot": ["systemctl", "reboot"], "poweroff": ["systemctl", "poweroff"]}.get(act)
            if not cmd: return self._json(400, {"error": "bilinmeyen işlem"})
            self._json(200, {"ok": True, "action": act})
            threading.Timer(2, lambda: subprocess.Popen(cmd)).start()
            return
        if self.path.startswith("/swap"):
            try: sd, dk = int(d.get("sd_mb")), int(d.get("disk_mb"))
            except (TypeError, ValueError): return self._json(400, {"error": "geçersiz değer"})
            r = subprocess.run([os.path.join(REPO, "scripts", "swap-set.sh"), str(sd), str(dk)], capture_output=True, text=True, timeout=300)
            if r.returncode != 0: return self._json(400, {"error": (r.stderr.strip().splitlines() or ["hata"])[-1][:200]})
            try: return self._json(200, json.loads(r.stdout.strip().splitlines()[-1]))
            except Exception: return self._json(200, {"ok": True})
        if self.path.startswith("/vpn"):
            act = d.get("action")
            base = ["--hostname=kayanet", "--accept-dns=false", "--accept-routes=false"]
            try:
                if act == "up":
                    key = str(d.get("authkey", "")).strip()
                    args = ["up", *base, "--timeout=20s"]
                    if key:
                        if not re.fullmatch(r"tskey-[A-Za-z0-9_-]{8,200}", key): return self._json(400, {"error": "Anahtar biçimi geçersiz (tskey-... olmalı)"})
                        args.append("--authkey=" + key)
                    r = ts(*args, t=40)
                    st = vpn_status()
                    if r.returncode != 0 and st.get("state") != "Running" and not st.get("auth_url"):
                        return self._json(400, {"error": (r.stderr.strip().splitlines() or ["bağlanamadı"])[-1][:200]})
                    return self._json(200, st)
                if act == "login":
                    ts("login", *base, "--timeout=8s", t=20)
                    return self._json(200, vpn_status())
                if act == "down": ts("down"); return self._json(200, vpn_status())
                if act == "logout": ts("logout"); return self._json(200, vpn_status())
            except Exception as e:
                return self._json(500, {"error": "Tailscale çalışmıyor: " + str(e)[:100]})
            return self._json(400, {"error": "bilinmeyen işlem"})
        if self.path.startswith("/power"):
            act = d.get("action")
            if act in ("auto_on", "auto_off"):
                os.makedirs("/etc/kayanet", exist_ok=True)
                with open(GUARD_CONF, "w") as f: f.write("AUTO=" + ("on" if act == "auto_on" else "off") + chr(10))
                return self._json(200, power_state())
            if act in ("saver_on", "saver_off"):
                subprocess.run([os.path.join(REPO, "scripts", "power-save.sh"), act[6:]], capture_output=True, timeout=60)
                return self._json(200, power_state())
            if act not in ("off", "on"): return self._json(400, {"error": "bilinmeyen işlem"})
            with LOCK:
                if POWER["busy"]: return self._json(409, {"error": "işlem sürüyor"})
                POWER["busy"] = True
            threading.Thread(target=run_power, args=(act,), daemon=True).start()
            return self._json(200, {"started": act})
        if self.path.startswith("/setpin"):
            new = str(d.get("new", "")).strip()
            if not re.fullmatch(r"\d{4,12}", new): return self._json(400, {"error": "PIN 4-12 rakam olmalı"})
            with open(PIN_FILE, "w") as f: f.write(new + "\n")
            os.chmod(PIN_FILE, 0o600)
            return self._json(200, {"ok": True})
        self._json(404, {"error": "yok"})

if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", PORT), H).serve_forever()
