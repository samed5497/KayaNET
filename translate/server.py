"""KayaNET çevrimdışı çeviri servisi (Argos Translate, torch'suz). 127.0.0.1:8082 POST /translate {q, source, target}
KayaNET offline translation service (Argos Translate, torch-free). Only reachable from the Pi itself; nginx proxies /kn-translate."""
import json, os, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import argostranslate.settings as s
s.chunk_type = s.ChunkType.MINISBD
import argostranslate.translate as t

# Kalıcı çeviri önbelleği (kısa metinler; tüm cihazlar paylaşır) / persistent cache for short strings
CF = os.path.join(os.path.dirname(os.path.abspath(__file__)), "cache.json"); L = threading.Lock()
try: CACHE = json.load(open(CF, encoding="utf-8"))
except Exception: CACHE = {}
def save():
    with L:
        json.dump(CACHE, open(CF + ".tmp", "w", encoding="utf-8"), ensure_ascii=False); os.replace(CF + ".tmp", CF)

class H(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path != "/translate":
            self.send_response(404); self.end_headers(); return
        try:
            d = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
            q = d["q"][:5000]; key = d.get("source", "auto") + ">" + d["target"] + ":" + q; short = len(q) <= 300
            out = CACHE.get(key) if short else None
            if out is None:
                out = t.translate(q, d.get("source", "auto"), d["target"])
                if short and len(CACHE) < 20000: CACHE[key] = out; save()
            body = json.dumps({"translatedText": out}, ensure_ascii=False).encode(); code = 200
        except Exception as e:
            body = json.dumps({"error": str(e)}).encode(); code = 400
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass

ThreadingHTTPServer(("127.0.0.1", 8082), H).serve_forever()
