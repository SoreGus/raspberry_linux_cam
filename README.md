# stream_agent (Linux / Raspberry Pi)

A Swift Linux agent that:

- Captures camera frames from V4L2 (`/dev/video0`)
- Encodes as MJPEG and sends over TCP to the Mac app
- Sends JSON heartbeat/status over UDP to the Mac app
- Handles `SIGINT` / `SIGTERM` for clean shutdown

---

## Requirements (Linux)

- Swift for Linux
- FFmpeg
- V4L2 camera device (e.g. `/dev/video0`)
- Network route to the Mac

Install dependencies (Debian/Ubuntu/Raspberry Pi OS):

```bash
sudo apt update
sudo apt install -y ffmpeg psmisc
```

`psmisc` provides `fuser` (camera busy check).

---

## Run

### Run as Swift script

```bash
swift main.swift --mac-ip 192.168.0.93 --video-port 55100 --status-port 55101 --device /dev/video0 --fps 30 --size 320x240 --input-format yuyv422
```

### Build binary

```bash
swiftc main.swift -o stream_agent
./stream_agent --mac-ip 192.168.0.93 --video-port 55100 --status-port 55101 --device /dev/video0 --fps 30 --size 320x240 --input-format yuyv422
```

---

## Arguments

- `--mac-ip` (default: `192.168.0.93`)
- `--video-port` (default: `55100`)
- `--status-port` (default: `55101`)
- `--device` (default: `/dev/video0`)
- `--fps` (default: `30`)
- `--size` (default: `320x240`)
- `--input-format` (default: `yuyv422`)

---

## Full example

```bash
./stream_agent   --mac-ip 192.168.0.93   --video-port 55100   --status-port 55101   --device /dev/video0   --fps 30   --size 320x240   --input-format yuyv422
```

---

## UDP status protocol

Example packet:

```json
{"type":"status","state":"streaming","detail":"ok","frames":2411,"ts":1771352163}
```

Common states:

- `starting`: ffmpeg startup
- `loading`: process started, waiting for frames
- `streaming`: recent frame activity detected
- `failed`: error state (camera busy, connection errors, etc.)
- `stopped`: normal shutdown

---

## Typical logs

Prefix format:

- `### [HH:mm:ss] ...`

Examples:

- `stream_agent started`
- `status -> 192.168.0.93:55101`
- `ffmpeg cmd: ...`
- `ffmpeg exited code=...`
- `agent stopped`

---

## Stopping the agent

Preferred:

- Press **Ctrl+C** in terminal (SIGINT)

For service/process manager usage, send SIGTERM first.

If forced kill is required in code on Linux, use `Glibc.kill` with PID:

```swift
import Glibc
Glibc.kill(pid_t(process.processIdentifier), SIGKILL)
```

A robust shutdown sequence is:

1. `terminate()` / SIGTERM
2. wait short timeout
3. `interrupt()` if still running
4. `Glibc.kill(..., SIGKILL)` as final fallback

---

## Troubleshooting

### 1) `camera busy` / `device busy`
Another process is using the camera.

Check:

```bash
fuser /dev/video0
```

Stop conflicting process or switch `--device`.

### 2) `Failed to resolve hostname`
Invalid `--mac-ip`. Use real Mac LAN IP.

### 3) `connection refused`
Mac app is not listening on target TCP port.
Verify Mac app is started and port/IP match.

### 4) No video, no explicit error
Inspect camera capabilities:

```bash
ffmpeg -f v4l2 -list_formats all -i /dev/video0
```

Adjust `--input-format`, `--size`, and `--fps` to supported modes.

### 5) swift-backtrace warnings
Messages like “unable to protect path/environment for swift-backtrace” are usually non-fatal runtime environment warnings.
They do not necessarily indicate stream failure.
