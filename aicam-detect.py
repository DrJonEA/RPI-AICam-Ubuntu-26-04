#!/usr/bin/env python3
"""aicam-detect.py: headless object detection on the Raspberry Pi AI Camera.

The model runs on the IMX500 sensor itself; the Pi only reads the results.
Prints each detection (label, confidence, box) and saves an annotated frame.
Dr Jon EA, Dec 2026. Based on the shape of Raspberry Pi's Picamera2
imx500_object_detection_demo.py, without the preview window.

Usage: aicam-detect.py [--model PATH] [--labels FILE] [--threshold 0.55]
                       [--seconds 20] [--save detect.jpg] [--buffers 12]
"""
import argparse
import multiprocessing
import time

import cv2
from picamera2 import Picamera2
from picamera2.devices import IMX500
from picamera2.devices.imx500 import NetworkIntrinsics

DEFAULT_MODEL = "/usr/share/imx500-models/imx500_network_ssd_mobilenetv2_fpnlite_320x320_pp.rpk"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default=DEFAULT_MODEL)
    ap.add_argument("--labels", help="text file, one label per line (needed if the model has none built in)")
    ap.add_argument("--threshold", type=float, default=0.55)
    ap.add_argument("--seconds", type=float, default=20)
    ap.add_argument("--save", default="detect.jpg", help="annotated frame of the best detection")
    ap.add_argument("--buffers", type=int, default=12,
                    help="camera buffers (Raspberry Pi's demo uses 12; fewer needs less CMA memory)")
    args = ap.parse_args()

    # Python 3.14 (Ubuntu 26.04) starts child processes with "forkserver" by
    # default, which can't copy the IMX500 object that Picamera2 0.3.23's
    # progress bar hands to its child process. "fork" is what it was written for.
    multiprocessing.set_start_method("fork", force=True)

    # Read the labels first, so a bad path fails before any upload starts.
    file_labels = None
    if args.labels:
        with open(args.labels) as f:
            file_labels = [l.strip() for l in f]  # keep blank lines: line number = class id

    # Must be created before Picamera2: it hands the network to the sensor.
    imx500 = IMX500(args.model)
    intr = imx500.network_intrinsics or NetworkIntrinsics()
    if file_labels:
        intr.labels = file_labels
    labels = intr.labels or []
    print(f"Model:  {args.model}")
    print(f"Labels: {len(labels)} {'(none: classes shown as numbers)' if not labels else ''}")

    picam2 = Picamera2(imx500.camera_num)
    config = picam2.create_preview_configuration(
        # XRGB8888 gives [B, G, R, 255] per pixel, the order OpenCV expects.
        # The preview default, XBGR8888, is [R, G, B, 255] and swaps red and blue (P10).
        main={"format": "XRGB8888"},
        controls={"FrameRate": intr.inference_rate or 30}, buffer_count=args.buffers)
    print("Uploading the network to the sensor (slow the first time)...")
    try:
        imx500.show_network_fw_progress_bar()
    except Exception as e:  # cosmetic only: carry on without the bar
        print(f"(No progress bar: {e})")
    t0 = time.monotonic()
    picam2.start(config, show_preview=False)
    print(f"Camera started in {time.monotonic() - t0:.1f} s. Detecting for {args.seconds:.0f} s...")

    best = (0.0, None, None)  # score, frame, boxes
    last_print, last_seen = 0.0, None
    counts = {}
    frames = with_results = 0
    end = time.monotonic() + args.seconds
    while time.monotonic() < end:
        req = picam2.capture_request()
        try:
            md = req.get_metadata()
            frames += 1
            out = imx500.get_outputs(md, add_batch=True)
            if out is None:
                continue
            with_results += 1
            boxes, scores, classes = out[0][0], out[1][0], out[2][0]
            if intr.bbox_normalization:
                boxes = boxes / imx500.get_input_size()[1]
            if intr.bbox_order == "xy":
                boxes = boxes[:, [1, 0, 3, 2]]
            found = []
            for box, score, cls in zip(boxes, scores, classes):
                if score < args.threshold:
                    continue
                x, y, w, h = imx500.convert_inference_coords(box, md, picam2)
                name = labels[int(cls)] if int(cls) < len(labels) else f"class {int(cls)}"
                found.append((name, float(score), (x, y, w, h)))
            for n, _, _ in found:
                counts[n] = counts.get(n, 0) + 1
            # Print when what it sees changes, or once a second, not every frame.
            seen = tuple(sorted(n for n, _, _ in found))
            now = time.monotonic()
            if found and (seen != last_seen or now - last_print >= 1.0):
                print(f"{time.strftime('%H:%M:%S')}  " +
                      "; ".join(f"{n} {s:.0%} at x={b[0]} y={b[1]} w={b[2]} h={b[3]}" for n, s, b in found))
                last_print, last_seen = now, seen
            if found:
                top = max(s for _, s, _ in found)
                if top > best[0]:
                    best = (top, req.make_array("main"), found)
        finally:
            req.release()

    picam2.stop()
    secs = args.seconds
    print(f"\n{frames} frames in {secs:.0f} s ({frames / secs:.1f} fps), {with_results} with results from the sensor.")
    for n, c in sorted(counts.items(), key=lambda kv: -kv[1]):
        print(f"  {n}: in {c} frames")
    if best[1] is not None:
        img = cv2.cvtColor(best[1], cv2.COLOR_BGRA2BGR) if best[1].shape[2] == 4 else best[1]
        for name, score, (x, y, w, h) in best[2]:
            cv2.rectangle(img, (x, y), (x + w, y + h), (0, 255, 0), 2)
            cv2.putText(img, f"{name} {score:.0%}", (x + 4, y + 20),
                        cv2.FONT_HERSHEY_SIMPLEX, 0.6, (0, 255, 0), 2)
        cv2.imwrite(args.save, img)
        print(f"Best frame saved to {args.save} ({best[0]:.0%} top score).")
    else:
        print("Nothing above the threshold. Try --threshold 0.4, or point it at a person, cup or bottle.")


if __name__ == "__main__":
    main()
