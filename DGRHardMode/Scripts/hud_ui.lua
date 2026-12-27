-- DGR-HardMode Stage 3 (v1.0) Native UMG HUD Overlay
-- Subscribes to UIHooks events cleanly (zero gameplay logic here).
-- Crash-safe GC design:
--   - All textures are permanently pinned to UImage widgets inside a UOverlay (UPROPERTY refs),
--     so UE5 GC never collects them and ImportFileAsTexture2D runs only ONCE per session/map.
--   - Event-driven updates (no periodic LoopAsync hammering ExecuteInGameThread).
--   - Shown strictly during active Hard-mode duels (hidden in title/bar/shop/menu).
--   - Supports drop-in PNG plates (turn_bg.png, trick_counter_bg.png, pip_on.png, pip_off.png)
--     with clean fallback styling until custom plates are provided.
-- Rule: All technical console logs are strictly EN; player-facing UMG labels use I18N (RU/EN).
local Config = require("config")
local Helpers = require("helpers")
local I18N = require("i18n")
local UIHooks = require("ui_hooks")
local PlayerRules = require("player_rules")
local TurnManager = require("turn_manager")

local HudUI = {}

local logger_fn = nil
local initialized = false
local hooked = {}
local bp_hook_targets = {}
local all_bp_hooked = false

-- Live UMG object references
local root_widget = nil
local root_canvas = nil
local turn_container = nil
local turn_canvas_slot = nil
local icon_player_img = nil
local icon_player2_img = nil
local icon_fam_img = nil
local turn_pill_border = nil
local turn_text_block = nil
local trick_container = nil
local trick_canvas_slot = nil
local trick_text_block = nil
local pip_slots = {} -- array of { on_w = widget, off_w = widget, border = widget }

-- Per-phase CanvasPanelSlot coordinates (1920x1080):
--   "framed"  = SelectTrickCard (gothic picture frame)
--   "default" = all other duel phases (SuggestChangeRules / PlayDrinkToBoard / SelectGlass* / Cheer)
local TURN_POS_DEFAULT    = { X = -20.0,  Y = 6.0   }
local TURN_POS_FRAMED     = { X = -138.0, Y = 144.0 }
local TRICK_POS_DEFAULT   = { X = 18.0,   Y = 0.0   }
local TRICK_POS_FRAMED    = { X = 140.0,  Y = 0.0   }
local LAYOUT_ANIM_SECONDS = 0.25

local layout_anim = {
    gen = 0,
    active = false,
    cur_turn_x = TURN_POS_DEFAULT.X,
    cur_turn_y = TURN_POS_DEFAULT.Y,
    cur_trick_x = TRICK_POS_DEFAULT.X,
    cur_trick_y = TRICK_POS_DEFAULT.Y,
    applied_framed = nil,
}

-- Phase 4: Bell of Confusion silent chime (UMediaPlayer + UMediaSoundComponent) & center-screen "ЕЩЕ ОДНУ" / "ONE MORE" splash (-10 deg)
local bell_media_player = nil
local bell_sound_comp = nil
local bell_splash_widget = nil
local bell_splash_container = nil
local bell_splash_tb = nil
local bell_splash_gen = 0
local bell_splash_active = false

-- Cached runtime textures & font
local tex_cache = {}
local cached_font_obj = nil
local cached_font_typeface = nil
local assets_dir = nil

-- Tracked UI state
local state = {
    in_duel = false,          -- true only while inside active battle states (not bar/menu/shop)
    in_trick_phase = false,   -- true during SelectTrickCard / SelectGlass (trick counter visible)
    is_framed = false,        -- true strictly during SelectTrickCard (gothic picture frame)
    leader = "player",
    player_picked_glass = false,
    tricks_used = 0,
    max_tricks = Config.MAX_TRICKS_PER_TURN or 3,
    visible = false,
    suppressed = false,
}

-- ESlateVisibility enum values (from UMG_enums.hpp)
local VIS_COLLAPSED = 1
local VIS_HIT_TEST_INVISIBLE = 3

-- Color palette matching Drunken Goddess Reflux
local COL_BG_DARK     = { R = 0.055, G = 0.025, B = 0.045, A = 0.90 }
local COL_CRIMSON     = { R = 0.88,  G = 0.08,  B = 0.28,  A = 0.96 }
local COL_CRIMSON_FAM = { R = 0.72,  G = 0.05,  B = 0.22,  A = 0.96 }
local COL_PIP_ON      = { R = 0.98,  G = 0.14,  B = 0.42,  A = 1.00 }
local COL_PIP_OFF     = { R = 0.22,  G = 0.11,  B = 0.16,  A = 0.80 }
local COL_WHITE       = { R = 1.00,  G = 0.98,  B = 0.98,  A = 1.00 }
local COL_BLACK       = { R = 0.00,  G = 0.00,  B = 0.00,  A = 1.00 }

function HudUI.set_logger(fn)
    logger_fn = fn
end

local function log(msg)
    local s = "[HUD-UI] " .. tostring(msg)
    Helpers.log(s)
    if logger_fn then
        pcall(logger_fn, s)
    end
end

function HudUI.get_assets_dir()
    if assets_dir then return assets_dir end
    local info = debug.getinfo(1, "S")
    local src = info and info.source or ""
    src = src:gsub("^@", ""):gsub("\\", "/")
    local mod_root = src:match("^(.*)/Scripts/[^/]+$")
    if mod_root and mod_root ~= "" then
        assets_dir = mod_root .. "/assets"
    else
        assets_dir = Config.ASSETS_DIR
    end
    return assets_dir
end

local function file_exists(path)
    local f = io.open(path, "rb")
    if f then
        f:close()
        return true
    end
    return false
end

local function is_duel_hud_allowed()
    if not Config.HUD_ENABLED then return false end
    if not state.in_duel then return false end
    local sub = Helpers.get_main_game_subsystem()
    if not sub then return false end
    local director = Helpers.safe_get(sub, "MainGameDirector")
    if not Helpers.is_valid(director) then return false end
    if Config.HARD_MODE_ONLY and not Helpers.is_hard_mode_active() then
        return false
    end
    return true
end

local function load_texture_optional(filename, world_ctx)
    local cached = tex_cache[filename]
    if cached and Helpers.is_valid(cached) then
        return cached
    end
    local full_path = HudUI.get_assets_dir() .. "/" .. filename
    if not file_exists(full_path) then
        return nil
    end
    local rlib = nil
    pcall(function()
        rlib = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary")
    end)
    if not Helpers.is_valid(rlib) then
        return nil
    end
    local tex = nil
    local ok, err = pcall(function()
        tex = rlib:ImportFileAsTexture2D(world_ctx, full_path)
    end)
    if ok and Helpers.is_valid(tex) then
        tex_cache[filename] = tex
        log("Loaded texture: " .. filename)
        return tex
    end
    log(string.format("ERR: ImportFileAsTexture2D failed for %s: %s", filename, tostring(err)))
    return nil
end

-- Borrow Cyrillic-capable stylized FontObject from any live game TextBlock
local function find_game_font()
    if cached_font_obj and Helpers.is_valid(cached_font_obj) then
        return cached_font_obj, cached_font_typeface
    end
    pcall(function()
        local tbs = FindAllOf("TextBlock") or {}
        for _, tb in ipairs(tbs) do
            if Helpers.is_valid(tb) then
                local n = Helpers.safe_name(tb)
                if not n:find("Default__", 1, true) then
                    local ok_f, fobj, tf = pcall(function()
                        local f = tb.Font
                        if f and f.FontObject and f.FontObject:IsValid() then
                            return f.FontObject, f.TypefaceFontName
                        end
                        return nil, nil
                    end)
                    if ok_f and fobj then
                        cached_font_obj = fobj
                        cached_font_typeface = tf
                        log("Cloned game font: " .. Helpers.safe_name(fobj))
                        break
                    end
                end
            end
        end
    end)
    return cached_font_obj, cached_font_typeface
end

local function style_text_block(tb, size_pt, color_rgba)
    if not Helpers.is_valid(tb) then return end
    local fobj, tf = find_game_font()
    pcall(function()
        local font = tb.Font
        if font then
            if fobj and Helpers.is_valid(fobj) then
                font.FontObject = fobj
            end
            if tf ~= nil then
                font.TypefaceFontName = tf
            end
            font.Size = size_pt
            if font.OutlineSettings then
                font.OutlineSettings.OutlineSize = 2
                font.OutlineSettings.OutlineColor = COL_BLACK
            end
            tb.Font = font
        end
    end)
    pcall(function()
        tb:SetColorAndOpacity({
            SpecifiedColor = color_rgba or COL_WHITE,
            ColorUseRule = 0,
        })
    end)
    pcall(function()
        tb:SetShadowOffset({ X = 2.0, Y = 2.0 })
        tb:SetShadowColorAndOpacity({ R = 0.0, G = 0.0, B = 0.0, A = 0.85 })
    end)
    pcall(function()
        tb:SetVisibility(VIS_HIT_TEST_INVISIBLE)
    end)
end

local function make_widget(class_path, outer)
    local cls = StaticFindObject(class_path)
    if not Helpers.is_valid(cls) then
        log("ERR: UMG class not found: " .. tostring(class_path))
        return nil
    end
    local obj = nil
    local ok, err = pcall(function()
        obj = StaticConstructObject(cls, outer)
    end)
    if ok and Helpers.is_valid(obj) then
        return obj
    end
    log(string.format("ERR: StaticConstructObject(%s) failed: %s", class_path, tostring(err)))
    return nil
end

function HudUI.destroy()
    layout_anim.gen = layout_anim.gen + 1
    layout_anim.active = false
    layout_anim.applied_framed = nil
    bell_splash_gen = bell_splash_gen + 1
    bell_splash_active = false
    if bell_splash_widget and Helpers.is_valid(bell_splash_widget) then
        pcall(function() bell_splash_widget:RemoveFromParent() end)
    end
    bell_splash_widget = nil
    bell_splash_container = nil
    bell_splash_tb = nil
    if root_widget and Helpers.is_valid(root_widget) then
        pcall(function() root_widget:RemoveFromParent() end)
    end
    root_widget = nil
    root_canvas = nil
    turn_container = nil
    turn_canvas_slot = nil
    icon_player_img = nil
    icon_player2_img = nil
    icon_fam_img = nil
    turn_pill_border = nil
    turn_text_block = nil
    trick_container = nil
    trick_canvas_slot = nil
    trick_text_block = nil
    pip_slots = {}
    state.visible = false
    state.suppressed = false
end

local function apply_slot_positions(tx, ty, cx, cy)
    layout_anim.cur_turn_x = tx
    layout_anim.cur_turn_y = ty
    layout_anim.cur_trick_x = cx
    layout_anim.cur_trick_y = cy
    if turn_canvas_slot and Helpers.is_valid(turn_canvas_slot) then
        pcall(function() turn_canvas_slot:SetPosition({ X = tx, Y = ty }) end)
    end
    if trick_canvas_slot and Helpers.is_valid(trick_canvas_slot) then
        pcall(function() trick_canvas_slot:SetPosition({ X = cx, Y = cy }) end)
    end
end

local function sync_hud_layout(instant)
    local is_framed = (state.is_framed == true)
    local tgt_t = is_framed and TURN_POS_FRAMED or TURN_POS_DEFAULT
    local tgt_c = is_framed and TRICK_POS_FRAMED or TRICK_POS_DEFAULT

    if not (turn_canvas_slot and Helpers.is_valid(turn_canvas_slot))
        and not (trick_canvas_slot and Helpers.is_valid(trick_canvas_slot))
    then
        return
    end

    if instant or layout_anim.applied_framed == nil then
        layout_anim.gen = layout_anim.gen + 1
        layout_anim.active = false
        layout_anim.applied_framed = is_framed
        apply_slot_positions(tgt_t.X, tgt_t.Y, tgt_c.X, tgt_c.Y)
        return
    end

    if layout_anim.applied_framed == is_framed then
        return
    end
    layout_anim.applied_framed = is_framed
    layout_anim.gen = layout_anim.gen + 1
    local my_gen = layout_anim.gen
    layout_anim.active = true

    local start_tx = layout_anim.cur_turn_x
    local start_ty = layout_anim.cur_turn_y
    local start_cx = layout_anim.cur_trick_x
    local start_cy = layout_anim.cur_trick_y
    local start_clock = os.clock()

    local step
    step = function()
        if not layout_anim.active or layout_anim.gen ~= my_gen then return end
        local p = math.min(1.0, math.max(0.0, (os.clock() - start_clock) / LAYOUT_ANIM_SECONDS))
        local e = p * p * (3.0 - 2.0 * p) -- smoothstep matching trigger button slide
        local tx = start_tx + (tgt_t.X - start_tx) * e
        local ty = start_ty + (tgt_t.Y - start_ty) * e
        local cx = start_cx + (tgt_c.X - start_cx) * e
        local cy = start_cy + (tgt_c.Y - start_cy) * e
        apply_slot_positions(tx, ty, cx, cy)
        if p < 1.0 then
            ExecuteInGameThreadAfterFrames(1, step)
        else
            layout_anim.active = false
        end
    end
    ExecuteInGameThreadAfterFrames(1, step)
end

local function build_hud()
    if root_widget and Helpers.is_valid(root_widget) and root_canvas and Helpers.is_valid(root_canvas) then
        return true
    end
    HudUI.destroy()

    local pc = Helpers.get_player_controller()
    if not pc then
        return false, "PlayerController unavailable"
    end

    local wbl = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    local uw_cls = StaticFindObject("/Script/UMG.UserWidget")
    if not Helpers.is_valid(wbl) or not Helpers.is_valid(uw_cls) then
        return false, "UMG WidgetBlueprintLibrary/UserWidget missing"
    end

    local ok_create, w = pcall(function()
        return wbl:Create(pc, uw_cls, pc)
    end)
    if not ok_create or not Helpers.is_valid(w) then
        return false, "WidgetBlueprintLibrary:Create failed: " .. tostring(w)
    end

    local tree = Helpers.safe_get(w, "WidgetTree")
    if not Helpers.is_valid(tree) then
        tree = make_widget("/Script/UMG.WidgetTree", w)
        if not tree then return false, "failed to create WidgetTree" end
        pcall(function() w.WidgetTree = tree end)
    end

    local canvas = make_widget("/Script/UMG.CanvasPanel", tree)
    if not canvas then return false, "failed to create CanvasPanel" end
    pcall(function() tree.RootWidget = canvas end)
    pcall(function() canvas:SetVisibility(VIS_HIT_TEST_INVISIBLE) end)
    pcall(function() w:SetVisibility(VIS_HIT_TEST_INVISIBLE) end)

    -- Load all icons & custom PNG plates once; pin each to a live UImage UPROPERTY so UE5 GC never sweeps them!
    local tex_p1 = load_texture_optional("player_icon.png", pc)
    local tex_p2 = load_texture_optional("player_icon2.png", pc)
    local tex_fam = load_texture_optional("femme_icon.png", pc)
    local tex_turn_bg = load_texture_optional("turn_bg.png", pc)
    local tex_trick_bg = load_texture_optional("trick_counter_bg.png", pc)

    -- =========================================================================
    -- 1. TOP-RIGHT: TURN ORDER INDICATOR ("Ход: Ты" / "Ход: Фамм" + Medallion)
    -- Uses custom torn/chained plate (turn_bg.png, 2.61:1) pinned to UImage in
    -- exact-aspect SizeBox + overlapping 108x108 spiked medallion on the left.
    -- =========================================================================
    local t_root_ov = make_widget("/Script/UMG.Overlay", tree)
    local t_banner_host = nil
    local t_border = nil
    local t_pill = nil
    local t_tb = make_widget("/Script/UMG.TextBlock", tree)
    local t_icon_sb = make_widget("/Script/UMG.SizeBox", tree)
    local t_icon_ov = make_widget("/Script/UMG.Overlay", tree)
    local img_p1 = make_widget("/Script/UMG.Image", tree)
    local img_p2 = make_widget("/Script/UMG.Image", tree)
    local img_fm = make_widget("/Script/UMG.Image", tree)

    if tex_turn_bg then
        local t_plate_sb = make_widget("/Script/UMG.SizeBox", tree)
        local t_plate_ov = make_widget("/Script/UMG.Overlay", tree)
        local t_plate_img = make_widget("/Script/UMG.Image", tree)
        if t_plate_sb and t_plate_ov and t_plate_img and t_tb then
            pcall(function()
                -- Exact 512:196 (2.61:1) aspect ratio; widened to 288x110 so both "Ход: Ты" and "Ход: Фамм" fit cleanly
                t_plate_sb:SetWidthOverride(288.0)
                t_plate_sb:SetHeightOverride(110.0)
                t_plate_sb:SetVisibility(VIS_HIT_TEST_INVISIBLE)
                t_plate_ov:SetVisibility(VIS_HIT_TEST_INVISIBLE)

                t_plate_img:SetBrushFromTexture(tex_turn_bg, true)
                t_plate_img:SetVisibility(VIS_HIT_TEST_INVISIBLE)
                local bg_slot = t_plate_ov:AddChildToOverlay(t_plate_img)
                if Helpers.is_valid(bg_slot) then
                    bg_slot:SetHorizontalAlignment(0) -- HAlign_Fill
                    bg_slot:SetVerticalAlignment(0)   -- VAlign_Fill
                end

                style_text_block(t_tb, 22.0, COL_WHITE)
                local txt_slot = t_plate_ov:AddChildToOverlay(t_tb)
                if Helpers.is_valid(txt_slot) then
                    txt_slot:SetHorizontalAlignment(2) -- HAlign_Center
                    txt_slot:SetVerticalAlignment(2)   -- VAlign_Center
                    -- Centered in clear window between medallion spike (86px) and right corner chain (254px)
                    txt_slot:SetPadding({ Left = 86, Top = 4, Right = 34, Bottom = 4 })
                end
                t_plate_sb:SetContent(t_plate_ov)
            end)
            t_banner_host = t_plate_sb
        end
    else
        t_border = make_widget("/Script/UMG.Border", tree)
        t_pill = make_widget("/Script/UMG.Border", tree)
        if t_border and t_pill and t_tb then
            pcall(function()
                t_border:SetBrushColor(COL_BG_DARK)
                t_border:SetPadding({ Left = 68, Top = 10, Right = 14, Bottom = 10 })
                t_border:SetVisibility(VIS_HIT_TEST_INVISIBLE)
                t_border:SetContent(t_pill)

                t_pill:SetBrushColor(COL_CRIMSON)
                t_pill:SetPadding({ Left = 18, Top = 7, Right = 22, Bottom = 7 })
                t_pill:SetVisibility(VIS_HIT_TEST_INVISIBLE)
                style_text_block(t_tb, 24.0, COL_WHITE)
                t_pill:SetContent(t_tb)
            end)
            t_banner_host = t_border
        end
    end

    if t_root_ov and t_banner_host and t_icon_sb and t_icon_ov and img_p1 and img_p2 and img_fm and t_tb then
        pcall(function()
            t_root_ov:SetVisibility(VIS_HIT_TEST_INVISIBLE)
        end)

        pcall(function()
            t_icon_sb:SetWidthOverride(108.0)
            t_icon_sb:SetHeightOverride(108.0)
            t_icon_sb:SetVisibility(VIS_HIT_TEST_INVISIBLE)
            t_icon_ov:SetVisibility(VIS_HIT_TEST_INVISIBLE)

            local function add_filled_icon(img_w, tex, vis)
                if tex then img_w:SetBrushFromTexture(tex, true) end
                img_w:SetVisibility(vis)
                local oslot = t_icon_ov:AddChildToOverlay(img_w)
                if Helpers.is_valid(oslot) then
                    oslot:SetHorizontalAlignment(0) -- HAlign_Fill
                    oslot:SetVerticalAlignment(0)   -- VAlign_Fill
                end
            end

            add_filled_icon(img_p1, tex_p1, VIS_HIT_TEST_INVISIBLE)
            add_filled_icon(img_p2, tex_p2, VIS_COLLAPSED)
            add_filled_icon(img_fm, tex_fam, VIS_COLLAPSED)
            t_icon_sb:SetContent(t_icon_ov)
        end)

        pcall(function()
            local bslot = t_root_ov:AddChildToOverlay(t_banner_host)
            if Helpers.is_valid(bslot) then
                bslot:SetHorizontalAlignment(0) -- HAlign_Fill
                bslot:SetVerticalAlignment(2)   -- VAlign_Center
                bslot:SetPadding({ Left = 22, Top = 0, Right = 0, Bottom = 0 })
            end
            local islot = t_root_ov:AddChildToOverlay(t_icon_sb)
            if Helpers.is_valid(islot) then
                islot:SetHorizontalAlignment(1) -- HAlign_Left
                islot:SetVerticalAlignment(2)   -- VAlign_Center
            end
        end)

        local init_turn_pos = state.is_framed and TURN_POS_FRAMED or TURN_POS_DEFAULT
        pcall(function()
            local cslot = canvas:AddChildToCanvas(t_root_ov)
            if Helpers.is_valid(cslot) then
                cslot:SetAnchors({ Minimum = { X = 1.0, Y = 0.0 }, Maximum = { X = 1.0, Y = 0.0 } })
                cslot:SetAlignment({ X = 1.0, Y = 0.0 })
                cslot:SetPosition({ X = init_turn_pos.X, Y = init_turn_pos.Y })
                cslot:SetAutoSize(true)
                turn_canvas_slot = cslot
            end
        end)
    end

    -- =========================================================================
    -- 2. LEFT-EDGE: TRICK COUNTER ("Трюки: 3/3" — text only on custom brush plate)
    -- Hidden by default (VIS_COLLAPSED) until SelectTrickCard activates!
    -- =========================================================================
    local c_host = nil
    local c_tb = make_widget("/Script/UMG.TextBlock", tree)
    local built_pips = {}

    if tex_trick_bg then
        local c_sb = make_widget("/Script/UMG.SizeBox", tree)
        local c_ov = make_widget("/Script/UMG.Overlay", tree)
        local c_img = make_widget("/Script/UMG.Image", tree)
        if c_sb and c_ov and c_img and c_tb then
            pcall(function()
                -- Exact 384:160 (2.40:1) aspect ratio for jagged brush plate
                c_sb:SetWidthOverride(228.0)
                c_sb:SetHeightOverride(95.0)
                c_sb:SetVisibility(VIS_COLLAPSED)
                c_ov:SetVisibility(VIS_HIT_TEST_INVISIBLE)

                c_img:SetBrushFromTexture(tex_trick_bg, true)
                c_img:SetVisibility(VIS_HIT_TEST_INVISIBLE)
                local bg_slot = c_ov:AddChildToOverlay(c_img)
                if Helpers.is_valid(bg_slot) then
                    bg_slot:SetHorizontalAlignment(0) -- HAlign_Fill
                    bg_slot:SetVerticalAlignment(0)   -- VAlign_Fill
                end

                style_text_block(c_tb, 22.0, COL_WHITE)
                local txt_slot = c_ov:AddChildToOverlay(c_tb)
                if Helpers.is_valid(txt_slot) then
                    txt_slot:SetHorizontalAlignment(2) -- HAlign_Center
                    txt_slot:SetVerticalAlignment(2)   -- VAlign_Center
                    -- Offset right of the diagonal magenta brush stroke
                    txt_slot:SetPadding({ Left = 40, Top = 4, Right = 16, Bottom = 6 })
                end
                c_sb:SetContent(c_ov)
            end)
            c_host = c_sb
        end
    else
        local c_border = make_widget("/Script/UMG.Border", tree)
        if c_border and c_tb then
            pcall(function()
                c_border:SetBrushColor(COL_BG_DARK)
                c_border:SetPadding({ Left = 16, Top = 10, Right = 18, Bottom = 10 })
                c_border:SetVisibility(VIS_COLLAPSED)
                style_text_block(c_tb, 22.0, COL_WHITE)
                c_border:SetContent(c_tb)
            end)
            c_host = c_border
        end
    end

    if c_host then
        local init_trick_pos = state.is_framed and TRICK_POS_FRAMED or TRICK_POS_DEFAULT
        pcall(function()
            local cslot = canvas:AddChildToCanvas(c_host)
            if Helpers.is_valid(cslot) then
                -- Positioned at Y=0.42 (exact coin-indicator slot during trick phases) so it never overlaps boss-rule banners;
                -- hidden automatically on PlayDrinkToBoard (where coins are shown) and during Cheer.
                cslot:SetAnchors({ Minimum = { X = 0.0, Y = 0.42 }, Maximum = { X = 0.0, Y = 0.42 } })
                cslot:SetAlignment({ X = 0.0, Y = 0.5 })
                cslot:SetPosition({ X = init_trick_pos.X, Y = init_trick_pos.Y })
                cslot:SetAutoSize(true)
                trick_canvas_slot = cslot
            end
        end)
    end

    local ok_add, add_err = pcall(function()
        w:AddToViewport(40)
    end)
    if not ok_add then
        return false, "AddToViewport failed: " .. tostring(add_err)
    end

    root_widget = w
    root_canvas = canvas
    turn_container = t_banner_host
    icon_player_img = img_p1
    icon_player2_img = img_p2
    icon_fam_img = img_fm
    turn_pill_border = t_pill
    turn_text_block = t_tb
    trick_container = c_host
    trick_text_block = c_tb
    pip_slots = built_pips
    state.visible = true
    sync_hud_layout(true)

    log("Native UMG HUD constructed (GC-safe pinned textures, ZOrder=40, HitTestInvisible).")
    return true
end

function HudUI.set_suppressed(flag, skip_refresh)
    local next_val = (flag == true)
    if state.suppressed == next_val then return end
    state.suppressed = next_val
    if next_val then
        if root_widget and Helpers.is_valid(root_widget) and state.visible then
            pcall(function() root_widget:SetVisibility(VIS_COLLAPSED) end)
            state.visible = false
        end
    elseif not skip_refresh then
        HudUI.refresh()
    end
end

function HudUI.refresh()
    if state.suppressed or not is_duel_hud_allowed() then
        if root_widget and Helpers.is_valid(root_widget) and state.visible then
            pcall(function() root_widget:SetVisibility(VIS_COLLAPSED) end)
            state.visible = false
        end
        return false, state.suppressed and "suppressed (modal open)" or "inactive (not in Hard duel)"
    end

    local ok, err = build_hud()
    if not ok then
        return false, err
    end

    if not state.visible then
        pcall(function() root_widget:SetVisibility(VIS_HIT_TEST_INVISIBLE) end)
        state.visible = true
    end

    -- During active trick/glass phase show current leader; before Shuffle (bottle reroll)
    -- preview who WILL lead next so the player knows before clicking "Play"!
    if state.in_trick_phase then
        state.leader = TurnManager.leader or state.leader
    else
        state.leader = TurnManager.preview_next_leader()
    end
    state.tricks_used = PlayerRules.total_used_this_turn or state.tricks_used
    state.max_tricks = Config.MAX_TRICKS_PER_TURN or 3

    local is_fam = (state.leader == "fam")

    -- 1. Update Turn Order Indicator (zero texture reloading — just toggle pinned UImages!)
    if turn_text_block and Helpers.is_valid(turn_text_block) then
        local txt = is_fam and I18N.t("hud_turn_fam") or I18N.t("hud_turn_player")
        pcall(function() turn_text_block:SetText(FText(txt)) end)
    end
    if turn_pill_border and Helpers.is_valid(turn_pill_border) and not tex_cache["turn_bg.png"] then
        pcall(function()
            turn_pill_border:SetBrushColor(is_fam and COL_CRIMSON_FAM or COL_CRIMSON)
        end)
    end
    if icon_player_img and Helpers.is_valid(icon_player_img) then
        pcall(function()
            icon_player_img:SetVisibility((not is_fam and not state.player_picked_glass) and VIS_HIT_TEST_INVISIBLE or VIS_COLLAPSED)
        end)
    end
    if icon_player2_img and Helpers.is_valid(icon_player2_img) then
        pcall(function()
            icon_player2_img:SetVisibility((not is_fam and state.player_picked_glass) and VIS_HIT_TEST_INVISIBLE or VIS_COLLAPSED)
        end)
    end
    if icon_fam_img and Helpers.is_valid(icon_fam_img) then
        pcall(function()
            icon_fam_img:SetVisibility(is_fam and VIS_HIT_TEST_INVISIBLE or VIS_COLLAPSED)
        end)
    end

    -- 2. Update Trick Counter (shown strictly during active trick/glass turn, hidden on bottle-reroll screen)
    if trick_container and Helpers.is_valid(trick_container) then
        pcall(function()
            trick_container:SetVisibility(state.in_trick_phase and VIS_HIT_TEST_INVISIBLE or VIS_COLLAPSED)
        end)
    end
    local remaining = math.max(0, state.max_tricks - state.tricks_used)
    if trick_text_block and Helpers.is_valid(trick_text_block) then
        local lbl = I18N.t("hud_tricks", remaining, state.max_tricks)
        pcall(function() trick_text_block:SetText(FText(lbl)) end)
    end
    for i, slot in ipairs(pip_slots) do
        local active = (i <= remaining)
        if slot.on_w and slot.off_w and Helpers.is_valid(slot.on_w) and Helpers.is_valid(slot.off_w) then
            pcall(function()
                slot.on_w:SetVisibility(active and VIS_HIT_TEST_INVISIBLE or VIS_COLLAPSED)
                slot.off_w:SetVisibility((not active) and VIS_HIT_TEST_INVISIBLE or VIS_COLLAPSED)
            end)
        elseif slot.border and Helpers.is_valid(slot.border) then
            pcall(function()
                slot.border:SetBrushColor(active and COL_PIP_ON or COL_PIP_OFF)
            end)
        end
    end

    sync_hud_layout(false)

    return true, string.format("duel=%s trickPhase=%s framed=%s leader=%s picked=%s tricks=%d/%d",
        tostring(state.in_duel), tostring(state.in_trick_phase), tostring(state.is_framed),
        state.leader, tostring(state.player_picked_glass), remaining, state.max_tricks)
end

local function set_duel_active(active, trick_phase, framed)
    state.in_duel = active
    if trick_phase ~= nil then
        state.in_trick_phase = trick_phase
        if not trick_phase then
            -- Reset icon & trick pips cleanly when leaving trick phase (Draw/Rules/Bottle reroll)
            state.player_picked_glass = false
            state.tricks_used = 0
        end
    elseif not active then
        state.in_trick_phase = false
        state.player_picked_glass = false
        state.tricks_used = 0
    end
    if framed ~= nil then
        state.is_framed = (framed == true)
    elseif not active or trick_phase == false then
        state.is_framed = false
    end
    if not active then
        HudUI.destroy()
    else
        HudUI.refresh()
    end
end

local function try_hook(key, fn_path, pre_cb)
    if hooked[key] then return true end
    local fn_obj = nil
    pcall(function() fn_obj = StaticFindObject(fn_path) end)
    if not Helpers.is_valid(fn_obj) then return false end
    local ok, err = pcall(function()
        RegisterHook(fn_path, pre_cb)
    end)
    if ok then
        hooked[key] = true
        log("HOOK attached: " .. key)
        return true
    end
    log("HOOK failed (" .. key .. "): " .. tostring(err))
    return false
end

function HudUI.try_attach_bp_hooks()
    local all_done = true
    for _, t in ipairs(bp_hook_targets) do
        if not hooked[t.key] then
            if not try_hook(t.key, t.path, t.pre) then
                all_done = false
            end
        end
    end
    all_bp_hooked = all_done
    return all_done
end

function HudUI.get_status_lines()
    local tex_list = {}
    for k, v in pairs(tex_cache) do
        tex_list[#tex_list + 1] = string.format("%s=%s", k, tostring(Helpers.is_valid(v)))
    end
    table.sort(tex_list)
    return {
        string.format("--- HUD UI Status (Enabled=%s, Visible=%s, InDuel=%s, TrickPhase=%s, Framed=%s, Lang=%s) ---",
            tostring(Config.HUD_ENABLED), tostring(state.visible),
            tostring(state.in_duel), tostring(state.in_trick_phase), tostring(state.is_framed), I18N.get_language()),
        string.format("  RootValid=%s | FontCloned=%s | AssetsDir=%s",
            tostring(Helpers.is_valid(root_widget)),
            tostring(Helpers.is_valid(cached_font_obj)),
            HudUI.get_assets_dir()),
        string.format("  State: Leader=%s | PlayerPicked=%s | TricksUsed=%d/%d",
            tostring(state.leader), tostring(state.player_picked_glass), state.tricks_used, state.max_tricks),
        "  Textures: " .. ((#tex_list > 0) and table.concat(tex_list, ", ") or "none"),
    }
end

local function teardown_bell_media()
    if bell_sound_comp and Helpers.is_valid(bell_sound_comp) then
        pcall(function() bell_sound_comp:Stop() end)
        pcall(function() bell_sound_comp:SetMediaPlayer(nil) end)
        pcall(function() bell_sound_comp:K2_DestroyComponent(bell_sound_comp) end)
    end
    if bell_media_player and Helpers.is_valid(bell_media_player) then
        pcall(function() bell_media_player:Close() end)
    end
    bell_sound_comp = nil
    bell_media_player = nil
end

local function create_fresh_bell_media()
    -- Recreate both UMediaPlayer and UMediaSoundComponent on every chime so WmfMedia
    -- never gets stuck with a stale EOF / sample queue on the 2nd+ trigger in a round.
    teardown_bell_media()

    local pc = Helpers.get_player_controller()
    if not pc then return false, "PlayerController unavailable" end

    local mp_cls = StaticFindObject("/Script/MediaAssets.MediaPlayer")
    if not Helpers.is_valid(mp_cls) then return false, "MediaPlayer class missing" end
    local mp = StaticConstructObject(mp_cls, pc)
    if not Helpers.is_valid(mp) then
        return false, "StaticConstructObject(MediaPlayer) failed"
    end

    local msc_cls = StaticFindObject("/Script/MediaAssets.MediaSoundComponent")
    if not Helpers.is_valid(msc_cls) then return false, "MediaSoundComponent class missing" end
    local id_tf = {
        Rotation = { X = 0.0, Y = 0.0, Z = 0.0, W = 1.0 },
        Translation = { X = 0.0, Y = 0.0, Z = 0.0 },
        Scale3D = { X = 1.0, Y = 1.0, Z = 1.0 },
    }
    local ok_c, comp = pcall(function()
        return pc:AddComponentByClass(msc_cls, false, id_tf, false)
    end)
    if not ok_c or not Helpers.is_valid(comp) then
        return false, "AddComponentByClass(MediaSoundComponent) failed: " .. tostring(comp)
    end

    bell_media_player = mp
    bell_sound_comp = comp
    pcall(function() bell_sound_comp.bAutoDestroy = false end)
    pcall(function() bell_sound_comp.bAllowSpatialization = false end)
    pcall(function() bell_sound_comp.bIsUISound = true end)
    pcall(function() bell_sound_comp.Channels = 1 end) -- EMediaSoundChannels::Stereo
    pcall(function() bell_sound_comp:SetVolumeMultiplier(1.0) end)
    pcall(function() bell_sound_comp:SetMediaPlayer(bell_media_player) end)
    return true, nil
end

local function play_bell_chime()
    local wav_path = HudUI.get_assets_dir() .. "/bell_of_double_shot.wav"
    if not file_exists(wav_path) then
        log("WARN: bell_of_double_shot.wav missing at " .. wav_path)
        return
    end
    local win_path = wav_path:gsub("/", "\\")
    local file_url = "file:///" .. wav_path:gsub("\\", "/"):gsub(" ", "%%20")
    local ok_mp, err_mp = pcall(function()
        local ok_init, init_err = create_fresh_bell_media()
        if not ok_init then error(init_err) end
        -- Route audio through UMediaSoundComponent -> UE5 AudioMixer (same path as ABP_TitleMediaSound_C)
        pcall(function() bell_media_player.NativeAudioOut = false end)
        pcall(function() bell_media_player.PlayOnOpen = true end)
        pcall(function() bell_media_player:SetLooping(false) end)
        pcall(function() bell_media_player:SetNativeVolume(1.0) end)
        local ok_open = false
        pcall(function() ok_open = bell_media_player:OpenFile(win_path) end)
        pcall(function() bell_sound_comp:Start() end)
        local can_url = nil
        pcall(function() can_url = bell_media_player:CanPlayUrl(file_url) end)
        log(string.format("MediaBell [fresh] OpenFile=%s CanPlayUrl=%s path=%s",
            tostring(ok_open), tostring(can_url), win_path))
        -- Backup: if OpenFile returned false, try OpenSource(UFileMediaSource)
        if ok_open == false then
            local fms_cls = StaticFindObject("/Script/MediaAssets.FileMediaSource")
            if Helpers.is_valid(fms_cls) then
                local src = StaticConstructObject(fms_cls, bell_media_player)
                if Helpers.is_valid(src) then
                    src:SetFilePath(win_path)
                    local ok_src = false
                    pcall(function() ok_src = bell_media_player:OpenSource(src) end)
                    log("MediaBell OpenSource fallback=" .. tostring(ok_src))
                end
            end
        end
    end)
    if not ok_mp then
        log("WARN: MediaBell failed (" .. tostring(err_mp) .. ")")
        return
    end

    local this_mp = bell_media_player
    local this_sc = bell_sound_comp
    -- Pure GameThread diagnostic & explicit Play() nudge (never blocks or spoilers UI)
    ExecuteInGameThreadWithDelay(250, function()
        if this_mp ~= bell_media_player or not (this_mp and Helpers.is_valid(this_mp)) then return end
        local ready, playing, has_err, num_aud, pname, sc_playing = false, false, false, -1, "", false
        pcall(function() ready = this_mp:IsReady() end)
        pcall(function() playing = this_mp:IsPlaying() end)
        pcall(function() has_err = this_mp:HasError() end)
        pcall(function() num_aud = this_mp:GetNumTracks(0) end) -- EMediaPlayerTrack::Audio = 0
        pcall(function() pname = tostring(this_mp:GetPlayerName():ToString()) end)
        if this_sc and Helpers.is_valid(this_sc) then
            pcall(function() sc_playing = this_sc:IsPlaying() end)
            if not sc_playing then
                pcall(function() this_sc:Start() end)
            end
        end
        if ready and not playing then
            pcall(function() this_mp:SelectTrack(0, 0) end)
            pcall(function() this_mp:Play() end)
            pcall(function() playing = this_mp:IsPlaying() end)
        end
        log(string.format("MediaBell [+250ms] player=%s ready=%s playing=%s err=%s audioTracks=%s soundCompPlaying=%s",
            pname, tostring(ready), tostring(playing), tostring(has_err), tostring(num_aud), tostring(sc_playing)))
    end)
end

local function hide_bell_splash()
    bell_splash_gen = bell_splash_gen + 1
    bell_splash_active = false
    if bell_splash_widget and Helpers.is_valid(bell_splash_widget) then
        pcall(function() bell_splash_widget:SetVisibility(VIS_COLLAPSED) end)
    end
end

local function build_bell_splash()
    if bell_splash_widget and Helpers.is_valid(bell_splash_widget) then
        return true
    end
    local pc = Helpers.get_player_controller()
    if not pc then return false end
    local wbl = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    local uw_cls = StaticFindObject("/Script/UMG.UserWidget")
    if not Helpers.is_valid(wbl) or not Helpers.is_valid(uw_cls) then return false end

    local ok_w, w = pcall(function() return wbl:Create(pc, uw_cls, pc) end)
    if not ok_w or not Helpers.is_valid(w) then return false end
    local tree = Helpers.safe_get(w, "WidgetTree")
    if not Helpers.is_valid(tree) then
        tree = make_widget("/Script/UMG.WidgetTree", w)
        if not tree then return false end
        pcall(function() w.WidgetTree = tree end)
    end
    local canvas = make_widget("/Script/UMG.CanvasPanel", tree)
    local tb = make_widget("/Script/UMG.TextBlock", tree)
    if not (canvas and tb) then return false end

    pcall(function()
        tree.RootWidget = canvas
        canvas:SetVisibility(VIS_HIT_TEST_INVISIBLE)
        w:SetVisibility(VIS_COLLAPSED)

        local fobj, tf = find_game_font()
        local font = tb.Font
        if font then
            if fobj and Helpers.is_valid(fobj) then font.FontObject = fobj end
            if tf ~= nil then font.TypefaceFontName = tf end
            font.Size = 118.0
            if font.OutlineSettings then
                font.OutlineSettings.OutlineSize = 0
                font.OutlineSettings.OutlineColor = { R = 0.0, G = 0.0, B = 0.0, A = 0.0 }
            end
            tb.Font = font
            pcall(function() tb:SetFont(font) end)
        end
        tb:SetColorAndOpacity({ SpecifiedColor = COL_WHITE, ColorUseRule = 0 })
        tb:SetShadowOffset({ X = 5.0, Y = 5.0 })
        tb:SetShadowColorAndOpacity({ R = 0.88, G = 0.06, B = 0.28, A = 0.90 })
        tb:SetText(FText(I18N.t("hud_bell_one_more")))
        tb:SetVisibility(VIS_HIT_TEST_INVISIBLE)
        tb:SetRenderTransformPivot({ X = 0.5, Y = 0.5 })
        tb:SetRenderTransformAngle(-10.0) -- tilted left 10 degrees per user spec

        local cslot = canvas:AddChildToCanvas(tb)
        if Helpers.is_valid(cslot) then
            cslot:SetAnchors({ Minimum = { X = 0.5, Y = 0.5 }, Maximum = { X = 0.5, Y = 0.5 } })
            cslot:SetAlignment({ X = 0.5, Y = 0.5 })
            cslot:SetPosition({ X = 0.0, Y = 0.0 })
            cslot:SetAutoSize(true)
        end
    end)

    local ok_add = pcall(function() w:AddToViewport(150) end)
    if not ok_add then return false end
    bell_splash_widget = w
    bell_splash_container = tb
    bell_splash_tb = tb
    return true
end

local function show_bell_splash()
    if not Config.HUD_ENABLED then return end
    if not build_bell_splash() then return end
    bell_splash_gen = bell_splash_gen + 1
    local my_gen = bell_splash_gen
    bell_splash_active = true
    local start_clock = os.clock()
    local punch_dur = 0.18

    pcall(function()
        if bell_splash_tb and Helpers.is_valid(bell_splash_tb) then
            bell_splash_tb:SetText(FText(I18N.t("hud_bell_one_more")))
        end
        if bell_splash_container and Helpers.is_valid(bell_splash_container) then
            bell_splash_container:SetRenderTransformAngle(-10.0)
            bell_splash_container:SetRenderScale({ X = 1.45, Y = 1.45 })
        end
        if bell_splash_widget and Helpers.is_valid(bell_splash_widget) then
            bell_splash_widget:SetVisibility(VIS_HIT_TEST_INVISIBLE)
        end
    end)

    -- Smooth punch-in scale (1.45 -> 1.00 over 0.18s) on pure GameThread
    local step
    step = function()
        if not bell_splash_active or bell_splash_gen ~= my_gen then return end
        local p = math.min(1.0, math.max(0.0, (os.clock() - start_clock) / punch_dur))
        local eased = 1.0 - ((1.0 - p) * (1.0 - p) * (1.0 - p))
        local sc = 1.45 - 0.45 * eased
        if bell_splash_container and Helpers.is_valid(bell_splash_container) then
            pcall(function() bell_splash_container:SetRenderScale({ X = sc, Y = sc }) end)
        end
        if p < 1.0 then
            ExecuteInGameThreadAfterFrames(1, step)
        end
    end
    ExecuteInGameThreadAfterFrames(1, step)

    -- Auto-hide after 2.0 seconds
    ExecuteInGameThreadWithDelay(2000, function()
        if bell_splash_gen == my_gen then
            hide_bell_splash()
        end
    end)
    log("Displayed Bell of Confusion splash: " .. I18N.t("hud_bell_one_more"))
end

function HudUI.init()
    if initialized then return end
    initialized = true

    UIHooks.subscribe("turn_order_changed", function(p)
        state.in_duel = true
        -- Keep in_trick_phase strictly driven by HUD_SelectTrickCard so the trick
        -- counter never leaks onto the bottle-reroll screen before cards appear.
        state.leader = p.leader or "player"
        state.player_picked_glass = false
        state.tricks_used = 0
        HudUI.refresh()
    end)

    UIHooks.subscribe("glass_locked", function(p)
        if p.owner == "player" then
            state.player_picked_glass = true
            HudUI.refresh()
        end
    end)

    UIHooks.subscribe("player_trick_used", function(p)
        state.tricks_used = tonumber(p.total_used_this_turn) or (state.tricks_used + 1)
        HudUI.refresh()
    end)

    UIHooks.subscribe("player_trick_canceled", function(p)
        state.tricks_used = tonumber(p.total_used_this_turn) or math.max(0, state.tricks_used - 1)
        HudUI.refresh()
    end)

    -- Phase 4: Bell of Confusion silent chime + "ЕЩЁ ОДНУ" / "ONE MORE" splash
    UIHooks.subscribe("fam_bell_hit", function()
        if Config.HUD_ENABLED then
            play_bell_chime()
        end
    end)
    UIHooks.subscribe("player_bell_one_more", function()
        show_bell_splash()
    end)
    UIHooks.subscribe("player_bell_dismiss", function()
        hide_bell_splash()
    end)

    -- Lifecycle hooks: show strictly inside active duels, hide in bar/menu/shop/end screens
    bp_hook_targets = {
        {
            key = "HUD_SuggestChangeRules",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SuggestChangeRules.GA_MainGameState_SuggestChangeRules_C:K2_ActivateAbility",
            pre = function() set_duel_active(true, false, false) end,
        },
        {
            key = "HUD_PlayDrinkToBoard",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_PlayDrinkToBoard.GA_MainGameState_PlayDrinkToBoard_C:K2_ActivateAbility",
            pre = function() set_duel_active(true, false, false) end,
        },
        {
            key = "HUD_SelectTrickCard",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectTrickCard.GA_MainGameState_SelectTrickCard_C:K2_ActivateAbility",
            pre = function() set_duel_active(true, true, true) end,
        },
        {
            key = "HUD_SelectGlassPlayer",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectGlassPlayer.GA_MainGameState_SelectGlassPlayer_C:K2_ActivateAbility",
            pre = function() set_duel_active(true, true, false) end,
        },
        {
            key = "HUD_SelectGlassBartender",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectGlassBartender.GA_MainGameState_SelectGlassBartender_C:K2_ActivateAbility",
            pre = function() set_duel_active(true, true, false) end,
        },
        {
            key = "HUD_Cheer",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_Cheer.GA_MainGameState_Cheer_C:K2_ActivateAbilityFromEvent",
            pre = function()
                hide_bell_splash()
                set_duel_active(true, false, false)
            end,
        },
        {
            key = "HUD_DrawCard",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_DrawCard.GA_MainGameState_DrawCard_C:K2_ActivateAbility",
            pre = function() set_duel_active(true, false, true) end,
        },
        {
            key = "HUD_BustBartender",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_BustBartender.GA_MainGameState_BustBartender_C:K2_ActivateAbility",
            pre = function() set_duel_active(false, false, false) end,
        },
        {
            key = "HUD_BustPlayer",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_BustPlayer.GA_MainGameState_BustPlayer_C:K2_ActivateAbility",
            pre = function() set_duel_active(false, false, false) end,
        },
        {
            key = "HUD_BustBoth",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_BustBoth.GA_MainGameState_BustBoth_C:K2_ActivateAbility",
            pre = function() set_duel_active(false, false, false) end,
        },
        {
            key = "HUD_GameOver",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_GameOver.GA_MainGameState_GameOver_C:K2_ActivateAbility",
            pre = function() set_duel_active(false, false, false) end,
        },
        {
            key = "HUD_OnEndMainGame",
            path = "/Game/Bacchus/Gameplay/MainGame/BP_MainGameDirector.BP_MainGameDirector_C:OnEndMainGame",
            pre = function() set_duel_active(false, false, false) end,
        },
    }

    HudUI.try_attach_bp_hooks()
    pcall(function()
        RegisterHook("/Script/Engine.PlayerController:ClientRestart", function()
            cached_font_obj = nil
            cached_font_typeface = nil
            tex_cache = {}
            bell_media_player = nil
            bell_sound_comp = nil
            set_duel_active(false, false)
            ExecuteInGameThreadWithDelay(500, function()
                HudUI.try_attach_bp_hooks()
            end)
        end)
    end)

    local retry_handle = nil
    retry_handle = LoopInGameThreadWithDelay(1500, function()
        if all_bp_hooked then
            if retry_handle then pcall(CancelDelayedAction, retry_handle) end
            return true
        end
        HudUI.try_attach_bp_hooks()
        return false
    end)

    -- If hot-reloaded mid-match with glasses already on board, show immediately
    ExecuteInGameThreadAfterFrames(1, function()
        local sub = Helpers.get_main_game_subsystem()
        local gph = sub and Helpers.safe_get(sub, "GlassPlacementHandler")
        if Helpers.is_valid(gph) then
            local gl = Helpers.array_to_table(Helpers.safe_get(gph, "GlassesOnBoard"))
            if #gl > 0 then
                set_duel_active(true, true, true)
            end
        end
    end)

    log("Stage 3 (v1.0) HudUI initialized (event-driven, GC-safe pinned textures, battle-only visibility).")
end

return HudUI
