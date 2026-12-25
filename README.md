# WindowTap

**Zero-driver, zero-device-switching, low-latency window & process audio capture for macOS.**

Built natively on Apple's **Core Audio Process Taps** (`AudioHardwareCreateProcessTap` + `CATapDescription`, macOS 14.2+), WindowTap captures clean stereo audio from any window, application (including multi-process browser/Electron/WebKit helpers), individual PID, or all system audio — **without installing virtual audio drivers (no BlackHole/Loopback/kexts) and without ever touching your default speakers, AirPods, or microphone**.

---

## Why WindowTap Works Reliably (Deep Apple API Architecture)

Most macOS audio capture tools break in one of three ways: virtual driver switching glitches, missing browser/WebKit helper processes, or silent zero-filled TCC denials. WindowTap solves all of them at the Core Audio HAL level:

### 1. Zero Virtual Drivers & Zero Default Device Switching
- Uses a **private, tap-only Core Audio Aggregate Device** (`kAudioAggregateDeviceIsPrivateKey = true`, `kAudioAggregateDeviceTapListKey`, `kAudioSubTapDriftCompensationKey = true`) with **no physical hardware subdevices**.
- Your default output device (MacBook Speakers, AirPods, USB DAC, HDMI) is **never modified** — switching headphones mid-recording never breaks capture and never degrades AirPods into 16 kHz Bluetooth HFP mode.

### 2. 4-Layer Multi-Process Graph Resolver (Browsers, Safari, Electron)
On macOS, the window you click is rarely the PID emitting audio:
- **Safari (`com.apple.Safari`)** plays media from a `launchd`-parented XPC service (`com.apple.WebKit.GPU`) named **`Safari Graphics and Media`** (distinct from `Mail Graphics and Media`!).
- **Chrome / Brave / Arc / Electron (Slack, Discord, Claude, Spotify)** emit audio from child **`* Helper`** subprocesses.

WindowTap automatically resolves every window/app target across 4 layers:
1. Direct PID match
2. POSIX parent-PID ancestry (`proc_pidinfo` `PROC_PIDTBSDINFO`)
3. `.app` bundle containment (`proc_pidpath`) + dotted bundle ID prefix (`com.google.Chrome` → `com.google.Chrome.helper`)
4. WebKit XPC host-app attribution (`NSRunningApplication.localizedName` matching `"<AppName> Graphics and Media"` / `"<AppName> Web Content"`)

Plus **live dynamic re-tapping**: subscribing to `kAudioHardwarePropertyProcessObjectList` lets WindowTap arm on an idle app and seamlessly update `kAudioTapPropertyDescription` in-place the millisecond a new helper process starts playing audio.

### 3. Wait-Free Real-Time Audio Path
- The Core Audio HAL IOProc thread writes into a **C11 `<stdatomic.h>` wait-free SPSC ring buffer** (`CAudioRingBuffer`) — zero heap allocations, zero locks, zero disk I/O on the audio thread.
- Background format conversion (`AVAudioConverter`) normalizes any sample rate or channel change mid-recording into clean **M4A (AAC 256 kbps)**, **WAV (24-bit PCM)**, or **CAF (32-bit Float)**.

### 4. Zero-Lag Passthrough + Anti-DAF ("Speech Jammer") Shield
Hearing your own voice delayed by 40–350 ms causes **Delayed Auditory Feedback (DAF)**, which disrupts human speech.
- **0 ms speaker passthrough**: Because Core Audio Process Taps clone audio sidechain inside `coreaudiod` (`CATapMuteBehavior.unmuted`), WindowTap adds **0.0 ms** latency to what you hear.
- **Ultra-low-latency HAL buffer tuning**: Requests `128`-frame IO buffers (~2.7 ms at 48 kHz) clamped safely to hardware bounds.
- **Anti-DAF Shield (Opt-in)**: Uses an off-monitor mic analyzer (never played back to your ears!) and a 100 Hz Normalized Cross-Correlation lag detector (`DAFCorrelator`) across the **40–350 ms** DAF danger band. If a browser tab, WebRTC preview, or call window echoes your voice back late, WindowTap detects the exact lag in milliseconds and can automatically mute speaker playback at the HAL level (`CATapMuteBehavior.mutedWhenTapped`) while keeping the captured recording 100% intact.

### 5. Effortless 1-Click Onboarding (No Screen Recording Permission Needed!)
- Uses only **`NSAudioCaptureUsageDescription`** ("System Audio Recording Only") — no scary Screen Recording permission required, even for the **Visual Click-a-Window Picker** (which uses `CGWindowListCopyWindowInfo` hit-testing!).
- Because macOS silently returns zero-filled buffers when Audio Capture permission is denied, WindowTap includes a **100% public-API self-test verifier** (`PermissionVerifier`) that triggers the native macOS prompt and verifies real non-zero PCM samples flow through Core Audio Process Taps — with a 1-click deep link to System Settings if needed.

---

## Requirements

- **macOS 14.2+** (Sonoma 14.2, Sequoia 15, Tahoe 26+)
- **Xcode 16+ / Swift 6+**

---

## Quick Start

### Build & Run the Native macOS App (`.app` bundle)
```bash
git clone git@github.com:rjro/windowtap.git
cd windowtap
make run
```
`make app` builds the release binary, generates the native `AppIcon.icns`, packages `build/WindowTap.app` with `NSAudioCaptureUsageDescription`, and code-signs it so macOS TCC remembers your System Audio Recording permission.

### Run the Unit Tests
```bash
make test
```

### Use the Companion CLI
```bash
make cli
.build/release/windowtap-cli list
.build/release/windowtap-cli record --app "Safari" --duration 10 --output safari.wav
.build/release/windowtap-cli record --system --duration 5 --format m4a
```

---

## Project Structure

```
Sources/
  CAudioRingBuffer/      # Wait-free C11 SPSC ring buffer for RT HAL audio thread
  WindowTapCore/         # Core Audio Process Tap engine, 4-layer ProcessGraphResolver,
                         # PermissionVerifier, AntiDAFShield & DAFCorrelator
  WindowTapApp/          # Native SwiftUI studio UI, MenuBarExtra, Visual WindowOverlayPicker
  WindowTapCLI/          # Companion CLI (`list`, `record`)
Tests/
  WindowTapCoreTests/    # Ring buffer, WebKit/Chrome process graph, & Anti-DAF correlator tests
Resources/
  Info.plist             # Bundle config & NSAudioCaptureUsageDescription
scripts/
  build-app.sh           # Signed macOS .app bundle assembler
  generate-icon.swift    # Procedural CoreGraphics macOS squircle icon generator
```

## License

MIT
