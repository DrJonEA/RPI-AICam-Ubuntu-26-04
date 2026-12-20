#!/usr/bin/env python3
"""aicam-web.py: live AI Camera demo in a web page.

The object detection model runs on the IMX500 sensor itself. This script
draws the boxes on the video, serves it as an MJPEG stream, and serves the
live numbers (frame rate, Pi CPU, temperature, what it sees) as JSON for the
page to show. Open http://<pi-address>:8000 in a browser on the same network.

Dr Jon EA, Dec 2026. Ubuntu 26.04, Raspberry Pi 5, Picamera2 0.3.23.
No login: run it on your own network only.

Usage: aicam-web.py [--model PATH] [--labels FILE] [--threshold 0.55]
                    [--size 1024x768] [--port 8000]

(--list-labels was removed on 13 Dec 2026: it handed the network to the
sensor and exited without starting the camera, and the camera misbehaved
afterwards. The SSD MobileNet labels are listed in setup-log.md, Step 37.)
"""
import argparse
import json
import multiprocessing
import os
import socket
import threading
import time
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import cv2
from picamera2 import Picamera2
from picamera2.devices import IMX500
from picamera2.devices.imx500 import NetworkIntrinsics

DEFAULT_MODEL = "/usr/share/imx500-models/imx500_network_ssd_mobilenetv2_fpnlite_320x320_pp.rpk"
PALETTE = [(80, 200, 255), (120, 230, 120), (255, 170, 60), (230, 110, 230), (90, 140, 255), (60, 220, 220)]


class Shared:
    """Latest frame and stats, handed from the camera loop to the web server."""
    def __init__(self):
        self.cond = threading.Condition()
        self.jpeg = None
        self.seq = 0
        self.stats = {}


SHARED = Shared()


def read_cpu():
    with open("/proc/stat") as f:
        vals = [int(v) for v in f.readline().split()[1:9]]
    return vals[3] + vals[4], sum(vals)  # idle + iowait, total


def temp_c():
    try:
        with open("/sys/class/thermal/thermal_zone0/temp") as f:
            return int(f.read()) / 1000
    except OSError:
        return None


def pi_urls(port):
    """The addresses a browser on another machine can use to reach this Pi."""
    urls = []
    try:  # the address of the interface with the default route; sends nothing
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("192.0.2.1", 9))
            urls.append(f"http://{s.getsockname()[0]}:{port}")
    except OSError:
        pass
    urls.append(f"http://{socket.gethostname()}.local:{port}")
    return urls


def colour(name):
    return PALETTE[sum(map(ord, name)) % len(PALETTE)]


def camera_loop(args, imx500, intr, labels):
    w, h = (int(v) for v in args.size.lower().split("x"))
    picam2 = Picamera2(imx500.camera_num)
    config = picam2.create_preview_configuration(
        # XRGB8888 gives [B, G, R, 255] per pixel, the order OpenCV expects.
        # The preview default, XBGR8888, is [R, G, B, 255] and swaps red and blue (P10).
        main={"size": (w, h), "format": "XRGB8888"}, controls={"FrameRate": intr.inference_rate or 30}, buffer_count=12)
    print("Uploading the network to the sensor (slow the first time)...")
    try:
        imx500.show_network_fw_progress_bar()
    except Exception as e:  # cosmetic only
        print(f"(No progress bar: {e})")
    picam2.start(config, show_preview=False)
    print("\nRunning. Open this in a browser:")
    for url in pi_urls(args.port):
        print(f"    {url}")
    print("Ctrl-C to stop.", flush=True)

    model_name = os.path.basename(args.model).replace("imx500_network_", "").replace(".rpk", "")
    started = time.monotonic()
    frame_times = deque(maxlen=60)
    minute = deque()  # (time, [labels]) for the last 60 s
    idle0, total0 = read_cpu()
    cpu, last_cpu = 0.0, started
    frames = 0
    try:
        while True:
            req = picam2.capture_request()
            try:
                md = req.get_metadata()
                out = imx500.get_outputs(md, add_batch=True)
                found = []
                if out is not None:
                    boxes, scores, classes = out[0][0], out[1][0], out[2][0]
                    if intr.bbox_normalization:
                        boxes = boxes / imx500.get_input_size()[1]
                    if intr.bbox_order == "xy":
                        boxes = boxes[:, [1, 0, 3, 2]]
                    for box, score, cls in zip(boxes, scores, classes):
                        if score < args.threshold:
                            continue
                        x, y, bw, bh = imx500.convert_inference_coords(box, md, picam2)
                        name = labels[int(cls)] if int(cls) < len(labels) else f"class {int(cls)}"
                        found.append((name, float(score), (x, y, bw, bh)))
                frame = req.make_array("main")
            finally:
                req.release()

            img = cv2.cvtColor(frame, cv2.COLOR_BGRA2BGR) if frame.shape[2] == 4 else frame
            for name, score, (x, y, bw, bh) in found:
                c = colour(name)
                cv2.rectangle(img, (x, y), (x + bw, y + bh), c, 3)
                text = f"{name} {score:.0%}"
                (tw, th), _ = cv2.getTextSize(text, cv2.FONT_HERSHEY_SIMPLEX, 0.8, 2)
                ty = max(y, th + 10)
                cv2.rectangle(img, (x, ty - th - 10), (x + tw + 10, ty), c, -1)
                cv2.putText(img, text, (x + 5, ty - 6), cv2.FONT_HERSHEY_SIMPLEX, 0.8, (20, 20, 20), 2)
            ok, jpg = cv2.imencode(".jpg", img, [cv2.IMWRITE_JPEG_QUALITY, 80])
            if not ok:
                continue

            now = time.monotonic()
            frames += 1
            frame_times.append(now)
            fps = (len(frame_times) - 1) / (frame_times[-1] - frame_times[0]) if len(frame_times) > 1 else 0.0
            if now - last_cpu >= 1.0:
                idle, total = read_cpu()
                cpu = 100.0 * (1 - (idle - idle0) / max(1, total - total0))
                idle0, total0, last_cpu = idle, total, now
            minute.append((now, [n for n, _, _ in found]))
            while minute and now - minute[0][0] > 60:
                minute.popleft()
            counts = {}
            for _, names in minute:
                for n in set(names):
                    counts[n] = counts.get(n, 0) + 1
            stats = {
                "model": model_name,
                "labels": len(labels),
                "fps": round(fps, 1),
                "cpu": round(cpu),
                "temp": temp_c(),
                "frames": frames,
                "running_s": round(now - started),
                "now": sorted(({"label": n, "score": round(s, 2)} for n, s, _ in found),
                              key=lambda d: -d["score"]),
                "minute": sorted(({"label": n, "seconds": round(c / max(fps, 1.0), 1)} for n, c in counts.items()),
                                 key=lambda d: -d["seconds"]),
            }
            with SHARED.cond:
                SHARED.jpeg = jpg.tobytes()
                SHARED.seq += 1
                SHARED.stats = stats
                SHARED.cond.notify_all()
    finally:
        picam2.stop()


PAGE = """<!DOCTYPE html>
<html lang="en-GB"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Raspberry Pi AI Camera</title>
<style>
 body{margin:0;background:#0f1115;color:#e8e8e8;font-family:system-ui,sans-serif}
 header{padding:18px 28px 6px}
 h1{margin:0;font-size:34px}
 .sub{color:#9aa3ad;font-size:18px;margin-top:4px}
 main{display:grid;grid-template-columns:minmax(0,1fr) 400px;gap:24px;padding:16px 28px 28px}
 .video img{width:100%;border-radius:10px;background:#000;display:block}
 .panel{background:#181b22;border-radius:10px;padding:16px 18px;margin-bottom:16px}
 .panel h2{margin:0 0 10px;font-size:18px;color:#9aa3ad;font-weight:600}
 .big{display:grid;grid-template-columns:repeat(3,1fr);gap:10px;text-align:center}
 .big div b{display:block;font-size:40px}
 .big div span{color:#9aa3ad;font-size:14px}
 .row{display:flex;align-items:center;gap:10px;margin:8px 0;font-size:20px}
 .row .name{width:140px}
 .bar{flex:1;height:14px;background:#262a33;border-radius:7px;overflow:hidden}
 .bar i{display:block;height:100%;background:#78e678}
 .row .val{width:64px;text-align:right;color:#cfd6de}
 .none{color:#6c747e;font-size:18px}
 footer{color:#6c747e;font-size:14px;padding:0 28px 18px}
</style></head><body>
<header><h1>Raspberry Pi AI Camera</h1>
<div class="sub">Ubuntu 26.04 &middot; Raspberry Pi 5 &middot; the model runs on the IMX500 sensor, not the Pi</div></header>
<main>
 <div class="video"><img src="/stream.mjpg" alt="Live video from the AI Camera with detections drawn on it"></div>
 <div>
  <div class="panel"><div class="big">
   <div><b id="fps">-</b><span>frames a second</span></div>
   <div><b id="cpu">-</b><span>Pi CPU</span></div>
   <div><b id="temp">-</b><span>Pi temperature</span></div>
  </div></div>
  <div class="panel"><h2>Seeing now</h2><div id="now"></div></div>
  <div class="panel"><h2>Last minute (seconds in view)</h2><div id="minute"></div></div>
 </div>
</main>
<footer id="foot">Dr Jon EA</footer>
<script>
function rows(el, items, key, max, fmt){
  el.textContent = "";
  if(!items.length){ const p=document.createElement("div"); p.className="none"; p.textContent="Nothing yet"; el.appendChild(p); return; }
  for(const it of items.slice(0,6)){
    const r=document.createElement("div"); r.className="row";
    const n=document.createElement("span"); n.className="name"; n.textContent=it.label;
    const b=document.createElement("span"); b.className="bar"; const i=document.createElement("i");
    i.style.width=Math.min(100, 100*it[key]/max)+"%"; b.appendChild(i);
    const v=document.createElement("span"); v.className="val"; v.textContent=fmt(it[key]);
    r.append(n,b,v); el.appendChild(r);
  }
}
async function tick(){
  try{
    const s=await (await fetch("/stats.json",{cache:"no-store"})).json();
    document.getElementById("fps").textContent=s.fps;
    document.getElementById("cpu").textContent=s.cpu+"%";
    document.getElementById("temp").textContent=s.temp==null?"-":Math.round(s.temp)+"\\u00b0C";
    rows(document.getElementById("now"), s.now, "score", 1, v=>Math.round(v*100)+"%");
    rows(document.getElementById("minute"), s.minute, "seconds", 60, v=>v+" s");
    document.getElementById("foot").textContent="Model: "+s.model+" ("+s.labels+" labels) \\u00b7 "+s.frames+" frames in "+s.running_s+" s \\u00b7 Dr Jon EA";
  }catch(e){}
}
setInterval(tick,500); tick();
</script></body></html>
"""


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _send(self, body, ctype):
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path in ("/", "/index.html"):
            self._send(PAGE.encode(), "text/html; charset=utf-8")
        elif self.path == "/stats.json":
            with SHARED.cond:
                body = json.dumps(SHARED.stats).encode()
            self._send(body, "application/json")
        elif self.path == "/stream.mjpg":
            self.send_response(200)
            self.send_header("Content-Type", "multipart/x-mixed-replace; boundary=frame")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            seq = -1
            try:
                while True:
                    with SHARED.cond:
                        SHARED.cond.wait_for(lambda: SHARED.seq != seq, timeout=5)
                        jpg, seq = SHARED.jpeg, SHARED.seq
                    if jpg is None:
                        continue
                    self.wfile.write(b"--frame\r\nContent-Type: image/jpeg\r\nContent-Length: %d\r\n\r\n" % len(jpg))
                    self.wfile.write(jpg)
                    self.wfile.write(b"\r\n")
            except (BrokenPipeError, ConnectionResetError):
                pass
        else:
            self.send_error(404)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default=DEFAULT_MODEL)
    ap.add_argument("--labels", help="text file, one label per line (only if the model has none built in)")
    ap.add_argument("--threshold", type=float, default=0.55)
    ap.add_argument("--size", default="1024x768", help="video size, e.g. 1024x768 or 1280x720")
    ap.add_argument("--port", type=int, default=8000)
    args = ap.parse_args()

    # Python 3.14's default "forkserver" breaks Picamera2 0.3.23's progress bar (P6).
    multiprocessing.set_start_method("fork", force=True)

    file_labels = None
    if args.labels:
        with open(args.labels) as f:
            file_labels = [l.strip() for l in f]  # keep blank lines: line number = class id

    imx500 = IMX500(args.model)
    intr = imx500.network_intrinsics or NetworkIntrinsics()
    if file_labels:
        intr.labels = file_labels
    labels = intr.labels or []

    server = ThreadingHTTPServer(("0.0.0.0", args.port), Handler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        camera_loop(args, imx500, intr, labels)
    except KeyboardInterrupt:
        print("\nStopped.")
    finally:
        server.shutdown()


if __name__ == "__main__":
    main()
