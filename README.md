# avdelay.lua

A rhythm-game style **audio/video delay calibrator** and quick offset adjuster for [mpv](https://mpv.io/).

Press a single non-conflicting hotkey (`Alt+d`) at any time to open a falling-note calibration screen, tap along with the beat to measure your Bluetooth headphones / speaker / TV audio latency, hear the adjustment lock into sync in real time, and return seamlessly to your video.

---

## Features

- **Rhythm-Game Tap Calibration** — Falling 60 FPS note highway, 4/4 metronome click track (accented downbeat + steady pulse), instant `PERFECT` / `GREAT` / `EARLY` / `LATE` judgments, and a live hit-error distribution bar.
- **Live Audio-Visual Verification** — Synthesizes a sample-accurate video + audio stream via mpv's built-in `av://lavfi` pipeline so `audio-delay` shifts the metronome in real time through your exact audio output device.
- **Sub-Millisecond Precision & Outlier Rejection** — Smoothly interpolates `time-pos` with `mp.get_time()` for `< 1 ms` tap timing and computes a trimmed mean (dropping the top/bottom 20% outliers) so occasional misclicks do not skew your offset.
- **Lossless Playback Restoration** — Opening the calibrator mid-movie preserves your playlist, current item, timestamp, pause state, speed, mute state, and selected audio/subtitle tracks. Exiting restores everything cleanly and removes the temporary metronome entry. Also works when mpv is idle.
- **Zero External Dependencies** — Single self-contained Lua script (`avdelay.lua`). No external audio files, Python, or OS-specific tools required. Works on Windows, macOS, and Linux.
- **Quick Manual Adjustments** — Includes non-conflicting global hotkeys for coarse/fine offset tweaks and reset outside the calibration screen.

---

## Installation

1. Download [`avdelay.lua`](avdelay.lua).
2. Place it into your mpv `scripts/` directory:
   - **Windows**: `%APPDATA%\mpv\scripts\avdelay.lua` (or `<mpv-folder>\portable_config\scripts\avdelay.lua`)
   - **Linux / macOS**: `~/.config/mpv/scripts/avdelay.lua`
3. Launch mpv — the plugin loads automatically.

### Requirements

- **mpv** with standard FFmpeg `lavfi` support (included in all official builds).

---

## Quick Start

1. Press **`Alt+d`** while watching a video (or on an idle mpv window) to open the calibrator.
2. Listen to the 4-beat metronome (*ding - tick - tick - tick*) and tap **`Space`** (or `D`/`F`/`J`/`K`/Left Click) on every beat.
   > **Tip:** Closing your eyes and tapping ~8 beats purely by ear gives the most accurate result.
3. Press **`A`** to apply the suggested delay immediately and clear the samples, then tap a few more beats to verify that your hits land on **`PERFECT`**.
4. Press **`Enter`** to save the calibrated `audio-delay` and return right back to where you were watching (or **`Esc`** to cancel and restore the previous delay).

---

## Keybindings

### Global Shortcuts

All default bindings are chosen to avoid conflicts with mpv's built-in shortcuts:

| Key | Action |
| :--- | :--- |
| `Alt+d` | Toggle rhythm-game audio delay calibrator |
| `Alt+[` | Advance audio by `0.100 s` (`-100 ms`) |
| `Alt+]` | Delay audio by `0.100 s` (`+100 ms`) |
| `Ctrl+Alt+[` | Advance audio by `0.010 s` (`-10 ms`) |
| `Ctrl+Alt+]` | Delay audio by `0.010 s` (`+10 ms`) |
| `Ctrl+Alt+BS` | Reset `audio-delay` to `0` |

### Calibrator Controls

Automatically activated while the calibration screen is open and completely released when closed:

| Key | Action |
| :--- | :--- |
| `Space` / `D` `F` `J` `K` / `Left Click` | Tap to the beat you hear |
| `A` | Apply suggested delay & clear samples to verify |
| `←` / `→` | Fine-tune `audio-delay` by `±5 ms` (hold to repeat) |
| `Shift+←` / `Shift+→` | Coarse-tune `audio-delay` by `±25 ms` (hold to repeat) |
| `R` | Clear recorded tap samples |
| `0` / `BackSpace` | Reset `audio-delay` to `0 ms` |
| `B` | Cycle metronome tempo (`80 / 90 / 100 / 120 BPM`) |
| `Enter` | Save delay and return to playback *(auto-applies suggestion if ≥ 3 unapplied taps)* |
| `Esc` | Cancel and restore the delay from before opening |

---

## Configuration

Create `script-opts/avdelay.conf` in your mpv config directory to customize any option (values below are the defaults):

```ini
# Global keybindings (leave empty to disable a binding)
key_calibrate=Alt+d
key_coarse_minus=Alt+[
key_coarse_plus=Alt+]
key_fine_minus=Ctrl+Alt+[
key_fine_plus=Ctrl+Alt+]
key_reset=Ctrl+Alt+BS

# Quick manual step sizes (seconds)
step=0.1
fine_step=0.01
osd_duration=1.2

# Calibrator settings
bpm=90
approach_time=1.25
target_taps=8
max_taps=16
manual_step_ms=5
manual_coarse_ms=25

# Optional custom font name (empty = mpv default OSD font)
font=
```

### Custom Bindings in `input.conf`

You can also trigger the plugin via script messages in `input.conf`:

```ini
Alt+d        script-message toggle-avdelay-calibrator
Alt+Shift+d  script-message open-avdelay-calibrator
Alt+[        script-message change-audio-delay -0.1
Alt+]        script-message change-audio-delay 0.1
Ctrl+Alt+BS  script-message reset-audio-delay
```

---

## How the Math Works

In mpv, a **negative** `audio-delay` plays audio *earlier* relative to video, while a **positive** `audio-delay` delays audio *later* relative to video.

1. Visual notes cross the judgment line at exact beat timestamps $k \cdot P$ (where $P = 60 / \text{BPM}$).
2. Because hardware/Bluetooth audio pipelines introduce latency $L_{\text{hw}} > 0$, you hear beat $k$ at:
   $$t_{\text{heard}} = k \cdot P + \text{audio\_delay} + L_{\text{hw}}$$
3. When you tap to the sound you hear, the measured offset is $\Delta = t_{\text{tap}} - k \cdot P \approx \text{audio\_delay} + L_{\text{hw}}$:
   - **$\Delta > 0$ (`LATE`)**: audio arrived late → decrease `audio-delay` by $\Delta$.
   - **$\Delta < 0$ (`EARLY`)**: audio arrived early → increase `audio-delay` by $|\Delta|$.
4. Setting $\text{audio\_delay}_{\text{new}} = \text{audio\_delay}_{\text{current}} - \Delta$ cancels $L_{\text{hw}}$ so audio and video arrive in sync.

At the default **90 BPM** ($P \approx 667\text{ ms}$), offsets up to **±333 ms** are captured unambiguously in a single pass (covering almost all Bluetooth headphones). You can press `B` to switch to **80 BPM** for up to **±375 ms**.

---

## License

MIT
