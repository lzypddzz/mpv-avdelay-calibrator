-- avdelay.lua
-- Rhythm-game style audio/video delay calibrator & quick offset adjuster for mpv
--
-- Default global keybindings (designed to avoid mpv built-in bindings):
--   Alt+d          Toggle rhythm-game audio delay calibrator
--   Alt+[          Advance audio by 0.100 s (coarse -)
--   Alt+]          Delay audio by 0.100 s (coarse +)
--   Ctrl+Alt+[     Advance audio by 0.010 s (fine -)
--   Ctrl+Alt+]     Delay audio by 0.010 s (fine +)
--   Ctrl+Alt+BS    Reset audio-delay to 0 (avoids mpv's built-in Alt+BS)
--
-- Modal keybindings inside the calibrator (automatically restored on exit):
--   Space / D / F / J / K / Left Click   Tap along with the beat you hear
--   A                                    Apply suggested delay & clear taps to verify
--   Left / Right                         Fine tune ±5 ms (Shift+Left/Right: ±25 ms)
--   R                                    Clear tap samples and start over
--   0 / BackSpace                        Reset audio-delay to 0 ms
--   B                                    Cycle tempo (80 / 90 / 100 / 120 BPM)
--   Enter                                Save delay and return to original playback
--   Esc                                  Cancel and restore original delay
--
-- Script messages for custom input.conf bindings:
--   script-message toggle-avdelay-calibrator
--   script-message open-avdelay-calibrator
--   script-message close-avdelay-calibrator [save|cancel]
--   script-message change-audio-delay 0.1
--   script-message reset-audio-delay

local mp = require 'mp'
local options = require 'mp.options'

local opts = {
    -- Manual quick-adjust steps (seconds)
    step = 0.1,
    fine_step = 0.01,
    -- OSD message duration (seconds)
    osd_duration = 1.2,
    -- Keybindings (customizable via script-opts/avdelay.conf)
    key_calibrate = "Alt+d",
    key_coarse_plus = "Alt+]",
    key_coarse_minus = "Alt+[",
    key_fine_plus = "Ctrl+Alt+]",
    key_fine_minus = "Ctrl+Alt+[",
    key_reset = "Ctrl+Alt+BS",
    -- Calibrator settings
    bpm = 90,
    approach_time = 1.25,     -- Note scroll time from top to judgment line (seconds)
    target_taps = 8,          -- Recommended tap count for full progress bar
    max_taps = 16,            -- Rolling window size of recent taps
    manual_step_ms = 5,       -- Left/Right fine step inside calibrator (ms)
    manual_coarse_ms = 25,    -- Shift+Left/Right coarse step inside calibrator (ms)
    font = "",                -- Empty = use mpv's default OSD font
}
options.read_options(opts, "avdelay")

local BPM_PRESETS = { 80, 90, 100, 120 }
local RES_X, RES_Y = 1280, 720

--------------------------------------------------------------------------------
-- Utility helpers
--------------------------------------------------------------------------------

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function to_ms_int(sec)
    local ms = (sec >= 0) and math.floor(sec * 1000 + 0.5) or math.ceil(sec * 1000 - 0.5)
    if ms == 0 then return 0 end -- avoid -0
    return ms
end

local function round_ms(sec)
    return to_ms_int(sec) / 1000
end

local function fmt_ms(sec)
    return string.format("%+d ms", to_ms_int(sec))
end

local function fmt_sec(sec)
    local r = round_ms(sec)
    if r == 0 then r = 0 end
    return string.format("%+.3f s", r)
end

-- Convert #RRGGBB to ASS &HBBGGRR&
local function hex_to_ass(hex)
    local h = hex:gsub("^#", "")
    local r = h:sub(1, 2)
    local g = h:sub(3, 4)
    local b = h:sub(5, 6)
    return string.format("&H%s%s%s&", b, g, r)
end

-- opacity: 0.0 (transparent) .. 1.0 (opaque) -> ASS alpha (&HFF& .. &H00&)
local function opacity_to_ass(opacity)
    local a = math.floor((1 - clamp(opacity, 0, 1)) * 255 + 0.5)
    return string.format("&H%02X&", a)
end

local function ass_escape(s)
    return tostring(s):gsub("\\", "\\\\"):gsub("{", "\\{"):gsub("}", "\\}")
end

local function get_delay()
    return mp.get_property_number("audio-delay") or 0
end

local function set_delay(value, silent)
    value = round_ms(value)
    if value == 0 then value = 0 end
    mp.set_property_number("audio-delay", value)
    if not silent then
        mp.osd_message(string.format("Audio Delay: %+.3f s (%+d ms)", value, to_ms_int(value)), opts.osd_duration)
    end
    return value
end

--------------------------------------------------------------------------------
-- Color palette (modern dark neon rhythm-game theme)
--------------------------------------------------------------------------------

local C = {
    bg          = hex_to_ass("#0B0E17"),
    card        = hex_to_ass("#13192B"),
    card_hi     = hex_to_ass("#1A233C"),
    card_border = hex_to_ass("#2A3656"),
    lane_bg     = hex_to_ass("#0E1424"),
    lane_rail   = hex_to_ass("#243150"),
    grid_line   = hex_to_ass("#22304F"),
    grid_major  = hex_to_ass("#3A4F7A"),
    judge_line  = hex_to_ass("#E2E8F0"),
    gold        = hex_to_ass("#FFD166"),
    gold_dim    = hex_to_ass("#B8892B"),
    cyan        = hex_to_ass("#38BDF8"),
    cyan_dim    = hex_to_ass("#1D6F96"),
    mint        = hex_to_ass("#34D399"),
    early       = hex_to_ass("#60A5FA"),
    late        = hex_to_ass("#FB7185"),
    white       = hex_to_ass("#F8FAFC"),
    text_main   = hex_to_ass("#E2E8F0"),
    text_sub    = hex_to_ass("#94A3B8"),
    text_muted  = hex_to_ass("#64748B"),
}

--------------------------------------------------------------------------------
-- ASS vector drawing helpers
--------------------------------------------------------------------------------

local font_tag = (opts.font and opts.font ~= "") and ("\\fn" .. opts.font) or ""

local function add_rect(lines, x, y, w, h, color, alpha, bw, bcolor)
    local x1, y1 = math.floor(x + 0.5), math.floor(y + 0.5)
    local x2, y2 = math.floor(x + w + 0.5), math.floor(y + h + 0.5)
    local btag = (bw and bw > 0)
        and string.format("\\bord%.1f\\3c%s\\3a%s", bw, bcolor or color, opacity_to_ass(alpha or 1))
        or "\\bord0"
    lines[#lines + 1] = string.format(
        "{\\an7\\pos(0,0)\\shad0%s\\1c%s\\1a%s\\p1}m %d %d l %d %d %d %d %d %d{\\p0}",
        btag, color, opacity_to_ass(alpha or 1), x1, y1, x2, y1, x2, y2, x1, y2
    )
end

local function add_round_rect(lines, x, y, w, h, r, color, alpha, bw, bcolor, balpha)
    r = math.min(r, w * 0.5, h * 0.5)
    local k = r * 0.55228475
    local x0, y0 = x, y
    local x1, y1 = x + w, y + h
    local btag = (bw and bw > 0)
        and string.format("\\bord%.1f\\3c%s\\3a%s", bw, bcolor or color, opacity_to_ass(balpha or alpha or 1))
        or "\\bord0"
    local path = string.format(
        "m %.1f %.1f l %.1f %.1f b %.1f %.1f %.1f %.1f %.1f %.1f " ..
        "l %.1f %.1f b %.1f %.1f %.1f %.1f %.1f %.1f " ..
        "l %.1f %.1f b %.1f %.1f %.1f %.1f %.1f %.1f " ..
        "l %.1f %.1f b %.1f %.1f %.1f %.1f %.1f %.1f",
        x0 + r, y0,
        x1 - r, y0,
        x1 - r + k, y0, x1, y0 + r - k, x1, y0 + r,
        x1, y1 - r,
        x1, y1 - r + k, x1 - r + k, y1, x1 - r, y1,
        x0 + r, y1,
        x0 + r - k, y1, x0, y1 - r + k, x0, y1 - r,
        x0, y0 + r,
        x0, y0 + r - k, x0 + r - k, y0, x0 + r, y0
    )
    lines[#lines + 1] = string.format(
        "{\\an7\\pos(0,0)\\shad0%s\\1c%s\\1a%s\\p1}%s{\\p0}",
        btag, color, opacity_to_ass(alpha or 1), path
    )
end

local function add_circle(lines, cx, cy, r, color, alpha, bw, bcolor, balpha)
    local k = r * 0.55228475
    local btag = (bw and bw > 0)
        and string.format("\\bord%.1f\\3c%s\\3a%s", bw, bcolor or color, opacity_to_ass(balpha or alpha or 1))
        or "\\bord0"
    local path = string.format(
        "m %.1f %.1f b %.1f %.1f %.1f %.1f %.1f %.1f " ..
        "b %.1f %.1f %.1f %.1f %.1f %.1f " ..
        "b %.1f %.1f %.1f %.1f %.1f %.1f " ..
        "b %.1f %.1f %.1f %.1f %.1f %.1f",
        cx, cy - r,
        cx + k, cy - r, cx + r, cy - k, cx + r, cy,
        cx + r, cy + k, cx + k, cy + r, cx, cy + r,
        cx - k, cy + r, cx - r, cy + k, cx - r, cy,
        cx - r, cy - k, cx - k, cy - r, cx, cy - r
    )
    lines[#lines + 1] = string.format(
        "{\\an7\\pos(0,0)\\shad0%s\\1c%s\\1a%s\\p1}%s{\\p0}",
        btag, color, opacity_to_ass(alpha or 1), path
    )
end

local function add_diamond(lines, cx, cy, rx, ry, color, alpha)
    lines[#lines + 1] = string.format(
        "{\\an7\\pos(0,0)\\shad0\\bord0\\1c%s\\1a%s\\p1}m %.1f %.1f l %.1f %.1f %.1f %.1f %.1f %.1f{\\p0}",
        color, opacity_to_ass(alpha or 1),
        cx, cy - ry, cx + rx, cy, cx, cy + ry, cx - rx, cy
    )
end

local function add_triangle_down(lines, cx, cy, w, h, color, alpha)
    lines[#lines + 1] = string.format(
        "{\\an7\\pos(0,0)\\shad0\\bord0\\1c%s\\1a%s\\p1}m %.1f %.1f l %.1f %.1f %.1f %.1f{\\p0}",
        color, opacity_to_ass(alpha or 1),
        cx - w * 0.5, cy, cx + w * 0.5, cy, cx, cy + h
    )
end

local function add_text(lines, x, y, text, size, color, align, bold, alpha, bord)
    local b = bold and 1 or 0
    local br = bord or 0
    lines[#lines + 1] = string.format(
        "{\\an%d\\pos(%.1f,%.1f)%s\\fs%d\\b%d\\bord%.1f\\shad0\\3c%s\\1c%s\\1a%s}%s",
        align or 7, x, y, font_tag, size or 20, b, br, C.bg, color or C.text_main,
        opacity_to_ass(alpha or 1), ass_escape(text)
    )
end

--------------------------------------------------------------------------------
-- Metronome A/V stream generator (av://lavfi)
--------------------------------------------------------------------------------

-- Uses FFmpeg lavfi to synthesize a 60fps dark canvas + 4/4 percussive click track.
-- Beat 1 (accent): 1320Hz + 2640Hz harmonic; Beats 2-4: 880Hz + 1760Hz harmonic.
-- Both video and audio share the exact mathematical clock `t`, so mpv's `audio-delay`
-- shifts the metronome clicks relative to the scrolling notes in real time.
local function build_lavfi_url(bpm)
    local p = 60.0 / bpm
    local p4 = 4.0 * p
    local audio_expr = string.format(
        "lt(mod(t,%.8f),0.09)*(" ..
            "lt(mod(t,%.8f),%.8f)*0.44*(0.75*sin(8293.8046*mod(t,%.8f))+0.25*sin(16587.6092*mod(t,%.8f)))*exp(-55*mod(t,%.8f))" ..
            "+gte(mod(t,%.8f),%.8f)*0.30*(0.75*sin(5529.2031*mod(t,%.8f))+0.25*sin(11058.4061*mod(t,%.8f)))*exp(-70*mod(t,%.8f))" ..
        ")",
        p,
        p4, p, p, p, p,
        p4, p, p, p, p
    )
    return string.format(
        "av://lavfi:color=c=#0B0E17:s=1280x720:r=60[out0];aevalsrc='%s':s=48000:c=stereo[out1]",
        audio_expr
    )
end

--------------------------------------------------------------------------------
-- Calibrator state
--------------------------------------------------------------------------------

local cal = {
    active = false,
    switching_stream = false,
    overlay = nil,
    timer = nil,

    -- Tempo & stream
    bpm = opts.bpm,
    lavfi_url = nil,

    -- Snapshot of playback state before opening calibrator
    saved = nil,
    orig_delay = 0,

    -- Sub-millisecond visual clock interpolation
    clock_offset = nil,    -- smoothed (time_pos - mp.get_time())
    last_tp = nil,
    settle_until = 0,      -- brief settle period after start or audio-delay change

    -- Tap samples & visual feedback
    taps = {},             -- array of { err = sec, beat = int, wall = sec }
    hit_beats = {},        -- map[beat_idx] = { wall = sec, err = sec }
    last_tap_wall = -10,
    last_judge = nil,      -- { label, detail, color, wall, err }
    status_toast = nil,    -- { text, color, until_wall }

    -- Cached statistics
    stats = nil,           -- { count, mean, std, suggested, valid }
}

if type(cal.bpm) ~= "number" or cal.bpm < 40 or cal.bpm > 200 then
    cal.bpm = 90
end

local function beat_period()
    return 60.0 / cal.bpm
end

-- Sub-millisecond interpolated video presentation clock
local function get_visual_time()
    local now = mp.get_time()
    local tp = mp.get_property_number("time-pos")
    if tp == nil then
        if cal.clock_offset then
            return now + cal.clock_offset
        end
        return nil
    end

    if cal.clock_offset == nil or tp ~= cal.last_tp then
        local measured_offset = tp - now
        if cal.clock_offset == nil or math.abs(measured_offset - cal.clock_offset) > 0.045 then
            cal.clock_offset = measured_offset
        else
            -- Smooth frame scheduling jitter to achieve <1ms precision
            cal.clock_offset = cal.clock_offset + 0.18 * (measured_offset - cal.clock_offset)
        end
        cal.last_tp = tp
    end

    return now + cal.clock_offset
end

local function show_toast(text, color, duration)
    cal.status_toast = {
        text = text,
        color = color or C.mint,
        until_wall = mp.get_time() + (duration or 1.8),
    }
end

-- Compute outlier-resistant trimmed mean and standard deviation
local function recompute_stats()
    local n = #cal.taps
    if n == 0 then
        cal.stats = nil
        return
    end

    local vals = {}
    for i = 1, n do
        vals[i] = cal.taps[i].err
    end
    table.sort(vals)

    -- Trim top/bottom ~20% when n >= 5 so accidental misclicks do not skew the result
    local trim = 0
    if n >= 5 then
        trim = math.floor(n * 0.2)
    end
    local lo = 1 + trim
    local hi = n - trim
    local cnt = hi - lo + 1

    local sum = 0
    for i = lo, hi do
        sum = sum + vals[i]
    end
    local mean = sum / cnt

    local var_sum = 0
    for i = lo, hi do
        local d = vals[i] - mean
        var_sum = var_sum + d * d
    end
    local std = (cnt > 1) and math.sqrt(var_sum / cnt) or 0

    -- Calibration math:
    --   Visual beat hits judgment line at k*P.
    --   Audio reaches the user's ears at k*P + audio_delay + L_hw.
    --   User taps when hearing the beat: tap_time ≈ k*P + audio_delay + L_hw.
    --   Error err = tap_time - k*P ≈ audio_delay + L_hw.
    --   err > 0 (LATE) means audio arrives late -> decrease audio-delay (advance audio).
    --   Therefore: suggested_delay = current_delay - mean.
    local cur = get_delay()
    local suggested = round_ms(cur - mean)
    if suggested == 0 then suggested = 0 end

    cal.stats = {
        count = n,
        mean = mean,
        std = std,
        suggested = suggested,
        valid = (n >= 3),
    }
end

local function clear_taps(toast_msg)
    cal.taps = {}
    cal.hit_beats = {}
    cal.stats = nil
    cal.last_judge = nil
    if toast_msg then
        show_toast(toast_msg, C.cyan, 1.5)
    end
end

local function mark_delay_settled()
    cal.clock_offset = nil
    cal.last_tp = nil
    cal.settle_until = mp.get_time() + 0.30
end

--------------------------------------------------------------------------------
-- Interactive actions
--------------------------------------------------------------------------------

local function handle_tap()
    if not cal.active then return end
    local now = mp.get_time()

    -- Debounce accidental double taps within 150ms
    if now - cal.last_tap_wall < 0.15 then
        return
    end

    -- Wait briefly for mpv A/V sync to settle after start or delay change
    if now < cal.settle_until then
        show_toast("Syncing audio... wait half a beat", C.text_sub, 0.8)
        return
    end

    local vt = get_visual_time()
    if not vt or vt < 0.35 then
        show_toast("Metronome warming up...", C.text_sub, 0.8)
        return
    end

    local p = beat_period()
    local beat_idx = math.floor(vt / p + 0.5)
    local err = vt - beat_idx * p -- (-p/2, +p/2], + = LATE (audio behind), - = EARLY (audio ahead)

    cal.last_tap_wall = now
    cal.hit_beats[beat_idx] = { wall = now, err = err }

    cal.taps[#cal.taps + 1] = { err = err, beat = beat_idx, wall = now }
    while #cal.taps > opts.max_taps do
        table.remove(cal.taps, 1)
    end

    -- Instant rhythm-game judgment
    local abs_ms = math.abs(err * 1000)
    local label, color
    if abs_ms <= 15 then
        label = "PERFECT"
        color = C.gold
    elseif abs_ms <= 35 then
        label = "GREAT"
        color = C.mint
    elseif err < 0 then
        label = "EARLY"
        color = C.early
    else
        label = "LATE"
        color = C.late
    end

    cal.last_judge = {
        label = label,
        detail = fmt_ms(err),
        color = color,
        wall = now,
        err = err,
    }

    recompute_stats()
end

local function handle_apply_suggested()
    if not cal.active then return end
    if not cal.stats or cal.stats.count == 0 then
        show_toast("Tap SPACE a few times along with the beat first", C.gold, 1.6)
        return
    end
    local target = cal.stats.suggested
    set_delay(target, true)
    mark_delay_settled()
    clear_taps()
    show_toast(string.format("Applied %s — tap again to verify PERFECT!", fmt_ms(target)), C.mint, 2.5)
end

local function handle_nudge_delay(delta_ms)
    if not cal.active then return end
    local target = set_delay(get_delay() + delta_ms / 1000.0, true)
    mark_delay_settled()
    clear_taps()
    show_toast(string.format("Manual delay: %s (taps cleared)", fmt_ms(target)), C.cyan, 1.5)
end

local function handle_zero_delay()
    if not cal.active then return end
    set_delay(0, true)
    mark_delay_settled()
    clear_taps()
    show_toast("Audio delay reset to 0 ms", C.cyan, 1.5)
end

local function remove_stale_cal_entries(keep_current_url)
    local pl = mp.get_property_native("playlist") or {}
    for i = #pl, 1, -1 do
        local fn = pl[i].filename or ""
        local is_cal = fn:find("^av://lavfi:color=c=#0B0E17:s=1280x720:r=60%[out0%];aevalsrc=") ~= nil
        if is_cal and (not keep_current_url or fn ~= keep_current_url or not pl[i].current) then
            mp.commandv("playlist-remove", tostring(i - 1))
        end
    end
end

local function handle_cycle_bpm()
    if not cal.active then return end
    local next_idx = 1
    for i, b in ipairs(BPM_PRESETS) do
        if b == cal.bpm then
            next_idx = (i % #BPM_PRESETS) + 1
            break
        end
    end
    cal.bpm = BPM_PRESETS[next_idx]
    cal.lavfi_url = build_lavfi_url(cal.bpm)
    cal.switching_stream = true
    clear_taps()
    mark_delay_settled()
    cal.settle_until = mp.get_time() + 0.55

    -- Append + switch playlist-pos to avoid wiping the user's playlist with loadfile replace
    if cal.saved and cal.saved.was_idle then
        mp.commandv("loadfile", cal.lavfi_url, "replace")
    else
        local new_idx = mp.get_property_number("playlist-count") or 0
        mp.commandv("loadfile", cal.lavfi_url, "append")
        mp.set_property_number("playlist-pos", new_idx)
    end
    show_toast(string.format("Tempo switched to %d BPM", cal.bpm), C.gold, 1.8)
end

--------------------------------------------------------------------------------
-- 60 FPS rhythm-game overlay renderer
--------------------------------------------------------------------------------

local function render()
    if not cal.active or not cal.overlay then return end

    local now = mp.get_time()
    local vt = get_visual_time() or 0
    local p = beat_period()
    local cur_delay = get_delay()

    local lines = {}

    -- 1. Top header bar
    add_rect(lines, 0, 0, RES_X, 74, C.card, 0.94)
    add_rect(lines, 0, 73, RES_X, 2, C.cyan, 0.45)
    add_text(lines, 42, 37, "AUDIO DELAY CALIBRATION", 24, C.white, 4, true)
    add_text(lines, 420, 39, "Rhythm-Game Tap Calibrator", 17, C.cyan, 4, false)

    -- Header status pills (BPM & current delay)
    add_round_rect(lines, 900, 17, 136, 40, 10, C.card_hi, 1.0, 1.2, C.card_border)
    add_text(lines, 968, 37, string.format("%d BPM", cal.bpm), 20, C.gold, 5, true)

    add_round_rect(lines, 1052, 17, 188, 40, 10, C.card_hi, 1.0, 1.5, C.cyan)
    add_text(lines, 1146, 37, fmt_ms(cur_delay), 22, C.white, 5, true)

    -- 2. Center falling-note highway
    local lane_x = 450
    local lane_w = 380
    local lane_cx = lane_x + lane_w * 0.5
    local lane_top = 122
    local lane_bottom = 528
    local judge_y = 438
    local approach = opts.approach_time
    local px_per_sec = (judge_y - lane_top) / approach

    -- 4-beat metronome indicator dots above the lane
    local cur_beat_floor = math.floor(vt / p)
    local cur_beat_in_bar = (cur_beat_floor % 4) + 1
    local beat_frac = (vt / p) - cur_beat_floor -- 0..1
    local beat_pulse = math.exp(-beat_frac * 7.0)

    for b = 1, 4 do
        local dot_x = lane_cx + (b - 2.5) * 46
        local dot_y = 98
        local is_active = (b == cur_beat_in_bar)
        local is_accent = (b == 1)
        local dot_col = is_accent and C.gold or C.cyan
        local dot_r = is_active and (8.5 + 3.0 * beat_pulse) or 6.0
        local dot_a = is_active and (0.65 + 0.35 * beat_pulse) or 0.25
        add_circle(lines, dot_x, dot_y, dot_r, dot_col, dot_a)
    end

    -- Lane background & rails
    add_round_rect(lines, lane_x, lane_top, lane_w, lane_bottom - lane_top, 14, C.lane_bg, 0.96, 1.8, C.lane_rail)
    add_rect(lines, lane_x + 28, lane_top + 6, 1, lane_bottom - lane_top - 12, C.lane_rail, 0.45)
    add_rect(lines, lane_x + lane_w - 29, lane_top + 6, 1, lane_bottom - lane_top - 12, C.lane_rail, 0.45)

    -- Scrolling measure grid lines & notes
    local min_beat = math.max(1, math.floor((vt - 0.30) / p))
    local max_beat = math.floor((vt + approach + 0.05) / p)

    for b = min_beat, max_beat do
        local beat_t = b * p
        local dt = beat_t - vt -- >0 approaching, <0 past judgment line
        local y = judge_y - dt * px_per_sec
        local is_accent = (b % 4 == 0)

        -- Grid line
        if y >= lane_top + 8 and y <= lane_bottom - 8 then
            local ga = 0.55
            if y < lane_top + 45 then
                ga = ga * ((y - lane_top) / 45)
            elseif y > judge_y + 15 then
                ga = ga * clamp(1 - (y - judge_y - 15) / (lane_bottom - judge_y - 15), 0, 1)
            end
            add_rect(lines, lane_x + 12, y, lane_w - 24, is_accent and 2 or 1,
                is_accent and C.grid_major or C.grid_line, ga)
        end

        -- Note body or hit burst animation
        local hit_info = cal.hit_beats[b]
        if hit_info then
            local age = now - hit_info.wall
            if age >= 0 and age < 0.18 then
                local prog = age / 0.18
                local flash_w = (lane_w - 72) * (1 + 0.18 * prog)
                local flash_h = 22 * (1 - 0.5 * prog)
                local col = is_accent and C.gold or C.cyan
                add_round_rect(lines, lane_cx - flash_w * 0.5, judge_y - flash_h * 0.5,
                    flash_w, flash_h, 8, col, (1 - prog) * 0.85)
            end
        elseif y >= lane_top + 10 and y <= lane_bottom - 14 then
            local na = 1.0
            if y < lane_top + 55 then
                na = clamp((y - lane_top - 8) / 47, 0, 1)
            elseif y > judge_y + 18 then
                na = clamp(1 - (y - judge_y - 18) / (lane_bottom - judge_y - 24), 0, 1) * 0.55
            end

            local note_w = is_accent and (lane_w - 68) or (lane_w - 104)
            local note_h = is_accent and 24 or 18
            local col = is_accent and C.gold or C.cyan

            -- Outer glow
            add_round_rect(lines, lane_cx - note_w * 0.5 - 4, y - note_h * 0.5 - 3,
                note_w + 8, note_h + 6, 11, col, na * 0.24)
            -- Main pill note
            add_round_rect(lines, lane_cx - note_w * 0.5, y - note_h * 0.5,
                note_w, note_h, 9, col, na * 0.96, 1.2, C.white, na * 0.65)
            -- Inner highlight core
            add_round_rect(lines, lane_cx - note_w * 0.36, y - 2.5,
                note_w * 0.72, 5, 2.5, C.white, na * 0.82)
        end
    end

    -- Judgment line with beat pulse & tap flash
    local tap_age = now - cal.last_tap_wall
    local tap_flash = (tap_age >= 0 and tap_age < 0.28) and (1 - tap_age / 0.28) or 0
    local judge_col = (tap_flash > 0 and cal.last_judge) and cal.last_judge.color or C.judge_line

    add_rect(lines, lane_x + 4, judge_y - 8, lane_w - 8, 16, judge_col, 0.10 + 0.12 * beat_pulse + 0.28 * tap_flash)
    add_rect(lines, lane_x + 4, judge_y - 2, lane_w - 8, 4, C.white, 0.90)
    add_diamond(lines, lane_x + 12, judge_y, 7, 7, C.cyan, 0.9)
    add_diamond(lines, lane_x + lane_w - 12, judge_y, 7, 7, C.cyan, 0.9)
    add_diamond(lines, lane_cx, judge_y, 8 + 3 * beat_pulse, 8 + 3 * beat_pulse,
        (cur_beat_in_bar == 1) and C.gold or C.cyan, 0.85)

    -- Tap shockwave ring
    if tap_flash > 0 then
        local prog = 1 - tap_flash
        local r = 18 + prog * 58
        add_circle(lines, lane_cx, judge_y, r, judge_col, 0.0, 2.5 * tap_flash + 0.8, judge_col, tap_flash * 0.85)
    end

    -- Judgment popup (PERFECT / GREAT / EARLY / LATE)
    if cal.last_judge then
        local j_age = now - cal.last_judge.wall
        if j_age < 0.85 then
            local j_alpha = (j_age < 0.55) and 1.0 or clamp(1 - (j_age - 0.55) / 0.30, 0, 1)
            local pop_y = 330 - math.min(j_age, 0.12) * 80
            add_text(lines, lane_cx, pop_y, cal.last_judge.label, 38, cal.last_judge.color, 5, true, j_alpha, 2.2)
            add_text(lines, lane_cx, pop_y + 34, cal.last_judge.detail, 22, C.white, 5, true, j_alpha, 1.5)
        end
    else
        add_text(lines, lane_cx, 356, "Tap SPACE to the beat", 22, C.text_sub, 5, false, 0.85)
    end

    add_text(lines, lane_cx, 488, "JUDGMENT LINE", 13, C.text_muted, 5, true, 0.75)

    -- 3. Bottom hit-error distribution bar
    local bar_x = 290
    local bar_w = 700
    local bar_y = 582
    local bar_h = 26
    local bar_cx = bar_x + bar_w * 0.5
    local max_range_ms = 300

    add_round_rect(lines, bar_x - 16, bar_y - 30, bar_w + 32, 92, 12, C.card, 0.92, 1.2, C.card_border)

    add_round_rect(lines, bar_x, bar_y, bar_w, bar_h, 6, C.lane_bg, 1.0)
    local great_w = (35 / max_range_ms) * bar_w
    local perf_w = (15 / max_range_ms) * bar_w
    add_rect(lines, bar_cx - great_w * 0.5, bar_y + 4, great_w, bar_h - 8, C.mint, 0.28)
    add_rect(lines, bar_cx - perf_w * 0.5, bar_y + 2, perf_w, bar_h - 4, C.gold, 0.42)
    add_rect(lines, bar_cx - 1, bar_y - 4, 2, bar_h + 8, C.white, 0.90)

    add_text(lines, bar_x, bar_y - 16, "← EARLY (Audio Ahead)", 15, C.early, 4, true)
    add_text(lines, bar_cx, bar_y - 16, "0 ms", 15, C.gold, 5, true)
    add_text(lines, bar_x + bar_w, bar_y - 16, "(Audio Behind) LATE →", 15, C.late, 6, true)

    local ticks = { -300, -200, -100, 0, 100, 200, 300 }
    for _, tk in ipairs(ticks) do
        local tx = bar_cx + (tk / max_range_ms) * (bar_w * 0.5)
        add_rect(lines, tx, bar_y + bar_h, 1, 5, C.text_muted, 0.7)
        add_text(lines, tx, bar_y + bar_h + 18, string.format("%+d", tk), 13, C.text_muted, 5, false)
    end

    -- Individual tap ticks
    local tap_n = #cal.taps
    for i, t in ipairs(cal.taps) do
        local ms = clamp(t.err * 1000, -max_range_ms, max_range_ms)
        local tx = bar_cx + (ms / max_range_ms) * (bar_w * 0.5)
        local abs_ms = math.abs(t.err * 1000)
        local col = (abs_ms <= 15) and C.gold or ((abs_ms <= 35) and C.mint or ((t.err < 0) and C.early or C.late))
        local is_newest = (i == tap_n)
        local a = is_newest and 1.0 or (0.35 + 0.50 * (i / tap_n))
        local tw = is_newest and 4 or 3
        local extra = is_newest and 4 or 0
        add_rect(lines, tx - tw * 0.5, bar_y - extra, tw, bar_h + extra * 2, col, a)
    end

    -- Mean offset pointer
    if cal.stats then
        local mean_ms = clamp(cal.stats.mean * 1000, -max_range_ms, max_range_ms)
        local mx = bar_cx + (mean_ms / max_range_ms) * (bar_w * 0.5)
        add_triangle_down(lines, mx, bar_y - 11, 14, 10, C.white, 0.96)
    end

    -- 4. Left panel: current delay & tap analysis
    local lx, lw = 38, 376
    add_round_rect(lines, lx, 106, lw, 146, 12, C.card, 0.94, 1.2, C.card_border)
    add_text(lines, lx + 22, 130, "Current Audio Delay (audio-delay)", 15, C.text_sub, 4, true)
    add_text(lines, lx + 22, 178, fmt_ms(cur_delay), 44, C.white, 4, true)
    add_text(lines, lx + 22, 222, string.format("%s   |   Initial: %s", fmt_sec(cur_delay), fmt_ms(cal.orig_delay)),
        15, C.text_muted, 4, false)

    -- Live tap analysis card
    add_round_rect(lines, lx, 268, lw, 260, 12, C.card, 0.94, 1.2, C.card_border)
    add_text(lines, lx + 22, 294, "Live Tap Analysis", 17, C.cyan, 4, true)

    local tap_cnt = cal.stats and cal.stats.count or 0
    local prog_ratio = clamp(tap_cnt / opts.target_taps, 0, 1)
    add_text(lines, lx + lw - 22, 294, string.format("%d / %d taps", math.min(tap_cnt, opts.target_taps), opts.target_taps),
        15, (tap_cnt >= opts.target_taps) and C.mint or C.text_sub, 6, true)

    -- Progress bar
    add_round_rect(lines, lx + 22, 314, lw - 44, 10, 5, C.lane_bg, 1.0)
    if prog_ratio > 0 then
        add_round_rect(lines, lx + 22, 314, math.max(10, (lw - 44) * prog_ratio), 10, 5,
            (tap_cnt >= opts.target_taps) and C.mint or C.cyan, 0.95)
    end

    if cal.stats then
        local mean_ms = to_ms_int(cal.stats.mean)
        local std_ms = to_ms_int(cal.stats.std)
        local dir_hint
        if math.abs(mean_ms) <= 12 then
            dir_hint = "Synced!"
        elseif mean_ms > 0 then
            dir_hint = "Late"
        else
            dir_hint = "Early"
        end
        local mean_col = (math.abs(mean_ms) <= 12) and C.mint or ((mean_ms > 0) and C.late or C.early)
        local std_hint = (tap_cnt < 3) and "Sampling..."
            or ((std_ms <= 15) and "Great" or ((std_ms <= 30) and "Good" or "Unstable"))

        add_text(lines, lx + 22, 352, "Avg Offset:", 16, C.text_sub, 4, false)
        add_text(lines, lx + lw - 22, 352, string.format("%+d ms (%s)", mean_ms, dir_hint), 17, mean_col, 6, true)

        add_text(lines, lx + 22, 384, "Consistency:", 16, C.text_sub, 4, false)
        add_text(lines, lx + lw - 22, 384, string.format("±%d ms (%s)", std_ms, std_hint), 16, C.text_main, 6, false)

        -- Suggested delay box
        local sug_border = cal.stats.valid and C.gold or C.card_border
        add_round_rect(lines, lx + 18, 412, lw - 36, 98, 10, C.card_hi, 1.0, 1.5, sug_border)
        add_text(lines, lx + 34, 434, "Suggested Delay:", 15, C.text_sub, 4, true)
        add_text(lines, lx + 34, 474, fmt_ms(cal.stats.suggested), 32, C.gold, 4, true)
        if cal.stats.valid then
            add_text(lines, lx + lw - 32, 466, "Press A to test", 15, C.mint, 6, true)
            add_text(lines, lx + lw - 32, 490, "or Enter to save", 14, C.text_sub, 6, false)
        else
            local need = 3 - tap_cnt
            add_text(lines, lx + lw - 32, 474, string.format("%d more %s", need, need == 1 and "tap" or "taps"),
                15, C.text_sub, 6, false)
        end
    else
        add_text(lines, lx + lw * 0.5, 404, "No Taps Yet", 22, C.text_muted, 5, true)
        add_text(lines, lx + lw * 0.5, 440, "Listen to the 4-beat metronome", 15, C.text_sub, 5, false)
        add_text(lines, lx + lw * 0.5, 466, "and press SPACE on every beat", 15, C.text_sub, 5, false)
    end

    -- 5. Right panel: controls & tips
    local rx, rw = 866, 376
    add_round_rect(lines, rx, 106, rw, 294, 12, C.card, 0.94, 1.2, C.card_border)
    add_text(lines, rx + 22, 134, "Controls", 18, C.cyan, 4, true)

    local help_rows = {
        { "Space / DFJK / Click", "Tap to the beat", C.gold },
        { "A", "Apply & verify", C.mint },
        { "← / →", string.format("Fine tune ±%d ms", opts.manual_step_ms), C.text_main },
        { "Shift + ← / →", string.format("Coarse tune ±%d ms", opts.manual_coarse_ms), C.text_main },
        { "R", "Clear tap samples", C.text_main },
        { "0 / BackSpace", "Reset delay to 0", C.text_main },
        { "B", "Cycle BPM (80–120)", C.text_main },
        { "Enter", "Save & return", C.mint },
        { "Esc", "Cancel & restore", C.late },
    }
    for i, row in ipairs(help_rows) do
        local ry = 166 + (i - 1) * 26
        add_text(lines, rx + 22, ry, row[1], 14, row[3], 4, true)
        add_text(lines, rx + rw - 22, ry, row[2], 14, C.text_sub, 6, false)
    end

    -- Tips card
    add_round_rect(lines, rx, 416, rw, 112, 12, C.card, 0.94, 1.2, C.card_border)
    add_text(lines, rx + 22, 442, "Calibration Tips", 16, C.gold, 4, true)
    add_text(lines, rx + 22, 470, "1. Close your eyes and tap 8 beats by ear", 14, C.text_sub, 4, false)
    add_text(lines, rx + 22, 496, "2. Press A to apply, then verify PERFECT", 14, C.text_sub, 4, false)

    -- 6. Bottom toast / footer hint
    if cal.status_toast and now < cal.status_toast.until_wall then
        local remain = cal.status_toast.until_wall - now
        local ta = clamp(remain / 0.35, 0, 1)
        add_round_rect(lines, 290, 662, 700, 38, 10, C.card_hi, ta * 0.95, 1.2, cal.status_toast.color, ta)
        add_text(lines, 640, 681, cal.status_toast.text, 17, cal.status_toast.color, 5, true, ta)
    else
        add_text(lines, 640, 684,
            string.format("Press %s or Enter to save & return to playback", opts.key_calibrate),
            15, C.text_muted, 5, false)
    end

    cal.overlay.data = table.concat(lines, "\n")
    cal.overlay:update()
end

--------------------------------------------------------------------------------
-- Modal keybinding management
--------------------------------------------------------------------------------

local MODAL_BINDINGS = {}

local function add_modal_key(key, id, fn, flags)
    local name = "avdelay-cal-" .. id
    mp.add_forced_key_binding(key, name, fn, flags)
    MODAL_BINDINGS[#MODAL_BINDINGS + 1] = name
end

local function clear_modal_keys()
    for _, name in ipairs(MODAL_BINDINGS) do
        mp.remove_key_binding(name)
    end
    MODAL_BINDINGS = {}
end

local close_calibrator

local function install_modal_keys()
    clear_modal_keys()
    -- Tap keys (non-repeatable to prevent key-hold spam)
    add_modal_key("SPACE", "tap-space", handle_tap)
    add_modal_key("d", "tap-d", handle_tap)
    add_modal_key("f", "tap-f", handle_tap)
    add_modal_key("j", "tap-j", handle_tap)
    add_modal_key("k", "tap-k", handle_tap)
    add_modal_key("MBTN_LEFT", "tap-mouse", handle_tap)

    -- Calibration actions
    add_modal_key("a", "apply", handle_apply_suggested)
    add_modal_key("r", "reset-taps", function() clear_taps("Taps cleared — tap along with the beat") end)
    add_modal_key("b", "cycle-bpm", handle_cycle_bpm)
    add_modal_key("0", "zero-0", handle_zero_delay)
    add_modal_key("BS", "zero-bs", handle_zero_delay)

    -- Manual fine/coarse adjustments (repeatable)
    add_modal_key("LEFT", "nudge-l", function() handle_nudge_delay(-opts.manual_step_ms) end, { repeatable = true })
    add_modal_key("RIGHT", "nudge-r", function() handle_nudge_delay(opts.manual_step_ms) end, { repeatable = true })
    add_modal_key("Shift+LEFT", "nudge-cl", function() handle_nudge_delay(-opts.manual_coarse_ms) end, { repeatable = true })
    add_modal_key("Shift+RIGHT", "nudge-cr", function() handle_nudge_delay(opts.manual_coarse_ms) end, { repeatable = true })

    -- Confirm / cancel
    add_modal_key("ENTER", "confirm", function() close_calibrator(true) end)
    add_modal_key("KP_ENTER", "confirm-kp", function() close_calibrator(true) end)
    add_modal_key("ESC", "cancel", function() close_calibrator(false) end)
end

--------------------------------------------------------------------------------
-- Open & close calibrator (with lossless playback & playlist restoration)
--------------------------------------------------------------------------------

local pending_restore = nil

local function on_file_loaded()
    if cal.active then
        if cal.switching_stream then
            cal.switching_stream = false
            cal.clock_offset = nil
            cal.last_tp = nil
            cal.settle_until = mp.get_time() + 0.45
            remove_stale_cal_entries(cal.lavfi_url)
            return
        end
        -- If the user opens/drops another file while calibrating, exit cleanly without interrupting it
        local cur_path = mp.get_property("path") or ""
        if cur_path ~= cal.lavfi_url then
            local final_delay = get_delay()
            if cal.timer then cal.timer:kill(); cal.timer = nil end
            if cal.overlay then cal.overlay:remove(); cal.overlay = nil end
            clear_modal_keys()
            if cal.saved then
                mp.set_property_number("speed", cal.saved.speed)
                mp.set_property_bool("mute", cal.saved.mute)
                mp.set_property("loop-file", cal.saved.loop_file)
                mp.set_property_bool("sub-visibility", cal.saved.sub_vis)
            end
            cal.active = false
            cal.saved = nil
            remove_stale_cal_entries(nil)
            mp.osd_message(string.format("Exited calibrator (Audio Delay: %s)", fmt_ms(final_delay)), 2.0)
        end
        return
    end

    -- After switching back to the original video, restore position, tracks, and pause state
    if pending_restore then
        local r = pending_restore
        pending_restore = nil

        remove_stale_cal_entries(nil)
        if r.aid and r.aid ~= "" then mp.set_property("aid", r.aid) end
        if r.sid and r.sid ~= "" then mp.set_property("sid", r.sid) end
        if r.vid and r.vid ~= "" then mp.set_property("vid", r.vid) end
        if r.time_pos and r.time_pos > 0.05 then
            mp.commandv("seek", tostring(r.time_pos), "absolute+exact")
        end
        mp.set_property_bool("pause", r.pause)
    end
end

mp.register_event("file-loaded", on_file_loaded)

close_calibrator = function(save)
    if not cal.active then return end

    local final_delay
    if save then
        -- Auto-apply suggested delay on confirm if >= 3 taps were recorded and not yet applied
        if cal.stats and cal.stats.valid then
            final_delay = set_delay(cal.stats.suggested, true)
        else
            final_delay = get_delay()
        end
    else
        final_delay = set_delay(cal.orig_delay, true)
    end

    if cal.timer then
        cal.timer:kill()
        cal.timer = nil
    end
    if cal.overlay then
        cal.overlay:remove()
        cal.overlay = nil
    end
    clear_modal_keys()

    local saved = cal.saved

    cal.active = false
    cal.saved = nil
    cal.switching_stream = false
    clear_taps()

    if saved then
        mp.set_property_number("speed", saved.speed)
        mp.set_property_bool("mute", saved.mute)
        mp.set_property("loop-file", saved.loop_file)
        mp.set_property_bool("sub-visibility", saved.sub_vis)

        if saved.was_idle then
            mp.command("stop")
        else
            -- Restore pause state before switching back to prevent a brief playback flash
            mp.set_property_bool("pause", saved.pause)
            pending_restore = {
                time_pos = saved.time_pos,
                pause = saved.pause,
                aid = saved.aid,
                sid = saved.sid,
                vid = saved.vid,
            }
            if saved.playlist_pos and saved.playlist_pos >= 0 then
                mp.set_property_number("playlist-pos", saved.playlist_pos)
            elseif saved.path then
                mp.commandv("loadfile", saved.path, "replace")
            end
        end
    end

    if save then
        mp.osd_message(string.format("Calibration saved! Audio Delay: %s (%s)", fmt_sec(final_delay), fmt_ms(final_delay)), 2.5)
    else
        mp.osd_message(string.format("Calibration cancelled. Restored Audio Delay: %s (%s)", fmt_sec(final_delay), fmt_ms(final_delay)), 2.0)
    end
end

local function open_calibrator()
    if cal.active then return end

    local is_idle = mp.get_property_bool("idle-active") or (mp.get_property("path") == nil)
    cal.saved = {
        was_idle = is_idle,
        path = mp.get_property("path"),
        playlist_pos = mp.get_property_number("playlist-pos"),
        time_pos = mp.get_property_number("time-pos"),
        pause = mp.get_property_bool("pause") or false,
        speed = mp.get_property_number("speed") or 1.0,
        mute = mp.get_property_bool("mute") or false,
        aid = mp.get_property("aid"),
        sid = mp.get_property("sid"),
        vid = mp.get_property("vid"),
        loop_file = mp.get_property("loop-file") or "no",
        sub_vis = mp.get_property_bool("sub-visibility"),
    }
    if cal.saved.sub_vis == nil then cal.saved.sub_vis = true end
    cal.orig_delay = get_delay()

    cal.active = true
    cal.switching_stream = true
    cal.lavfi_url = build_lavfi_url(cal.bpm)
    clear_taps()
    cal.clock_offset = nil
    cal.last_tp = nil
    cal.settle_until = mp.get_time() + 0.65

    mp.set_property_number("speed", 1.0)
    mp.set_property_bool("mute", false)
    mp.set_property("loop-file", "no")
    mp.set_property_bool("sub-visibility", false)
    mp.set_property_bool("pause", false)

    -- Append temporary metronome entry so the existing playlist stays intact
    if is_idle then
        mp.commandv("loadfile", cal.lavfi_url, "replace")
    else
        local old_count = mp.get_property_number("playlist-count") or 0
        mp.commandv("loadfile", cal.lavfi_url, "append")
        mp.set_property_number("playlist-pos", old_count)
    end

    cal.overlay = mp.create_osd_overlay("ass-events")
    cal.overlay.res_x = RES_X
    cal.overlay.res_y = RES_Y

    install_modal_keys()
    show_toast("Calibrator ready — tap SPACE along with the beat", C.cyan, 2.6)
    render()

    cal.timer = mp.add_periodic_timer(1 / 60, render)
end

local function toggle_calibrator()
    if cal.active then
        close_calibrator(true)
    else
        open_calibrator()
    end
end

--------------------------------------------------------------------------------
-- Quick manual delay adjustment bindings
--------------------------------------------------------------------------------

local function add_delay(delta)
    if cal.active then
        handle_nudge_delay(delta * 1000)
        return
    end
    set_delay(get_delay() + delta)
end

local function reset_delay()
    if cal.active then
        handle_zero_delay()
        return
    end
    set_delay(0)
end

local function bind_repeat(key, name, fn)
    if key and key ~= "" then
        mp.add_key_binding(key, name, fn, { repeatable = true })
    end
end

if opts.key_calibrate and opts.key_calibrate ~= "" then
    mp.add_key_binding(opts.key_calibrate, "avdelay-calibrate", toggle_calibrator)
end
bind_repeat(opts.key_coarse_minus, "avdelay-coarse-minus", function() add_delay(-opts.step) end)
bind_repeat(opts.key_coarse_plus, "avdelay-coarse-plus", function() add_delay(opts.step) end)
bind_repeat(opts.key_fine_minus, "avdelay-fine-minus", function() add_delay(-opts.fine_step) end)
bind_repeat(opts.key_fine_plus, "avdelay-fine-plus", function() add_delay(opts.fine_step) end)
bind_repeat(opts.key_reset, "avdelay-reset", reset_delay)

-- Script messages for custom input.conf bindings
mp.register_script_message("toggle-avdelay-calibrator", toggle_calibrator)
mp.register_script_message("open-avdelay-calibrator", open_calibrator)
mp.register_script_message("close-avdelay-calibrator", function(mode)
    close_calibrator(mode ~= "cancel")
end)

mp.register_script_message("change-audio-delay", function(delta)
    local n = tonumber(delta)
    if n then
        add_delay(n)
    else
        mp.msg.error("change-audio-delay: numeric argument required, e.g. 0.1 or -0.05")
    end
end)

mp.register_script_message("reset-audio-delay", reset_delay)

mp.msg.info(string.format(
    "avdelay loaded: %s calibrator | %s / %s coarse | %s / %s fine | %s reset",
    opts.key_calibrate, opts.key_coarse_minus, opts.key_coarse_plus,
    opts.key_fine_minus, opts.key_fine_plus, opts.key_reset
))
