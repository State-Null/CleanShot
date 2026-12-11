--[[
    CleanShot (cleanshot.lua) - v2.0.0
    One-Key Clean Screenshot, XIris Photo Boost & Sun-Sweep Timelapse Addon
    for Final Fantasy XI (Windower 4)

    Core Capabilities:
      1. One-Key Clean Screenshots (Print Screen / `//snap`):
         - Silences Windower console echo (`console_displayactivity 0`).
         - Hides FFXI native HUD via state-tracked Scroll Lock.
         - Hides all PC/NPC/Mob nameplates, Master Stars & Linkshell icons via `/names off`.
         - Fires `screenshot <fmt> hide` SYNCHRONOUSLY inside `prerender`
           (IDirect3DDevice8::BeginScene) so Hook.dll's master overlay kill-switch
           deterministically omits 100% of Windower addons, FFXIDB, Timers,
           showfps, and console with ZERO addon unloading and ZERO state loss.
         - Seamlessly restores FFXI HUD, `/names`, and console afterward.

      2. XIris Atmospheric Photo Boost (`//snap photo` / `//snap boost`):
         - Live-verified XIris v1.0.14 IPC presets (`cinema` god-rays & `subtle`)
           controlling Volumetric Lighting, Intensity, God Rays, Weather Fog,
           and Ground Mist via `look-command-<pid>.txt`.
         - Snapshots your exact live values from `look-command-<pid>.txt.values`
           and automatically restores them on exit, cancel, logout, or unload.

      3. XIris Sun-Sweep Timelapse Engine (`//snap tl ...`) + Auto FFmpeg Compiler:
         - Sweeps XIris `sun stage on` + `sun hour <H>` across presets
           (`golden`, `dawn`, `day`, `sunset`, `night`, `24h`) or any custom
           start/end hour range (supports decimal hours, `HH:MM`, midnight wrap).
         - Waits for XIris ray-traced GI + DLSS temporal convergence per frame
           and respects Hook.dll's 1-second timestamp granularity.
         - Displays a live viewfinder HUD (`Frame X/N | Sun HH:MM | ETA`) that
           is visible to you and 100% INVISIBLE in every captured frame.
         - Silently launches `compile_timelapse.py` via FFmpeg to organize raw
           PNGs into `screenshots/timelapse/` and render 2-pass palette GIF,
           crisp H.264 MP4, and/or 24-bit Animated WebP — then announces the
           finished filenames & sizes in FFXI chat.

    Keybinds (auto-bound on load, cleanly restored on unload):
      Print Screen        -> Clean screenshot (everything hidden)
      Ctrl + Print Screen -> Raw screenshot (keeps HUD & Windower overlays)

    Strictly official client commands & local XIris IPC (Zero outgoing packet injection).
]]

_addon.name     = 'CleanShot'
_addon.author   = 'State-Null'
_addon.version  = '2.0.0'
_addon.commands = {'cleanshot', 'cshot', 'snap'}

-- Localize hot functions into upvalues
local os_clock      = os.clock
local os_time       = os.time
local os_getenv     = os.getenv
local os_remove     = os.remove
local io_open       = io.open
local math_floor    = math.floor
local math_ceil     = math.ceil
local math_max      = math.max
local math_min      = math.min
local s_lower       = string.lower
local s_match       = string.match
local s_gmatch      = string.gmatch
local s_format      = string.format
local s_find        = string.find
local s_gsub        = string.gsub
local tonumber      = tonumber
local tostring      = tostring
local t_concat      = table.concat
local t_insert      = table.insert
local t_remove      = table.remove
local send_command  = windower.send_command
local add_to_chat   = windower.add_to_chat
local get_info      = windower.ffxi.get_info
local get_wsettings = windower.get_windower_settings

-- Constants
local DIK_ESCAPE             = 1      -- DirectInput scan code for Escape (0x01)
local DIK_SCROLL_LOCK        = 70     -- DirectInput scan code for Scroll Lock (0x46)
local KEY_HOLD_SECONDS       = 0.04   -- Minimum Scroll Lock keydown hold duration
local KEY_HOLD_FRAMES        = 2      -- Minimum rendered frames to hold Scroll Lock
local POST_SNAP_FRAMES       = 3      -- Rendered frames after Present capture
local POST_SNAP_SECONDS      = 0.06   -- Wall-clock guard after capture before restore
local WATCHDOG_TIMEOUT       = 2.5    -- Single-shot failsafe restore timeout
local NAMES_SUPPRESS_WINDOW  = 0.75   -- Swallow /names system echo window
local MIN_SETTLE_MS          = 50
local MAX_SETTLE_MS          = 2000
local MIN_SETTLE_FRAMES      = 5      -- Flushes DLSS / TAA / XIris temporal history
local XIRIS_POLL_INTERVAL    = 0.05   -- Non-blocking IPC poll cadence (20 Hz while active)
local XIRIS_ACK_TIMEOUT      = 2.5    -- Failsafe timeout per XIris IPC command
local PAN_HOLD_SECONDS       = 0.025  -- Subtle motorized camera pan nudge per frame
local COMPILE_POLL_INTERVAL  = 1.0    -- Poll cadence waiting for background FFmpeg finish
local COMPILE_POLL_TIMEOUT   = 180.0  -- Max time to watch background FFmpeg encode

-- Single-Shot Capture State Machine Phases
local PHASE_IDLE             = 0
local PHASE_HIDE_HOLD        = 1
local PHASE_SETTLE           = 2
local PHASE_SNAP             = 3
local PHASE_POST_SNAP        = 4
local PHASE_RESTORE_HOLD     = 5
local PHASE_RESTORE_FINISH   = 6
local PHASE_RAW_SNAP         = 7

-- Timelapse State Machine Phases
local TL_IDLE                = 0
local TL_HIDE_HOLD           = 1  -- Holding Scroll Lock down to hide FFXI HUD
local TL_INIT_WAIT           = 2  -- Waiting for initial XIris sun/boost queue + HUD settle
local TL_STEP_SEND           = 3  -- Queueing next `sun hour` (and optional pan nudge)
local TL_STEP_ACK            = 4  -- Waiting for XIris to ack `sun hour`
local TL_STEP_SETTLE         = 5  -- Waiting for ray-traced GI + DLSS temporal convergence
local TL_STEP_SNAP           = 6  -- Synchronous prerender -> `screenshot <fmt> hide`
local TL_STEP_POST           = 7  -- Waiting for Present() to hand frame to PNG worker
local TL_PAN_HOLD            = 8  -- Holding camera pan key briefly between frames
local TL_FINISH_RESTORE_HOLD = 9  -- Restoring Scroll Lock HUD
local TL_FINISH_DONE         = 10 -- Restoring console echo & firing FFmpeg compiler

-- Valid Screenshot Formats
local VALID_FORMATS = { png = true, jpg = true, bmp = true }

-- Valid Atmospheric Boost Profiles (Live-verified on XIris v1.0.14)
local BOOST_PROFILES = {
    cinema = {
        shafts         = 1,
        shaft_strength = 1.70,
        streaks        = 0.65,
        air_fog        = 0.85,
        mist           = 0.30,
    },
    subtle = {
        shafts         = 1,
        shaft_strength = 1.15,
        streaks        = 0.35,
        air_fog        = 0.40,
        mist           = 0.15,
    },
}

-- Timelapse Presets (start_h, end_h, default_frames, default_loop, wrap_24)
local TL_PRESETS = {
    golden = { start_h = 14.0, end_h = 19.0, frames = 60, loop_mode = 'pingpong', seamless_24 = false },
    dawn   = { start_h = 4.5,  end_h = 9.5,  frames = 60, loop_mode = 'loop',     seamless_24 = false },
    day    = { start_h = 6.0,  end_h = 18.5, frames = 75, loop_mode = 'loop',     seamless_24 = false },
    sunset = { start_h = 16.0, end_h = 20.5, frames = 60, loop_mode = 'loop',     seamless_24 = false },
    night  = { start_h = 19.0, end_h = 5.5,  frames = 60, loop_mode = 'loop',     seamless_24 = false },
    ['24h']= { start_h = 0.0,  end_h = 24.0, frames = 96, loop_mode = 'loop',     seamless_24 = true  },
    full   = { start_h = 0.0,  end_h = 24.0, frames = 96, loop_mode = 'loop',     seamless_24 = true  },
}

-- -----------------------------------------------------------------------------
-- XIris Per-Process IPC Discovery (matches blackout.lua & xiris.lua)
-- -----------------------------------------------------------------------------
local XIRIS_GAME = (os_getenv('XIRIS_GAME') or ''):match('^%d+$')
local XIRIS_DIR  = os_getenv('XIRIS_DIR')
if XIRIS_DIR and XIRIS_DIR ~= '' and not s_match(XIRIS_DIR, '[\\/]$') then
    XIRIS_DIR = XIRIS_DIR .. '\\'
end
local XIRIS_AVAILABLE = (XIRIS_GAME ~= nil and XIRIS_DIR ~= nil and XIRIS_DIR ~= '')
local XIRIS_CMD       = XIRIS_AVAILABLE and (XIRIS_DIR .. 'look-command-' .. XIRIS_GAME .. '.txt') or nil
local XIRIS_RESULT    = XIRIS_CMD and (XIRIS_CMD .. '.result') or nil
local XIRIS_VALUES    = XIRIS_CMD and (XIRIS_CMD .. '.values') or nil
local INSTANCE_TAG    = XIRIS_GAME or tostring(os_time())

-- -----------------------------------------------------------------------------
-- Pure-Lua XML Settings Persistence (addons/cleanshot/data/settings.xml)
-- Zero external library bloat; never writes on load (multibox-safe).
-- -----------------------------------------------------------------------------
local DATA_DIR      = windower.addon_path .. 'data/'
local SETTINGS_PATH = DATA_DIR .. 'settings.xml'
local LAST_DIR_FILE = DATA_DIR .. 'last_tl_dir.txt'
local STATUS_FILE   = DATA_DIR .. 'compile_status_' .. INSTANCE_TAG .. '.txt'

local settings = {
    -- Core CleanShot settings
    format                   = 'png',      -- png | jpg | bmp
    hide_game_ui             = true,       -- Hide FFXI HUD via Scroll Lock
    hide_names               = true,       -- Hide PC/NPC/Mob names, stars & LS icon via /names off
    settle_ms                = 120,        -- Pre-capture settle delay in ms
    restore_console_activity = true,       -- Restore console_displayactivity 1 after capture
    notify_chat              = true,       -- Print confirmation line after capture
    auto_bind                = true,       -- Auto-bind sysrq (clean) & ^sysrq (raw)

    -- Photo Mode & XIris Boost settings
    photo_boost              = 'cinema',   -- cinema | subtle | off

    -- Timelapse defaults
    tl_outputs               = 'gif+mp4',  -- gif | mp4 | webp | gif+mp4 | gif+webp | all
    tl_fps                   = 10,         -- Output playback FPS (relaxed landscape pacing)
    tl_gif_width             = 960,        -- Output GIF/WebP width in pixels
    tl_mp4_width             = 1920,       -- Output MP4 width in pixels
    tl_settle_ms             = 550,        -- Ray-traced GI + DLSS settle time after XIris ack
    tl_keep_frames           = true,       -- Keep organized PNG frames for future re-encoding
    tl_discord_limit         = false,      -- Auto-fit GIF under 9.8 MB for Discord
    tl_default_boost         = 'off',      -- Default boost during timelapse: off | subtle | cinema
    tl_drag                  = 'soft',     -- ND-filter cloud shutter drag: off | soft | heavy
}

local function trim(s)
    return s_match(s, '^%s*(.-)%s*$')
end

local function load_settings()
    local f = io_open(SETTINGS_PATH, 'r')
    if not f then return end
    local content = f:read('*a')
    f:close()
    if not content then return end

    local function read_tag(tag)
        local val = s_match(content, '<' .. tag .. '>(.-)</' .. tag .. '>')
        return val and trim(val) or nil
    end

    local function read_bool(tag, key)
        local val = read_tag(tag)
        if val == 'true' then
            settings[key] = true
        elseif val == 'false' then
            settings[key] = false
        end
    end

    local function read_int(tag, key, lo, hi)
        local n = tonumber(read_tag(tag))
        if n then
            n = math_floor(n)
            if n < lo then n = lo end
            if n > hi then n = hi end
            settings[key] = n
        end
    end

    local fmt = read_tag('format')
    if fmt and VALID_FORMATS[s_lower(fmt)] then
        settings.format = s_lower(fmt)
    end

    read_bool('hide_game_ui', 'hide_game_ui')
    read_bool('hide_names', 'hide_names')
    read_bool('restore_console_activity', 'restore_console_activity')
    read_bool('notify_chat', 'notify_chat')
    read_bool('auto_bind', 'auto_bind')
    read_bool('tl_keep_frames', 'tl_keep_frames')
    read_bool('tl_discord_limit', 'tl_discord_limit')

    read_int('settle_ms', 'settle_ms', MIN_SETTLE_MS, MAX_SETTLE_MS)
    read_int('tl_fps', 'tl_fps', 1, 60)
    read_int('tl_gif_width', 'tl_gif_width', 240, 3840)
    read_int('tl_mp4_width', 'tl_mp4_width', 320, 3840)
    read_int('tl_settle_ms', 'tl_settle_ms', 150, 5000)

    local pb = read_tag('photo_boost')
    if pb then
        pb = s_lower(pb)
        if pb == 'off' or BOOST_PROFILES[pb] then
            settings.photo_boost = pb
        end
    end

    local tb = read_tag('tl_default_boost')
    if tb then
        tb = s_lower(tb)
        if tb == 'off' or BOOST_PROFILES[tb] then
            settings.tl_default_boost = tb
        end
    end

    local outs = read_tag('tl_outputs')
    if outs and outs ~= '' then
        settings.tl_outputs = s_lower(outs)
    end

    local dr = read_tag('tl_drag')
    if dr then
        dr = s_lower(dr)
        if dr == 'off' or dr == 'soft' or dr == 'heavy' then
            settings.tl_drag = dr
        end
    end
end

local function ensure_data_dir()
    if windower.create_dir then
        windower.create_dir(windower.addon_path .. 'data')
    end
end

local function save_settings()
    ensure_data_dir()
    local f = io_open(SETTINGS_PATH, 'w')
    if not f then
        add_to_chat(123, '[CleanShot] Failed to write settings to data/settings.xml.')
        return false
    end
    local lines = {
        '<?xml version="1.0" encoding="utf-8"?>',
        '<settings>',
        '    <global>',
        '        <format>' .. settings.format .. '</format>',
        '        <hide_game_ui>' .. tostring(settings.hide_game_ui) .. '</hide_game_ui>',
        '        <hide_names>' .. tostring(settings.hide_names) .. '</hide_names>',
        '        <settle_ms>' .. tostring(settings.settle_ms) .. '</settle_ms>',
        '        <restore_console_activity>' .. tostring(settings.restore_console_activity) .. '</restore_console_activity>',
        '        <notify_chat>' .. tostring(settings.notify_chat) .. '</notify_chat>',
        '        <auto_bind>' .. tostring(settings.auto_bind) .. '</auto_bind>',
        '        <photo_boost>' .. settings.photo_boost .. '</photo_boost>',
        '        <tl_outputs>' .. settings.tl_outputs .. '</tl_outputs>',
        '        <tl_fps>' .. tostring(settings.tl_fps) .. '</tl_fps>',
        '        <tl_gif_width>' .. tostring(settings.tl_gif_width) .. '</tl_gif_width>',
        '        <tl_mp4_width>' .. tostring(settings.tl_mp4_width) .. '</tl_mp4_width>',
        '        <tl_settle_ms>' .. tostring(settings.tl_settle_ms) .. '</tl_settle_ms>',
        '        <tl_keep_frames>' .. tostring(settings.tl_keep_frames) .. '</tl_keep_frames>',
        '        <tl_discord_limit>' .. tostring(settings.tl_discord_limit) .. '</tl_discord_limit>',
        '        <tl_default_boost>' .. settings.tl_default_boost .. '</tl_default_boost>',
        '        <tl_drag>' .. settings.tl_drag .. '</tl_drag>',
        '    </global>',
        '</settings>',
        '',
    }
    f:write(t_concat(lines, '\n'))
    f:close()
    return true
end

-- -----------------------------------------------------------------------------
-- Runtime State
-- -----------------------------------------------------------------------------
local phase                    = PHASE_IDLE
local phase_start_clock        = 0
local phase_frames             = 0
local capture_start_clock      = 0
local last_capture_epoch       = 0      -- Guards Hook.dll's 1-second filename collision

-- Passive state trackers
local ffxi_ui_hidden           = false
local names_hidden             = false
local scrolllock_phys_down     = false
local synthetic_scrolllock     = false
local synthetic_scrolllock_end = 0
local synthetic_names          = false
local suppress_names_until     = 0

-- Single-shot transaction flags
local did_hide_ui              = false
local did_hide_names           = false
local did_silence_console      = false
local scrolllock_is_held       = false

-- Photo Mode state
local photo_mode               = false
local photo_hid_ui             = false
local photo_hid_names          = false
local photo_applied_boost      = false

-- Delayed countdown state
local countdown_target         = nil
local countdown_last_whole     = nil

-- XIris non-blocking IPC command queue
local xiris_queue              = {}
local xiris_inflight           = nil    -- { cmd = str, sent_at = num }
local xiris_next_poll          = 0

-- XIris Atmospheric Boost snapshot/state
local boost_active_profile     = nil    -- nil | 'cinema' | 'subtle'
local boost_saved_values       = nil    -- { shafts, shaft_strength, streaks, air_fog, mist }

-- Timelapse engine state
local tl_phase                 = TL_IDLE
local tl_job                   = nil    -- active run configuration & progress
local tl_phase_clock           = 0
local tl_phase_frames          = 0
local tl_pan_key_held          = nil
local tl_sun_saved             = nil    -- { sun_stage, sun_hour, sun_run }

-- Magic Viewfinder HUD (raw windower.text C-API: visible to user, skipped by Hook.dll hide!)
local HUD_NAME                 = 'cleanshot_tl_hud'
local hud_created              = false

-- Background FFmpeg compile completion watcher
local compile_watch_until      = 0
local compile_next_poll        = 0

-- -----------------------------------------------------------------------------
-- Messaging & JSON Escaping Helpers
-- -----------------------------------------------------------------------------
local function msg(text, color)
    add_to_chat(color or 207, '[CleanShot] ' .. text)
end

local function json_escape(s)
    s = tostring(s or '')
    s = s_gsub(s, '\\', '\\\\')
    s = s_gsub(s, '"', '\\"')
    s = s_gsub(s, '\n', '\\n')
    s = s_gsub(s, '\r', '\\r')
    return s
end

local function format_hour_hm(h)
    h = h % 24.0
    local whole = math_floor(h)
    local mins  = math_floor((h - whole) * 60.0 + 0.5)
    if mins >= 60 then
        mins = 0
        whole = (whole + 1) % 24
    end
    return s_format('%02d:%02d', whole, mins)
end

local function parse_hour_token(tok)
    if not tok then return nil end
    local hh, mm = s_match(tok, '^(%d+):(%d+)$')
    if hh and mm then
        hh = tonumber(hh)
        mm = tonumber(mm)
        if hh and mm and hh >= 0 and hh <= 24 and mm >= 0 and mm < 60 then
            return hh + (mm / 60.0)
        end
        return nil
    end
    local dec = tonumber(tok)
    if dec and dec >= 0 and dec <= 24 then
        return dec
    end
    return nil
end

-- -----------------------------------------------------------------------------
-- Magic Viewfinder HUD (Zero-Bloat Native windower.text API)
-- -----------------------------------------------------------------------------
local function ensure_hud()
    if hud_created then return end
    hud_created = true
    windower.text.create(HUD_NAME)
    local ws = get_wsettings()
    local x = ws and math_floor((ws.ui_x_res or 1920) * 0.5 - 230) or 700
    if x < 20 then x = 20 end
    windower.text.set_location(HUD_NAME, x, 14)
    windower.text.set_font(HUD_NAME, 'Consolas')
    windower.text.set_font_size(HUD_NAME, 11)
    windower.text.set_bold(HUD_NAME, true)
    windower.text.set_color(HUD_NAME, 255, 255, 232, 160)
    windower.text.set_bg_color(HUD_NAME, 195, 12, 16, 26)
    windower.text.set_bg_visibility(HUD_NAME, true)
    windower.text.set_bg_border_size(HUD_NAME, 7)
    windower.text.set_stroke_width(HUD_NAME, 1)
    windower.text.set_stroke_color(HUD_NAME, 210, 0, 0, 0)
    windower.text.set_visibility(HUD_NAME, false)
end

local function update_hud(text)
    ensure_hud()
    windower.text.set_text(HUD_NAME, text)
    windower.text.set_visibility(HUD_NAME, true)
end

local function hide_hud()
    if not hud_created then return end
    windower.text.set_visibility(HUD_NAME, false)
end

local function destroy_hud()
    if not hud_created then return end
    windower.text.delete(HUD_NAME)
    hud_created = false
end

-- -----------------------------------------------------------------------------
-- XIris Live IPC Helpers (Cooperative with xiris.lua & blackout.lua)
-- -----------------------------------------------------------------------------
local function read_xiris_values()
    if not XIRIS_AVAILABLE or not XIRIS_VALUES then return nil end
    local f = io_open(XIRIS_VALUES, 'r')
    if not f then return nil end
    local content = f:read('*a')
    f:close()
    if not content then return nil end

    local vals = {}
    for line in s_gmatch(content, '[^\r\n]+') do
        local k, v = s_match(line, '^([%w_]+)=(.*)$')
        if k then
            vals[k] = v
        end
    end
    return vals
end

local function xiris_enqueue(cmd)
    if not XIRIS_AVAILABLE or not cmd then return end
    xiris_queue[#xiris_queue + 1] = cmd
end

local function xiris_queue_idle()
    return (xiris_inflight == nil) and (#xiris_queue == 0)
end

local function xiris_poll(now)
    if not XIRIS_AVAILABLE then
        xiris_queue = {}
        xiris_inflight = nil
        return
    end
    if now < xiris_next_poll then return end
    xiris_next_poll = now + XIRIS_POLL_INTERVAL

    if xiris_inflight then
        local rf = io_open(XIRIS_RESULT, 'r')
        if rf then
            rf:close()
            xiris_inflight = nil
        elseif (now - xiris_inflight.sent_at) > XIRIS_ACK_TIMEOUT then
            xiris_inflight = nil
        else
            return
        end
    end

    if #xiris_queue == 0 then return end

    -- Never overwrite an unclaimed command from xiris.lua or blackout.lua
    local busy = io_open(XIRIS_CMD, 'r')
    if busy then
        busy:close()
        return
    end

    local cmd = t_remove(xiris_queue, 1)
    os_remove(XIRIS_RESULT)
    local wf = io_open(XIRIS_CMD, 'w')
    if not wf then
        -- Put back at head and retry next poll
        t_insert(xiris_queue, 1, cmd)
        return
    end
    wf:write(cmd .. '\n')
    wf:close()
    xiris_inflight = { cmd = cmd, sent_at = now }
end

local function xiris_flush_blocking_best_effort()
    -- Used only during unload/logout to push critical restore commands quickly
    if not XIRIS_AVAILABLE or #xiris_queue == 0 then return end
    local combined = t_concat(xiris_queue, '\n')
    xiris_queue = {}
    xiris_inflight = nil
    local wf = io_open(XIRIS_CMD, 'w')
    if wf then
        wf:write(combined .. '\n')
        wf:close()
    end
end

-- -----------------------------------------------------------------------------
-- XIris Atmospheric Boost Snapshot / Apply / Restore
-- -----------------------------------------------------------------------------
local function snapshot_boost_values()
    if boost_saved_values then return true end
    local vals = read_xiris_values()
    if not vals then return false end
    boost_saved_values = {
        shafts         = tonumber(vals.shafts) or 1,
        shaft_strength = tonumber(vals.shaft_strength) or 0.50,
        streaks        = tonumber(vals.streaks) or 0.10,
        air_fog        = tonumber(vals.air_fog) or 0.00,
        mist           = tonumber(vals.mist) or 0.00,
    }
    return true
end

local function apply_xiris_boost(profile_name)
    if not XIRIS_AVAILABLE then
        return false, 'XIris is not active in this client.'
    end
    local prof = BOOST_PROFILES[profile_name]
    if not prof then
        return false, 'Unknown boost profile: ' .. tostring(profile_name)
    end
    snapshot_boost_values()
    xiris_enqueue(prof.shafts == 1 and 'shafts on' or 'shafts off')
    xiris_enqueue(s_format('shafts strength %.2f', prof.shaft_strength))
    xiris_enqueue(s_format('shafts streaks %.2f', prof.streaks))
    xiris_enqueue(s_format('shafts fog %.2f', prof.air_fog))
    xiris_enqueue(s_format('mist %.2f', prof.mist))
    boost_active_profile = profile_name
    return true
end

local function restore_xiris_boost()
    if not boost_active_profile or not boost_saved_values then
        boost_active_profile = nil
        boost_saved_values = nil
        return false
    end
    local sv = boost_saved_values
    xiris_enqueue(s_format('shafts strength %.3f', sv.shaft_strength))
    xiris_enqueue(s_format('shafts streaks %.3f', sv.streaks))
    xiris_enqueue(s_format('shafts fog %.3f', sv.air_fog))
    xiris_enqueue(s_format('mist %.3f', sv.mist))
    xiris_enqueue(sv.shafts == 1 and 'shafts on' or 'shafts off')
    boost_active_profile = nil
    boost_saved_values = nil
    return true
end

-- -----------------------------------------------------------------------------
-- XIris Sun Snapshot / Restore
-- -----------------------------------------------------------------------------
local function snapshot_sun_values()
    local vals = read_xiris_values()
    if not vals then return nil end
    tl_sun_saved = {
        sun_stage = tonumber(vals.sun_stage) or 0,
        sun_hour  = tonumber(vals.sun_hour) or 12.0,
        sun_run   = tonumber(vals.sun_run) or 0,
    }
    return vals
end

local function restore_sun_values()
    if not tl_sun_saved then return end
    local sv = tl_sun_saved
    tl_sun_saved = nil
    xiris_enqueue(s_format('sun hour %.3f', sv.sun_hour))
    xiris_enqueue(sv.sun_stage == 1 and 'sun stage on' or 'sun stage off')
    xiris_enqueue(sv.sun_run == 1 and 'sun run on' or 'sun run off')
end

-- -----------------------------------------------------------------------------
-- Input & Bind Helpers
-- -----------------------------------------------------------------------------
local function release_scrolllock_now()
    if scrolllock_is_held then
        send_command('setkey scrolllock up')
        scrolllock_is_held = false
    end
    synthetic_scrolllock = false
end

local function release_pan_key_now()
    if tl_pan_key_held then
        send_command('setkey ' .. tl_pan_key_held .. ' up')
        tl_pan_key_held = nil
    end
end

local function pulse_scrolllock_async()
    synthetic_scrolllock_end = os_clock() + 0.25
    send_command('setkey scrolllock down; wait 0.05; setkey scrolllock up')
end

local function send_names_command(state_str)
    synthetic_names = true
    suppress_names_until = os_clock() + NAMES_SUPPRESS_WINDOW
    send_command('input /names ' .. state_str)
    synthetic_names = false
end

local function apply_binds()
    if not settings.auto_bind then return end
    send_command('bind sysrq cleanshot take')
    send_command('bind ^sysrq cleanshot raw')
end

local function restore_default_binds()
    if not settings.auto_bind then return end
    send_command('bind sysrq screenshot png hide')
    send_command('bind ^sysrq screenshot png')
end

-- -----------------------------------------------------------------------------
-- Compiler Invocation & Completion Watcher
-- -----------------------------------------------------------------------------
local function launch_compiler_job(job_tbl)
    ensure_data_dir()
    os_remove(STATUS_FILE)

    local job_path = DATA_DIR .. 'job_' .. INSTANCE_TAG .. '_' .. tostring(os_time()) .. '.json'
    local f = io_open(job_path, 'w')
    if not f then
        msg('Failed to write timelapse job manifest.', 123)
        return false
    end

    local lines = {
        '{',
        '  "mode": "' .. json_escape(job_tbl.mode or 'capture') .. '",',
        '  "windower_path": "' .. json_escape(windower.windower_path) .. '",',
        '  "screenshots_dir": "' .. json_escape(windower.windower_path .. 'screenshots') .. '",',
        '  "status_file": "' .. json_escape(STATUS_FILE) .. '",',
        '  "last_dir_file": "' .. json_escape(LAST_DIR_FILE) .. '",',
        '  "format": "' .. json_escape(job_tbl.format or settings.format) .. '",',
        '  "fps": ' .. tostring(job_tbl.fps or settings.tl_fps) .. ',',
        '  "gif_width": ' .. tostring(job_tbl.gif_width or settings.tl_gif_width) .. ',',
        '  "mp4_width": ' .. tostring(job_tbl.mp4_width or settings.tl_mp4_width) .. ',',
        '  "outputs": "' .. json_escape(job_tbl.outputs or settings.tl_outputs) .. '",',
        '  "loop_mode": "' .. json_escape(job_tbl.loop_mode or 'loop') .. '",',
        '  "shutter_drag": "' .. json_escape(job_tbl.shutter_drag or settings.tl_drag) .. '",',
        '  "discord_limit_mb": ' .. tostring(job_tbl.discord_limit and 9.8 or 0.0) .. ',',
        '  "keep_frames": ' .. tostring(job_tbl.keep_frames ~= false) .. ',',
    }

    if job_tbl.mode == 'reencode' then
        lines[#lines + 1] = '  "run_dir": "' .. json_escape(job_tbl.run_dir) .. '",'
    else
        lines[#lines + 1] = '  "start_epoch": ' .. tostring(job_tbl.start_epoch or 0) .. ','
        lines[#lines + 1] = '  "end_epoch": ' .. tostring(job_tbl.end_epoch or 0) .. ','
        lines[#lines + 1] = '  "expected_count": ' .. tostring(job_tbl.captured or 0) .. ','
        lines[#lines + 1] = '  "zone_id": ' .. tostring(job_tbl.zone_id or 0) .. ','
        lines[#lines + 1] = '  "preset": "' .. json_escape(job_tbl.preset or 'custom') .. '",'
        lines[#lines + 1] = '  "start_hour": ' .. s_format('%.3f', job_tbl.start_h or 0) .. ','
        lines[#lines + 1] = '  "end_hour": ' .. s_format('%.3f', job_tbl.end_h or 24) .. ','
        lines[#lines + 1] = '  "boost": "' .. json_escape(job_tbl.boost or 'off') .. '",'
        lines[#lines + 1] = '  "pan": "' .. json_escape(job_tbl.pan or 'none') .. '",'
    end

    lines[#lines + 1] = '  "cleanup_job": true'
    lines[#lines + 1] = '}'

    f:write(t_concat(lines, '\n'))
    f:close()

    local vbs = s_gsub(windower.addon_path .. 'run_compiler.vbs', '/', '\\')
    local job_win = s_gsub(job_path, '/', '\\')
    send_command('run C:\\Windows\\System32\\wscript.exe "' .. vbs .. '" "' .. job_win .. '"')

    compile_watch_until = os_clock() + COMPILE_POLL_TIMEOUT
    compile_next_poll = os_clock() + 1.0
    return true
end

local function poll_compile_status(now)
    if compile_watch_until == 0 then return end
    if now > compile_watch_until then
        compile_watch_until = 0
        return
    end
    if now < compile_next_poll then return end
    compile_next_poll = now + COMPILE_POLL_INTERVAL

    local f = io_open(STATUS_FILE, 'r')
    if not f then return end
    local line = f:read('*l')
    f:close()
    os_remove(STATUS_FILE)
    compile_watch_until = 0

    if not line then return end
    local kind, dir_str, summary = s_match(line, '^([^|]+)|([^|]*)|(.*)$')
    if kind == 'OK' then
        msg('Timelapse ready! ' .. summary, 158)
        if dir_str and dir_str ~= '' then
            msg('Saved in: ' .. dir_str, 207)
        end
    else
        msg('Timelapse compile error: ' .. (summary or line), 123)
    end
end

-- -----------------------------------------------------------------------------
-- Single-Shot Cleanup & Capture Entrypoints
-- -----------------------------------------------------------------------------
local function force_cleanup(reason)
    release_scrolllock_now()

    if did_hide_ui then
        ffxi_ui_hidden = false
        did_hide_ui = false
        pulse_scrolllock_async()
    end

    if did_hide_names then
        send_names_command('on')
        names_hidden = false
        did_hide_names = false
    end

    if did_silence_console then
        if settings.restore_console_activity then
            send_command('console_displayactivity 1')
        end
        did_silence_console = false
    end

    phase = PHASE_IDLE
    phase_frames = 0

    if reason then
        msg('Capture aborted (' .. reason .. '); UI restored.', 123)
    end
end

local function abort_timelapse(reason, silent)
    release_scrolllock_now()
    release_pan_key_now()
    hide_hud()

    local job = tl_job
    tl_job = nil
    tl_phase = TL_IDLE
    tl_phase_frames = 0

    -- Drop any pending `sun hour` commands before queueing restores
    xiris_queue = {}

    restore_sun_values()
    if job and job.applied_boost then
        restore_xiris_boost()
    end

    if job then
        if job.did_hide_names then
            send_names_command('on')
            names_hidden = false
        end
        if job.did_hide_ui then
            ffxi_ui_hidden = false
            pulse_scrolllock_async()
        end
        if job.did_silence_console and settings.restore_console_activity then
            send_command('console_displayactivity 1')
        end
    end

    if not silent and reason then
        msg('Timelapse stopped (' .. reason .. '); XIris & UI restored.', 123)
    end
end

local function begin_clean_capture()
    if phase ~= PHASE_IDLE or tl_phase ~= TL_IDLE then
        return
    end

    countdown_target = nil
    countdown_last_whole = nil

    local now = os_clock()
    local info = get_info()
    local logged_in = info and info.logged_in or false
    local chat_open = info and info.chat_open or false

    capture_start_clock = now
    did_hide_ui = false
    did_hide_names = false
    did_silence_console = false

    send_command('console_displayactivity 0')
    did_silence_console = true

    if logged_in and settings.hide_game_ui and (not chat_open) and (not ffxi_ui_hidden) then
        synthetic_scrolllock = true
        scrolllock_is_held = true
        did_hide_ui = true
        ffxi_ui_hidden = true
        send_command('setkey scrolllock down')
    end

    if logged_in and settings.hide_names and (not names_hidden) then
        did_hide_names = true
        names_hidden = true
        send_names_command('off')
    end

    phase_start_clock = now
    phase_frames = 0

    if did_hide_ui then
        phase = PHASE_HIDE_HOLD
    elseif did_hide_names then
        phase = PHASE_SETTLE
    else
        phase = PHASE_SNAP
    end
end

local function begin_raw_capture()
    if phase ~= PHASE_IDLE or tl_phase ~= TL_IDLE then
        return
    end
    capture_start_clock = os_clock()
    phase_start_clock = capture_start_clock
    phase_frames = 0
    phase = PHASE_RAW_SNAP
end

-- -----------------------------------------------------------------------------
-- Photo Mode Toggle (`//snap toggle` / `//snap photo [cinema|subtle|raw]`)
-- -----------------------------------------------------------------------------
local function toggle_photo_mode(override_boost)
    if phase ~= PHASE_IDLE or tl_phase ~= TL_IDLE then
        msg('Wait for active capture/timelapse to finish.', 123)
        return
    end

    local info = get_info()
    if not info or not info.logged_in then
        msg('Photo Mode is only available while logged in.', 123)
        return
    end

    if not photo_mode then
        photo_mode = true
        photo_hid_ui = false
        photo_hid_names = false
        photo_applied_boost = false

        send_command('showfps 0')

        if settings.hide_names and not names_hidden then
            send_names_command('off')
            names_hidden = true
            photo_hid_names = true
        end

        if settings.hide_game_ui and not info.chat_open and not ffxi_ui_hidden then
            ffxi_ui_hidden = true
            photo_hid_ui = true
            pulse_scrolllock_async()
        end

        local boost_choice = override_boost or settings.photo_boost
        if boost_choice == 'raw' or boost_choice == 'none' then
            boost_choice = 'off'
        end
        local boost_note = ''
        if XIRIS_AVAILABLE and boost_choice ~= 'off' and BOOST_PROFILES[boost_choice] then
            if apply_xiris_boost(boost_choice) then
                photo_applied_boost = true
                boost_note = ' + XIris ' .. boost_choice .. ' boost'
            end
        end

        msg('Photo Mode ON' .. boost_note .. ' — press Print Screen for clean shots, or //snap toggle to exit.')
    else
        photo_mode = false
        send_command('showfps 1')

        if photo_applied_boost then
            restore_xiris_boost()
            photo_applied_boost = false
        end

        if photo_hid_names and names_hidden then
            send_names_command('on')
            names_hidden = false
        end
        photo_hid_names = false

        if photo_hid_ui and ffxi_ui_hidden then
            ffxi_ui_hidden = false
            pulse_scrolllock_async()
        end
        photo_hid_ui = false

        msg('Photo Mode OFF — HUD & lighting restored.')
    end
end

-- -----------------------------------------------------------------------------
-- XIris Sun-Sweep Timelapse Entrypoint (`//snap tl ...`)
-- -----------------------------------------------------------------------------
local function compute_frame_hour(job, idx)
    -- idx is 1..job.total_frames
    local span = job.end_h - job.start_h
    if span <= 0 then
        -- Midnight crossing (e.g. 19.0 -> 5.5 = +10.5 hours)
        span = span + 24.0
    end
    local h
    if job.seamless_24 then
        -- Exclude duplicated 24.0 == 0.0 endpoint for a seamless infinite loop
        h = job.start_h + span * ((idx - 1) / job.total_frames)
    elseif job.total_frames <= 1 then
        h = job.start_h
    else
        h = job.start_h + span * ((idx - 1) / (job.total_frames - 1))
    end
    return h % 24.0
end

local function update_tl_hud()
    if not tl_job then return end
    local j = tl_job
    local done = j.captured
    local total = j.total_frames
    local pct = math_floor((done / math_max(1, total)) * 100 + 0.5)
    local cur_h = j.current_hour or j.start_h
    local eta_sec = math_max(0, math_ceil((total - done) * math_max(1.0, (j.settle_ms + 250) * 0.001)))
    local boost_tag = (j.boost ~= 'off') and (' | ' .. j.boost) or ''
    local pan_tag   = (j.pan ~= 'none') and (' | ' .. j.pan) or ''
    local text = s_format(
        'CleanShot TL [%s]  %d/%d (%d%%) | Sun %s (%.2fh) | ~%ds left%s%s | [ESC] Cancel',
        j.preset, done, total, pct, format_hour_hm(cur_h), cur_h, eta_sec, boost_tag, pan_tag
    )
    update_hud(text)
end

local function begin_timelapse(args)
    if phase ~= PHASE_IDLE or tl_phase ~= TL_IDLE then
        msg('Another capture or timelapse is already running. Use //snap cancel to abort.', 123)
        return
    end
    if not XIRIS_AVAILABLE then
        msg('XIris was not detected in this client (XIRIS_GAME/XIRIS_DIR unset). Timelapse requires XIris.', 123)
        return
    end

    local info = get_info()
    if not info or not info.logged_in then
        msg('Log in to a character before starting a timelapse.', 123)
        return
    end

    -- Parse preset OR custom <start_h> <end_h> plus free-order modifiers
    local preset_name = 'golden'
    local start_h, end_h, frames, loop_mode, seamless_24
    local outputs       = settings.tl_outputs
    local fps           = settings.tl_fps
    local gif_width     = settings.tl_gif_width
    local mp4_width     = settings.tl_mp4_width
    local settle_ms     = settings.tl_settle_ms
    local discord_limit = settings.tl_discord_limit
    local boost         = settings.tl_default_boost
    local shutter_drag  = settings.tl_drag
    local pan           = 'none'
    local keep_frames   = settings.tl_keep_frames

    local idx = 1
    local first = args[1] and s_lower(args[1]) or 'golden'

    if TL_PRESETS[first] then
        local p = TL_PRESETS[first]
        preset_name = first
        start_h     = p.start_h
        end_h       = p.end_h
        frames      = p.frames
        loop_mode   = p.loop_mode
        seamless_24 = p.seamless_24
        idx = 2
    else
        local sh = parse_hour_token(args[1])
        local eh = parse_hour_token(args[2])
        if sh and eh then
            preset_name = s_format('%dh-%dh', math_floor(sh), math_floor(eh))
            start_h     = sh
            end_h       = eh
            frames      = 60
            loop_mode   = 'loop'
            seamless_24 = (sh == 0 and eh == 24)
            idx = 3
        else
            msg('Usage: //snap tl <golden|dawn|day|sunset|night|24h> [frames] [flags...]', 123)
            msg('   or: //snap tl <start_hour> <end_hour> [frames] [pingpong|loop|crossfade] [boost] [gif|mp4|webp|all]', 123)
            return
        end
    end

    -- Parse optional trailing modifiers in any order
    for i = idx, #args do
        local tok = s_lower(args[i])
        local as_num = tonumber(tok)
        if as_num then
            frames = math_floor(as_num)
            if frames < 5 then frames = 5 end
            if frames > 600 then frames = 600 end
        elseif tok == 'loop' then
            loop_mode = 'loop'
        elseif tok == 'pingpong' or tok == 'boomerang' or tok == 'bounce' then
            loop_mode = 'pingpong'
        elseif tok == 'crossfade' or tok == 'fade' then
            loop_mode = 'crossfade'
        elseif tok == 'boost' or tok == 'cinema' then
            boost = 'cinema'
        elseif tok == 'subtle' then
            boost = 'subtle'
        elseif tok == 'noboost' or tok == 'raw' then
            boost = 'off'
        elseif tok == 'discord' then
            discord_limit = true
        elseif tok == 'drag' or tok == 'nd' or tok == 'dragsoft' then
            shutter_drag = 'soft'
        elseif tok == 'dragheavy' or tok == 'ndheavy' or tok == 'dreamy' then
            shutter_drag = 'heavy'
        elseif tok == 'nodrag' or tok == 'nond' then
            shutter_drag = 'off'
        elseif tok == 'panleft' or tok == 'left' then
            pan = 'left'
        elseif tok == 'panright' or tok == 'right' then
            pan = 'right'
        elseif tok == 'gif' or tok == 'mp4' or tok == 'webp' or tok == 'all'
            or tok == 'gif+mp4' or tok == 'gif+webp' or tok == 'mp4+webp' then
            outputs = tok
        elseif tok == 'keep' then
            keep_frames = true
        elseif tok == 'clean' or tok == 'nokeep' then
            keep_frames = false
        else
            local k, v = s_match(tok, '^([a-z0-9_]+)=(.+)$')
            if k == 'fps' and tonumber(v) then
                fps = math_max(1, math_min(60, math_floor(tonumber(v))))
            elseif (k == 'width' or k == 'w') and tonumber(v) then
                gif_width = math_max(240, math_min(3840, math_floor(tonumber(v))))
            elseif (k == 'mp4width' or k == 'mp4w') and tonumber(v) then
                mp4_width = math_max(320, math_min(3840, math_floor(tonumber(v))))
            elseif k == 'settle' and tonumber(v) then
                settle_ms = math_max(150, math_min(5000, math_floor(tonumber(v))))
            end
        end
    end

    -- Snapshot live XIris sun values (and warn if indoors)
    local vals = snapshot_sun_values()
    if vals and vals.state_zone_kind == 'indoors' then
        msg('Note: XIris reports this zone is INDOORS (sunbeams may not cast here). Running anyway...', 207)
    end

    local now = os_clock()
    local chat_open = info.chat_open or false

    tl_job = {
        mode                = 'capture',
        preset              = preset_name,
        start_h             = start_h,
        end_h               = end_h,
        total_frames        = frames,
        captured            = 0,
        frame_idx           = 1,
        current_hour        = start_h,
        seamless_24         = seamless_24,
        loop_mode           = loop_mode,
        outputs             = outputs,
        fps                 = fps,
        gif_width           = gif_width,
        mp4_width           = mp4_width,
        settle_ms           = settle_ms,
        discord_limit       = discord_limit,
        boost               = boost,
        shutter_drag        = shutter_drag,
        pan                 = pan,
        keep_frames         = keep_frames,
        format              = settings.format,
        zone_id             = info.zone or 0,
        start_epoch         = 0,
        end_epoch           = 0,
        did_hide_ui         = false,
        did_hide_names      = false,
        did_silence_console = false,
        applied_boost       = false,
    }

    -- 1. Silence console activity
    send_command('console_displayactivity 0')
    tl_job.did_silence_console = true

    -- 2. Hide FFXI native HUD once for the entire run
    if settings.hide_game_ui and (not chat_open) and (not ffxi_ui_hidden) then
        synthetic_scrolllock = true
        scrolllock_is_held = true
        ffxi_ui_hidden = true
        tl_job.did_hide_ui = true
        send_command('setkey scrolllock down')
    end

    -- 3. Hide /names once for the entire run
    if settings.hide_names and (not names_hidden) then
        names_hidden = true
        tl_job.did_hide_names = true
        send_names_command('off')
    end

    -- 4. Queue initial XIris setup: stop auto sun_run, hold sun stage, optional atmospheric boost
    xiris_enqueue('sun run off')
    xiris_enqueue('sun stage on')
    if boost ~= 'off' and BOOST_PROFILES[boost] then
        if apply_xiris_boost(boost) then
            tl_job.applied_boost = true
        end
    end

    tl_phase_clock = now
    tl_phase_frames = 0
    tl_phase = tl_job.did_hide_ui and TL_HIDE_HOLD or TL_INIT_WAIT

    msg(s_format(
        'Starting XIris timelapse [%s]: %s -> %s (%d frames, %s, %s%s). Press ESC or type //snap cancel to stop.',
        preset_name, format_hour_hm(start_h), format_hour_hm(end_h), frames, loop_mode, outputs,
        boost ~= 'off' and (', ' .. boost .. ' boost') or ''
    ), 158)
    update_tl_hud()
end

-- -----------------------------------------------------------------------------
-- Re-Encode Most Recent Timelapse (`//snap reencode [modifiers...]`)
-- -----------------------------------------------------------------------------
local function begin_reencode(args)
    local f = io_open(LAST_DIR_FILE, 'r')
    if not f then
        msg('No previous timelapse folder found to re-encode yet.', 123)
        return
    end
    local run_dir = f:read('*l')
    f:close()
    if not run_dir or trim(run_dir) == '' then
        msg('Saved timelapse path is empty.', 123)
        return
    end
    run_dir = trim(run_dir)

    local job = {
        mode          = 'reencode',
        run_dir       = run_dir,
        fps           = settings.tl_fps,
        gif_width     = settings.tl_gif_width,
        mp4_width     = settings.tl_mp4_width,
        outputs       = settings.tl_outputs,
        loop_mode     = 'loop',
        shutter_drag  = settings.tl_drag,
        discord_limit = settings.tl_discord_limit,
    }

    for i = 1, #args do
        local tok = s_lower(args[i])
        if tok == 'loop' then
            job.loop_mode = 'loop'
        elseif tok == 'pingpong' or tok == 'boomerang' or tok == 'bounce' then
            job.loop_mode = 'pingpong'
        elseif tok == 'crossfade' or tok == 'fade' then
            job.loop_mode = 'crossfade'
        elseif tok == 'discord' then
            job.discord_limit = true
        elseif tok == 'drag' or tok == 'nd' or tok == 'dragsoft' then
            job.shutter_drag = 'soft'
        elseif tok == 'dragheavy' or tok == 'ndheavy' or tok == 'dreamy' then
            job.shutter_drag = 'heavy'
        elseif tok == 'nodrag' or tok == 'nond' then
            job.shutter_drag = 'off'
        elseif tok == 'gif' or tok == 'mp4' or tok == 'webp' or tok == 'all'
            or tok == 'gif+mp4' or tok == 'gif+webp' or tok == 'mp4+webp' then
            job.outputs = tok
        else
            local k, v = s_match(tok, '^([a-z0-9_]+)=(.+)$')
            if k == 'fps' and tonumber(v) then
                job.fps = math_max(1, math_min(60, math_floor(tonumber(v))))
            elseif (k == 'width' or k == 'w') and tonumber(v) then
                job.gif_width = math_max(240, math_min(3840, math_floor(tonumber(v))))
            elseif (k == 'mp4width' or k == 'mp4w') and tonumber(v) then
                job.mp4_width = math_max(320, math_min(3840, math_floor(tonumber(v))))
            end
        end
    end

    if launch_compiler_job(job) then
        msg(s_format(
            'Re-encoding last timelapse (%s, %dfps, %dpx, %s)...',
            job.outputs, job.fps, job.gif_width, job.loop_mode
        ))
    end
end

-- -----------------------------------------------------------------------------
-- Frame-Locked Prerender Pump (Runs inside IDirect3DDevice8::BeginScene)
-- -----------------------------------------------------------------------------
local function step_single_shot(now)
    if (now - capture_start_clock) > WATCHDOG_TIMEOUT then
        force_cleanup('timeout')
        return
    end

    phase_frames = phase_frames + 1

    if phase == PHASE_HIDE_HOLD then
        if phase_frames >= KEY_HOLD_FRAMES and (now - phase_start_clock) >= KEY_HOLD_SECONDS then
            release_scrolllock_now()
            phase = PHASE_SETTLE
            phase_start_clock = now
            phase_frames = 0
        end

    elseif phase == PHASE_SETTLE then
        local settle_sec = settings.settle_ms * 0.001
        if phase_frames >= MIN_SETTLE_FRAMES and (now - phase_start_clock) >= settle_sec then
            phase = PHASE_SNAP
            phase_start_clock = now
            phase_frames = 0
        end

    elseif phase == PHASE_SNAP then
        local epoch = os_time()
        if epoch <= last_capture_epoch then
            return
        end
        last_capture_epoch = epoch

        -- Synchronous inside BeginScene() -> guaranteed before EndScene() & Present()
        send_command('screenshot ' .. settings.format .. ' hide')

        phase = PHASE_POST_SNAP
        phase_start_clock = now
        phase_frames = 0

    elseif phase == PHASE_POST_SNAP then
        if phase_frames >= POST_SNAP_FRAMES and (now - phase_start_clock) >= POST_SNAP_SECONDS then
            if did_hide_names then
                send_names_command('on')
                names_hidden = false
                did_hide_names = false
            end

            if did_hide_ui then
                synthetic_scrolllock = true
                scrolllock_is_held = true
                ffxi_ui_hidden = false
                send_command('setkey scrolllock down')
                phase = PHASE_RESTORE_HOLD
                phase_start_clock = now
                phase_frames = 0
            else
                phase = PHASE_RESTORE_FINISH
                phase_start_clock = now
                phase_frames = 0
            end
        end

    elseif phase == PHASE_RESTORE_HOLD then
        if phase_frames >= KEY_HOLD_FRAMES and (now - phase_start_clock) >= KEY_HOLD_SECONDS then
            release_scrolllock_now()
            did_hide_ui = false
            phase = PHASE_RESTORE_FINISH
            phase_start_clock = now
            phase_frames = 0
        end

    elseif phase == PHASE_RESTORE_FINISH then
        if phase_frames >= 2 then
            if did_silence_console then
                if settings.restore_console_activity then
                    send_command('console_displayactivity 1')
                end
                did_silence_console = false
            end
            phase = PHASE_IDLE
            phase_frames = 0

            if settings.notify_chat then
                msg(s_format('Saved clean %s screenshot.', settings.format:upper()))
            end
        end

    elseif phase == PHASE_RAW_SNAP then
        local epoch = os_time()
        if epoch <= last_capture_epoch then
            return
        end
        last_capture_epoch = epoch

        send_command('screenshot ' .. settings.format)
        phase = PHASE_IDLE
        phase_frames = 0

        if settings.notify_chat then
            msg(s_format('Saved raw %s screenshot (with UI).', settings.format:upper()))
        end
    end
end

local function step_timelapse(now)
    local j = tl_job
    if not j then
        tl_phase = TL_IDLE
        return
    end

    tl_phase_frames = tl_phase_frames + 1

    if tl_phase == TL_HIDE_HOLD then
        if tl_phase_frames >= KEY_HOLD_FRAMES and (now - tl_phase_clock) >= KEY_HOLD_SECONDS then
            release_scrolllock_now()
            tl_phase = TL_INIT_WAIT
            tl_phase_clock = now
            tl_phase_frames = 0
        end

    elseif tl_phase == TL_INIT_WAIT then
        if xiris_queue_idle() and tl_phase_frames >= MIN_SETTLE_FRAMES then
            tl_phase = TL_STEP_SEND
            tl_phase_clock = now
            tl_phase_frames = 0
        end

    elseif tl_phase == TL_STEP_SEND then
        local h = compute_frame_hour(j, j.frame_idx)
        j.current_hour = h
        xiris_enqueue(s_format('sun hour %.3f', h))
        update_tl_hud()

        tl_phase = TL_STEP_ACK
        tl_phase_clock = now
        tl_phase_frames = 0

    elseif tl_phase == TL_STEP_ACK then
        if xiris_queue_idle() then
            tl_phase = TL_STEP_SETTLE
            tl_phase_clock = now
            tl_phase_frames = 0
        end

    elseif tl_phase == TL_STEP_SETTLE then
        -- Wait for XIris ray-traced GI bounce convergence + DLSS temporal history flush
        local settle_sec = j.settle_ms * 0.001
        if tl_phase_frames >= MIN_SETTLE_FRAMES and (now - tl_phase_clock) >= settle_sec then
            tl_phase = TL_STEP_SNAP
            tl_phase_clock = now
            tl_phase_frames = 0
        end

    elseif tl_phase == TL_STEP_SNAP then
        local epoch = os_time()
        if epoch <= last_capture_epoch then
            return
        end
        last_capture_epoch = epoch

        if j.start_epoch == 0 then
            j.start_epoch = epoch
        end

        -- Synchronous inside BeginScene(): hides 100% of Windower overlays & our own HUD pill!
        send_command('screenshot ' .. j.format .. ' hide')

        tl_phase = TL_STEP_POST
        tl_phase_clock = now
        tl_phase_frames = 0

    elseif tl_phase == TL_STEP_POST then
        if tl_phase_frames >= POST_SNAP_FRAMES and (now - tl_phase_clock) >= POST_SNAP_SECONDS then
            j.captured = j.captured + 1
            j.end_epoch = os_time()
            update_tl_hud()

            if j.frame_idx >= j.total_frames then
                -- Finished capturing all frames! Begin clean restore.
                hide_hud()
                restore_sun_values()
                if j.applied_boost then
                    restore_xiris_boost()
                end
                if j.did_hide_names then
                    send_names_command('on')
                    names_hidden = false
                    j.did_hide_names = false
                end
                if j.did_hide_ui then
                    synthetic_scrolllock = true
                    scrolllock_is_held = true
                    ffxi_ui_hidden = false
                    send_command('setkey scrolllock down')
                    tl_phase = TL_FINISH_RESTORE_HOLD
                    tl_phase_clock = now
                    tl_phase_frames = 0
                else
                    tl_phase = TL_FINISH_DONE
                    tl_phase_clock = now
                    tl_phase_frames = 0
                end
            else
                j.frame_idx = j.frame_idx + 1
                if j.pan == 'left' or j.pan == 'right' then
                    tl_pan_key_held = (j.pan == 'left') and 'numpad4' or 'numpad6'
                    send_command('setkey ' .. tl_pan_key_held .. ' down')
                    tl_phase = TL_PAN_HOLD
                    tl_phase_clock = now
                    tl_phase_frames = 0
                else
                    tl_phase = TL_STEP_SEND
                    tl_phase_clock = now
                    tl_phase_frames = 0
                end
            end
        end

    elseif tl_phase == TL_PAN_HOLD then
        if (now - tl_phase_clock) >= PAN_HOLD_SECONDS then
            release_pan_key_now()
            tl_phase = TL_STEP_SEND
            tl_phase_clock = now
            tl_phase_frames = 0
        end

    elseif tl_phase == TL_FINISH_RESTORE_HOLD then
        if tl_phase_frames >= KEY_HOLD_FRAMES and (now - tl_phase_clock) >= KEY_HOLD_SECONDS then
            release_scrolllock_now()
            j.did_hide_ui = false
            tl_phase = TL_FINISH_DONE
            tl_phase_clock = now
            tl_phase_frames = 0
        end

    elseif tl_phase == TL_FINISH_DONE then
        if tl_phase_frames >= 2 then
            if j.did_silence_console and settings.restore_console_activity then
                send_command('console_displayactivity 1')
            end
            local completed = j
            tl_job = nil
            tl_phase = TL_IDLE
            tl_phase_frames = 0

            msg(s_format(
                'Captured %d/%d frames! Encoding %s in background...',
                completed.captured, completed.total_frames, completed.outputs
            ), 158)
            launch_compiler_job(completed)
        end
    end
end

windower.register_event('prerender', function()
    -- Fast path: single branch check when completely idle (~2ns/frame)
    if phase == PHASE_IDLE
        and tl_phase == TL_IDLE
        and not countdown_target
        and xiris_inflight == nil
        and #xiris_queue == 0
        and compile_watch_until == 0 then
        return
    end

    local now = os_clock()

    if xiris_inflight ~= nil or #xiris_queue > 0 then
        xiris_poll(now)
    end

    if compile_watch_until ~= 0 then
        poll_compile_status(now)
    end

    if phase ~= PHASE_IDLE then
        step_single_shot(now)
        return
    end

    if tl_phase ~= TL_IDLE then
        step_timelapse(now)
        return
    end

    if countdown_target then
        local remaining = countdown_target - now
        if remaining <= 0 then
            countdown_target = nil
            countdown_last_whole = nil
            begin_clean_capture()
        else
            local whole = math_ceil(remaining)
            if whole ~= countdown_last_whole then
                countdown_last_whole = whole
                if whole <= 3 or (whole % 5 == 0) then
                    msg(s_format('Capturing in %d...', whole))
                end
            end
        end
    end
end)

-- -----------------------------------------------------------------------------
-- Passive State Trackers (Manual Scroll Lock & Manual /names)
-- -----------------------------------------------------------------------------
windower.register_event('keyboard', function(dik, down, flags, blocked)
    -- Instant one-key abort during active timelapse (works even with FFXI HUD hidden!)
    if dik == DIK_ESCAPE and down and not blocked then
        if tl_phase ~= TL_IDLE then
            abort_timelapse('cancelled via ESC', false)
            return true
        elseif countdown_target then
            countdown_target = nil
            countdown_last_whole = nil
            msg('Scheduled screenshot cancelled (ESC).')
            return true
        end
    end

    if dik ~= DIK_SCROLL_LOCK then return end
    if synthetic_scrolllock or os_clock() < synthetic_scrolllock_end then return end

    if not down then
        scrolllock_phys_down = false
        return
    end

    if blocked or scrolllock_phys_down then return end
    local info = get_info()
    if not info or not info.logged_in or info.chat_open then return end

    scrolllock_phys_down = true
    ffxi_ui_hidden = not ffxi_ui_hidden
end)

windower.register_event('outgoing text', function(original, modified, blocked)
    if blocked or synthetic_names or not original then return end
    local trimmed = trim(s_lower(original))
    if trimmed == '/names off' then
        names_hidden = true
    elseif trimmed == '/names on' then
        names_hidden = false
    elseif trimmed == '/names' then
        names_hidden = not names_hidden
    end
end)

windower.register_event('incoming text', function(original, modified, original_mode, modified_mode, blocked)
    if blocked then return end
    if os_clock() > suppress_names_until then return end
    if not original then return end

    if original_mode == 121 or original_mode == 148 or original_mode == 206 or original_mode == 207 then
        local low = s_lower(original)
        if s_find(low, 'character names', 1, true) or s_find(low, 'name display', 1, true) then
            return true
        end
    end
end)

-- -----------------------------------------------------------------------------
-- Lifecycle Events
-- -----------------------------------------------------------------------------
windower.register_event('load', function()
    load_settings()
    apply_binds()
end)

windower.register_event('unload', function()
    countdown_target = nil
    countdown_last_whole = nil
    if tl_phase ~= TL_IDLE then
        abort_timelapse(nil, true)
    end
    if phase ~= PHASE_IDLE then
        force_cleanup(nil)
    end
    if photo_mode then
        send_command('showfps 1')
        if photo_applied_boost then
            restore_xiris_boost()
            photo_applied_boost = false
        end
        if photo_hid_names and names_hidden then
            send_names_command('on')
        end
        if photo_hid_ui and ffxi_ui_hidden then
            send_command('setkey scrolllock down; wait 0.05; setkey scrolllock up')
        end
        photo_mode = false
    elseif boost_active_profile then
        restore_xiris_boost()
    end
    xiris_flush_blocking_best_effort()
    destroy_hud()
    restore_default_binds()
end)

windower.register_event('logout', function()
    countdown_target = nil
    countdown_last_whole = nil
    if tl_phase ~= TL_IDLE then
        abort_timelapse(nil, true)
    end
    if phase ~= PHASE_IDLE then
        force_cleanup(nil)
    end
    if photo_mode then
        send_command('showfps 1')
        if photo_applied_boost then
            restore_xiris_boost()
            photo_applied_boost = false
        end
        photo_mode = false
        photo_hid_ui = false
        photo_hid_names = false
    elseif boost_active_profile then
        restore_xiris_boost()
    end
    xiris_flush_blocking_best_effort()
    hide_hud()
    ffxi_ui_hidden = false
    names_hidden = false
end)

-- -----------------------------------------------------------------------------
-- Addon Commands (`//cleanshot`, `//cshot`, `//snap`)
-- -----------------------------------------------------------------------------
local function show_help()
    msg('CleanShot v2.0 (aliases: //cleanshot, //cshot, //snap):')
    msg('  Print Screen / //snap         : Clean screenshot (hides FFXI HUD, /names & all Windower UI)')
    msg('  Ctrl+PrtSc / //snap raw       : Raw screenshot (keeps HUD & overlays)')
    msg('  //snap <sec>                  : Countdown clean shot (e.g. //snap 3)')
    msg('  //snap photo [cinema|subtle|raw] : Toggle Photo Mode (hides HUD/names/FPS + optional XIris boost)')
    msg('  //snap boost [cinema|subtle|off] : Live-toggle XIris god-ray & mist atmospheric boost')
    msg('  //snap tl <preset> [frames] [flags...] : Start XIris sun-sweep timelapse -> GIF/MP4/WebP')
    msg('     Presets: golden (14-19h), dawn (4:30-9:30), day (6-18:30), sunset (16-20:30), night, 24h')
    msg('     Custom : //snap tl 13:30 18:00 60 pingpong boost gif+mp4 fps=20 width=960')
    msg('     Flags  : loop | pingpong | crossfade | boost | subtle | drag | dragheavy | nodrag | discord | panleft | panright')
    msg('              gif | mp4 | webp | gif+mp4 | all | fps=N | width=N | settle=MS')
    msg('  //snap reencode [flags...]    : Re-encode last timelapse with new fps/width/loop/format')
    msg('  //snap cancel                 : Cancel active countdown, capture, or timelapse')
    msg('  //snap status                 : Show settings, XIris status, and tracked states')
end

local function show_status()
    msg(s_format(
        'Shot -> Format:%s | HideHUD:%s | HideNames:%s | Delay:%dms | Notify:%s',
        settings.format:upper(),
        settings.hide_game_ui and 'ON' or 'OFF',
        settings.hide_names and 'ON' or 'OFF',
        settings.settle_ms,
        settings.notify_chat and 'ON' or 'OFF'
    ))
    msg(s_format(
        'XIris -> Detected:%s | PhotoBoost:%s | ActiveBoost:%s',
        XIRIS_AVAILABLE and 'YES' or 'NO',
        settings.photo_boost,
        boost_active_profile or 'off'
    ))
    msg(s_format(
        'Timelapse -> Outputs:%s | FPS:%d | GIF:%dpx | MP4:%dpx | Drag:%s | Settle:%dms | KeepPNG:%s | DiscordCap:%s',
        settings.tl_outputs,
        settings.tl_fps,
        settings.tl_gif_width,
        settings.tl_mp4_width,
        settings.tl_drag,
        settings.tl_settle_ms,
        settings.tl_keep_frames and 'ON' or 'OFF',
        settings.tl_discord_limit and 'ON' or 'OFF'
    ))
    msg(s_format(
        'Tracked -> FFXI HUD:%s | /names:%s | PhotoMode:%s | TL:%s',
        ffxi_ui_hidden and 'HIDDEN' or 'VISIBLE',
        names_hidden and 'OFF' or 'ON',
        photo_mode and 'ON' or 'OFF',
        tl_phase ~= TL_IDLE and 'RUNNING' or 'IDLE'
    ))
end

local function parse_toggle(arg, current)
    if arg == 'on' or arg == 'true' or arg == '1' then return true end
    if arg == 'off' or arg == 'false' or arg == '0' then return false end
    return not current
end

windower.register_event('addon command', function(cmd, ...)
    local args = {...}
    local sub  = cmd and s_lower(cmd) or 'take'
    local arg1 = args[1] and s_lower(args[1]) or nil

    -- `//snap 3` shorthand for delayed capture
    local delay_sec = tonumber(sub)
    if delay_sec then
        if delay_sec <= 0 then
            begin_clean_capture()
        else
            if delay_sec > 60 then delay_sec = 60 end
            countdown_target = os_clock() + delay_sec
            countdown_last_whole = math_ceil(delay_sec)
            msg(s_format('Clean screenshot scheduled in %d second(s)...', countdown_last_whole))
        end
        return
    end

    if sub == 'take' or sub == 'capture' or sub == 'shot' or sub == 'clean' then
        begin_clean_capture()

    elseif sub == 'raw' or sub == 'full' or sub == 'ui_shot' then
        begin_raw_capture()

    elseif sub == 'cancel' or sub == 'stop' or sub == 'abort' then
        if tl_phase ~= TL_IDLE then
            abort_timelapse('cancelled by user', false)
        elseif countdown_target then
            countdown_target = nil
            countdown_last_whole = nil
            msg('Scheduled screenshot cancelled.')
        elseif phase ~= PHASE_IDLE then
            force_cleanup('cancelled')
        else
            msg('Nothing active to cancel.')
        end

    elseif sub == 'toggle' or sub == 'photo' or sub == 'photomode' then
        toggle_photo_mode(arg1)

    elseif sub == 'boost' then
        if not XIRIS_AVAILABLE then
            msg('XIris is not active in this client.', 123)
            return
        end
        if arg1 == 'off' or arg1 == 'reset' or arg1 == 'restore' or (not arg1 and boost_active_profile) then
            if restore_xiris_boost() then
                msg('XIris atmospheric boost OFF — restored original values.')
            else
                msg('XIris atmospheric boost is already OFF.')
            end
        else
            local prof = (arg1 and BOOST_PROFILES[arg1]) and arg1 or 'cinema'
            local ok, err = apply_xiris_boost(prof)
            if ok then
                msg('XIris atmospheric boost ON (' .. prof .. ') — run //snap boost off to restore.')
            else
                msg(err or 'Failed to apply boost.', 123)
            end
        end

    elseif sub == 'photoboost' then
        if arg1 == 'off' or arg1 == 'cinema' or arg1 == 'subtle' then
            settings.photo_boost = arg1
            save_settings()
            msg('Photo Mode default XIris boost set to: ' .. arg1 .. '.')
        else
            msg('Usage: //snap photoboost <cinema|subtle|off>', 123)
        end

    elseif sub == 'tl' or sub == 'timelapse' then
        if arg1 == 'stop' or arg1 == 'cancel' or arg1 == 'abort' then
            if tl_phase ~= TL_IDLE then
                abort_timelapse('cancelled by user', false)
            else
                msg('No timelapse is currently running.')
            end
        else
            begin_timelapse(args)
        end

    elseif sub == 'reencode' or sub == 'recompile' then
        begin_reencode(args)

    elseif sub == 'tloutputs' or sub == 'tlout' then
        if arg1 and (arg1 == 'gif' or arg1 == 'mp4' or arg1 == 'webp' or arg1 == 'all'
            or arg1 == 'gif+mp4' or arg1 == 'gif+webp' or arg1 == 'mp4+webp') then
            settings.tl_outputs = arg1
            save_settings()
            msg('Default timelapse outputs set to: ' .. arg1 .. '.')
        else
            msg('Usage: //snap tloutputs <gif|mp4|webp|gif+mp4|gif+webp|all>', 123)
        end

    elseif sub == 'tlfps' then
        local n = tonumber(arg1)
        if n then
            settings.tl_fps = math_max(1, math_min(60, math_floor(n)))
            save_settings()
            msg(s_format('Default timelapse FPS set to %d.', settings.tl_fps))
        else
            msg(s_format('Current timelapse FPS: %d. Usage: //snap tlfps <1..60>', settings.tl_fps))
        end

    elseif sub == 'tlwidth' then
        local n = tonumber(arg1)
        if n then
            settings.tl_gif_width = math_max(240, math_min(3840, math_floor(n)))
            save_settings()
            msg(s_format('Default timelapse GIF/WebP width set to %dpx.', settings.tl_gif_width))
        else
            msg(s_format('Current timelapse GIF width: %dpx. Usage: //snap tlwidth <240..3840>', settings.tl_gif_width))
        end

    elseif sub == 'tlsettle' then
        local n = tonumber(arg1)
        if n then
            settings.tl_settle_ms = math_max(150, math_min(5000, math_floor(n)))
            save_settings()
            msg(s_format('Timelapse GI/DLSS settle delay set to %dms.', settings.tl_settle_ms))
        else
            msg(s_format('Current timelapse settle: %dms. Usage: //snap tlsettle <150..5000>', settings.tl_settle_ms))
        end

    elseif sub == 'tlkeep' then
        settings.tl_keep_frames = parse_toggle(arg1, settings.tl_keep_frames)
        save_settings()
        msg('Keep raw PNG frames after timelapse encode: ' .. (settings.tl_keep_frames and 'ON' or 'OFF') .. '.')

    elseif sub == 'tldiscord' then
        settings.tl_discord_limit = parse_toggle(arg1, settings.tl_discord_limit)
        save_settings()
        msg('Discord <10 MB GIF auto-fit: ' .. (settings.tl_discord_limit and 'ON' or 'OFF') .. '.')

    elseif sub == 'tlboost' then
        if arg1 == 'off' or arg1 == 'cinema' or arg1 == 'subtle' then
            settings.tl_default_boost = arg1
            save_settings()
            msg('Default timelapse XIris boost set to: ' .. arg1 .. '.')
        else
            msg('Usage: //snap tlboost <cinema|subtle|off>', 123)
        end

    elseif sub == 'tldrag' or sub == 'tlnd' then
        if arg1 == 'off' or arg1 == 'soft' or arg1 == 'heavy' then
            settings.tl_drag = arg1
            save_settings()
            msg('Default timelapse ND-filter shutter drag set to: ' .. arg1 .. '.')
        elseif arg1 == 'on' then
            settings.tl_drag = 'soft'
            save_settings()
            msg('Default timelapse ND-filter shutter drag set to: soft.')
        else
            msg('Usage: //snap tldrag <off|soft|heavy>', 123)
        end

    elseif sub == 'format' or sub == 'fmt' then
        if arg1 and VALID_FORMATS[arg1] then
            settings.format = arg1
            save_settings()
            msg('Screenshot format set to ' .. settings.format:upper() .. '.')
        else
            msg('Invalid format. Use: png, jpg, or bmp.', 123)
        end

    elseif sub == 'names' then
        settings.hide_names = parse_toggle(arg1, settings.hide_names)
        save_settings()
        msg('Hide /names during capture: ' .. (settings.hide_names and 'ON' or 'OFF') .. '.')

    elseif sub == 'ui' or sub == 'hud' then
        settings.hide_game_ui = parse_toggle(arg1, settings.hide_game_ui)
        save_settings()
        msg('Hide FFXI HUD (Scroll Lock) during capture: ' .. (settings.hide_game_ui and 'ON' or 'OFF') .. '.')

    elseif sub == 'delay' or sub == 'settle' then
        local ms = tonumber(arg1)
        if ms then
            ms = math_floor(ms)
            if ms < MIN_SETTLE_MS then ms = MIN_SETTLE_MS end
            if ms > MAX_SETTLE_MS then ms = MAX_SETTLE_MS end
            settings.settle_ms = ms
            save_settings()
            msg(s_format('Pre-capture settle delay set to %d ms.', ms))
        else
            msg(s_format('Current settle delay: %d ms. Usage: //snap delay <50..2000>', settings.settle_ms))
        end

    elseif sub == 'notify' then
        settings.notify_chat = parse_toggle(arg1, settings.notify_chat)
        save_settings()
        msg('Post-capture chat notification: ' .. (settings.notify_chat and 'ON' or 'OFF') .. '.')

    elseif sub == 'console' then
        settings.restore_console_activity = parse_toggle(arg1, settings.restore_console_activity)
        save_settings()
        msg('Restore console_displayactivity after capture: ' .. (settings.restore_console_activity and 'ON' or 'OFF') .. '.')

    elseif sub == 'bind' or sub == 'autobind' then
        local new_val = parse_toggle(arg1, settings.auto_bind)
        if new_val ~= settings.auto_bind then
            if not new_val then
                restore_default_binds()
            end
            settings.auto_bind = new_val
            if new_val then
                apply_binds()
            end
            save_settings()
        elseif new_val then
            apply_binds()
        end
        msg('Auto-bind Print Screen (sysrq): ' .. (settings.auto_bind and 'ON' or 'OFF') .. '.')

    elseif sub == 'sync' then
        if arg1 == 'hidden' or arg1 == 'h' or arg1 == 'off' then
            ffxi_ui_hidden = true
        elseif arg1 == 'visible' or arg1 == 'v' or arg1 == 'on' then
            ffxi_ui_hidden = false
        else
            ffxi_ui_hidden = not ffxi_ui_hidden
        end
        msg('Synced tracked FFXI HUD state to: ' .. (ffxi_ui_hidden and 'HIDDEN' or 'VISIBLE') .. '.')

    elseif sub == 'status' then
        show_status()

    elseif sub == 'help' or sub == '?' then
        show_help()

    else
        msg('Unknown subcommand "' .. tostring(cmd) .. '". Type //snap help for usage.', 123)
    end
end)
