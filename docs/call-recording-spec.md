# Automatic call recording — decided spec (Martin, 1 Dec 2026)

Status: decided, not implemented. Implement after the Stop/freeze/Release pass (docs/review-2026-12-01.md) lands.

## Settings (English UI, "device" naming)
- **Record calls automatically** — off by default.
  - **Safety limit** — hours picker, default **2 h**, manual value allowed (whole hours; device takes `timeoutSec u16BE`, so cap at 18 h = 64800 s).
  - **Notify on start and end** — toggle, default on ("Recording call…", "Call saved").
  - **Keep running in background (experimental)** — visible, **off by default**. Silent looping audio (AVAudioSession .playback + mixWithOthers). Sideload only; costs battery.
- Diagnostics: test buttons "Start recording" / "Stop recording" / "Record state" to verify opcodes 01/02 live before relying on them.

## Behaviour
1. CXCallObserver: on a call that `hasConnected && !hasEnded`, if the device is idle (record state 0) and not released, send `01 [timeoutSec]`. Remember that the app started this recording (persist: serial, filename from reply, start time).
2. If the device is already recording (manual), do nothing and don't stop it later.
3. On call end (no active connected calls), stop only a recording the app started: `02 00`.
4. After stop: download and upload automatically while the device is connected (normal sync path, respects Stop/Release).
5. Missed end: the device stops at the safety limit; on next app wake, if no call is active and the app-started recording is still running, stop it.
6. Never send 05 (delete) or unbind. Released devices are skipped.

## Keeping the app alive
- Normal: bluetooth-central background mode, persistent connection to the paired device, CBCentralManager state restoration; iOS wakes the app on device notifications.
- Experimental: silent audio loop (above); restart it after interruptions end.

## Unverified (check live first)
- Opcodes 01 start / 02 stop never tried on the real device.
- Whether the device emits notifications while recording (would keep the app awake in normal mode during a call).
- Whether the silent-audio mode survives a phone call interruption.
- Whether the file being recorded appears in the file list (PROTOCOL.md Q6).
