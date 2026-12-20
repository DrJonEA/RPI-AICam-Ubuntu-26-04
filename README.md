# Raspberry Pi AI Camera on Ubuntu 26.04

Scripts to set up the Raspberry Pi AI Camera (Sony IMX500) on a Raspberry Pi 5
running Ubuntu 26.04, and run an object detection model **on the camera itself**.

They come from a real bench build, written up in the Dr Jon EA video on
YouTube ([@DrJonEA](https://www.youtube.com/@DrJonEA)). Every fix in here is
something that actually went wrong on the bench.

## Read this first

`aicam-setup.sh` is a helper, not a run-and-forget installer. It saves you
typing the steps from the video, but it changes your boot config and
installs packages from outside Ubuntu, and Ubuntu and Raspberry Pi will keep
changing things underneath it. So:

- read the script before you run it, and run `--dry-run` first
- once the dry run looks right, `-y` runs it without asking at each step;
  leave `-y` out if you want to say yes or no to each change
- run `aicam-check.sh` afterwards and read what it says
- if a step fails, fix that step by hand: the README and the video explain
  what each one is for

It was written for one Pi 5 on one version of Ubuntu 26.04. It may not suit
yours as it stands.

## What you need

- Raspberry Pi 5 with the official 27 W power supply
- Raspberry Pi AI Camera, on CAM/DISP 0 or 1
- Ubuntu 26.04 (Server or Desktop) for Raspberry Pi, kept up to date

Tested on Ubuntu 26.04.1 with kernel 7.0.0-1024-raspi, libcamera 0.7.0 and
Picamera2 0.3.23.

## Quick start

```bash
git clone https://github.com/DrJonEA/RPI-AICam-Ubuntu-26-04.git
cd RPI-AICam-Ubuntu-26-04
sudo ./aicam-setup.sh --dry-run    # see what it would change, and read it
sudo ./aicam-setup.sh -y           # do it (leave out -y to be asked at each change)
sudo reboot
aicam-check.sh                     # everything should be OK
aicam-web.py                       # then open http://<your Pi>:8000
```

## The scripts

| Script | What it does |
|---|---|
| `aicam-setup.sh` | One-off setup, run with sudo. See below. |
| `aicam-check.sh` | Read-only health check: boot config, kernel driver, camera, firmware, models, Picamera2 and memory. Exits with the number of failures. |
| `aicam-detect.py` | Headless detection: prints what the camera sees and saves the best annotated frame. |
| `aicam-web.py` | Web demo on port 8000: live video with boxes, fps, Pi CPU and temperature, and what it has seen in the last minute. |

### What `aicam-setup.sh` changes

1. Installs Ubuntu's camera packages (`libcamera-tools`, `rpicam-apps`,
   `python3-picamera2`) and `python3-opencv`, which Picamera2's IMX500 code
   needs but Ubuntu doesn't pull in.
2. Downloads and installs Raspberry Pi's `imx500-firmware` and `imx500-models`
   packages. Ubuntu can't ship the camera firmware for licensing reasons.
3. Adds your user to the `video` group.
4. Backs up `/boot/firmware/config.txt`, then raises the camera memory (CMA)
   from Ubuntu's 64 MB to 256 MB. Without this you get `ENOMEM` as soon as
   the model starts.
5. Lets normal users read the IMX500 firmware progress file in debugfs, so
   Picamera2 runs without sudo. Fine on a single-user robot; use
   `--no-debugfs` if that matters on your machine.

Options:

```
--port auto|cam0|cam1  load the camera overlay by hand (helps if auto-detect sometimes misses it)
--cma MB               camera memory, default 256
--no-debugfs           skip step 5 (Picamera2 IMX500 code then needs sudo)
--rebind               install a boot-time service that re-binds the camera's RP2040
                       bridge if the sensor didn't come up (a workaround for a
                       camera that is sometimes missing at boot; normally not needed)
--user NAME            user to add to the video group (default: the sudo user)
--dry-run              show what would be done, change nothing
-y, --yes              don't ask before each change
```

## If it doesn't work

Run `aicam-check.sh` first: it says which piece is missing and what to try.

- **"No cameras available!"**: check the ribbon cable both ends. If
  `sudo dmesg | grep rp2040` shows `error -121`, the camera's bridge chip
  didn't answer at boot. On the bench this followed one of our two cameras
  across Pis and cables; reseat the cable, try another camera if you can,
  and `--rebind` can rescue it at boot.
- **`Failed to queue buffer for CFE Image`** when streaming starts: the same
  `-121` cause (the bridge chip busy).
- **`ENOMEM` / `Failed to allocate`**: CMA is too small; rerun the setup or
  check `dtoverlay=vc4-kms-v3d,cma-256` in `config.txt`.
- **`PermissionError` on `fw_progress`**: run setup without `--no-debugfs`, or
  use sudo.

## Licence

The scripts are MIT licensed (see `LICENSE`). The IMX500 firmware and models
are downloaded from Raspberry Pi and come under their own licence.
