-- DGR-HardMode Stage 3 (v1.0 Phase 2) Native UMG Fam's Hand Button & Modal Frame
-- Matches user's 21.12.2026 concept:
--   - Trigger button ("Проверить руку Фамм" / "Check Fam's hand") on right edge above vanilla HandCheck/StatusCheck button.
--   - Dedicated modal ("Карты Фамм" / "Fam's Cards") with custom distressed frame, tilted header banner,
--     real cooked card art (UBCS_SkillItemDataAsset.Icon), hover zoom + live localized rank description,
--     cooldown badges, and custom "Назад" / "Back" button.
-- Crash-safe GC design:
--   - All custom PNG textures loaded once & permanently pinned to live UImage widgets (UPROPERTY refs).
--   - Pre-allocated 5 card slots (toggled via Visibility) — zero dynamic widget churn on open/close.
--   - Lightweight 50ms hover/click poller runs ONLY while in_duel == true (pure boolean IsHovered/IsPressed checks).
-- Rule: Strictly EN technical logs; player-facing labels use I18N (RU/EN) + native game localized FText.
local Config = require("config")
local Helpers = require("helpers")
local I18N = require("i18n")
local UIHooks = require("ui_hooks")
local FamHand = require("fam_hand")
local PlayerRules = require("player_rules")
local CustomCards = require("custom_cards")
local HudUI = require("hud_ui")

local HudFamHand = {}

local logger_fn = nil
local initialized = false
local hooked = {}
local bp_hook_targets = {}
local all_bp_hooked = false

-- ESlateVisibility enum values
local VIS_VISIBLE = 0
local VIS_COLLAPSED = 1
local VIS_HIDDEN = 2
local VIS_HIT_TEST_INVISIBLE = 3
local VIS_SELF_HIT_TEST_INVISIBLE = 4

-- Palette
local COL_WHITE         = { R = 1.00, G = 0.98, B = 0.98, A = 1.00 }
local COL_BLACK         = { R = 0.00, G = 0.00, B = 0.00, A = 1.00 }
local COL_TRANSPARENT   = { R = 0.00, G = 0.00, B = 0.00, A = 0.00 }
local COL_BACKDROP      = { R = 0.02, G = 0.01, B = 0.03, A = 0.78 }
local COL_DARK_TEXT     = { R = 0.11, G = 0.09, B = 0.11, A = 1.00 }
local COL_DESC_BG       = { R = 0.05, G = 0.04, B = 0.06, A = 0.94 }
local COL_RIBBON_TRICK  = { R = 0.06, G = 0.48, B = 0.30, A = 0.96 }
local COL_RIBBON_PASS   = { R = 0.62, G = 0.10, B = 0.30, A = 0.96 }
local COL_RIBBON_CD     = { R = 0.44, G = 0.18, B = 0.14, A = 0.96 }
local COL_DESC_TEXT     = { R = 0.48, G = 0.92, B = 0.72, A = 1.00 }
local COL_META_TEXT     = { R = 0.95, G = 0.76, B = 0.44, A = 1.00 }
local COL_CATEGORY_TEXT = { R = 0.76, G = 0.74, B = 0.78, A = 1.00 }
local COL_CARD_DIM      = { R = 0.50, G = 0.44, B = 0.48, A = 1.00 }
local COL_CD_BADGE      = { R = 0.82, G = 0.09, B = 0.28, A = 0.96 }
local COL_FRAME_BG      = { R = 1.00, G = 1.00, B = 1.00, A = 0.92 }
local COL_FALLBACK_CARD = { R = 0.14, G = 0.06, B = 0.12, A = 0.95 }

local MAX_CARD_SLOTS = 5
local MODAL_ZORDER = 200
local NATIVE_DIALOGUE_PATH = "/Game/Bacchus/Art/UI/Common/WB_CommonDialogue.WB_CommonDialogue_C"
local CARD_HOVER_SE_PATH = "/Game/Bacchus/Audio/SE/OpenInfoPanel.OpenInfoPanel"
local FAM_CD_DIGIT_HEIGHT_RATIO = 0.25 -- reduced by 60% from 0.62 (~94pt on 380px card, ~80pt on 320px card)
local PLAYER_CD_FONT_SIZE = 38.0       -- +50% larger than prior ~24pt player card digit, centered directly under the roses
local PLAYER_CD_TOP_PADDING = 62.0     -- right below the rose rank strip at top of player cards

-- Exact slide animation defaults from WB_MainGame_HandCheckButton_C (.jmap)
local SLIDE_OFFSET_X    = 500.0
local SLIDE_IN_SECONDS  = 0.30
local SLIDE_OUT_SECONDS = 0.15

-- Exact 1920x1080 dimensions measured from vanilla screenshots (anchor Y=0.483 -> y=521.6):
--   SelectTrickCard (phase==1, gothic picture frame, inner right edge x=1782):
--     vanilla "Проверить состояние": x=1442..1782 (340px visible), y=482..563 (82px high)
--   SuggestChangeRules / PlayDrinkToBoard (phase==0/3, hcAvail=true, full screen x=1920):
--     vanilla "Проверить руку": x=1561..1920 (359px visible), y=481..563 (82px high)
--   SelectGlassPlayer (phase==2, full screen x=1920, scoreboard occupies y<=474):
--     vanilla "Проверить состояние": x=1562..1920 (358px visible), y=574..655 (82px high)
-- Right edge overhangs clip boundary by 22px so fam_btn_normal.png's closed right border is clipped off.
local BTN_HEIGHT       = 82.0
local BTN_OVERHANG_R   = 22.0
local BTN_POS_Y_HIGH   = -93.0 -- center y=428.6 (y=388..469, ~13px gap above y=482)
local BTN_POS_Y_GLASS  = -1.0  -- center y=520.6 (y=480..561, ~13px gap above y=574)
local BTN_FULL_WIDTH   = 380.0 -- 358px visible + 22px clipped right -> left border x=1562
local BTN_FRAME_CLIP_R = 138.0 -- 1920 - 1782 inner border of gothic frame during SelectTrickCard
local BTN_FRAME_WIDTH  = 362.0 -- 340px visible + 22px clipped right -> left border x=1442

-- Modal geometry matching concept_of_femme's_hand_check.jpeg (1920x1080)
local MODAL_FRAME_W    = 1280.0 -- 1024x518 exact aspect (1.977)
local MODAL_FRAME_H    = 648.0
local MODAL_FRAME_Y    = 10.0   -- spans y=226..874, x=320..1600
local MODAL_HDR_W      = 600.0  -- 720x221 exact aspect (3.26)
local MODAL_HDR_H      = 184.0
local MODAL_HDR_X      = -14.0
local MODAL_HDR_Y      = -322.0 -- overlaps top edge of frame (y=126..310)
local MODAL_DESC_Y     = 408.0  -- overlaps bottom edge of frame (y~884..1072)
local MODAL_BACK_W     = 300.0  -- 360x86 exact aspect (4.19)
local MODAL_BACK_H     = 72.0
local MODAL_BACK_X     = 515.0  -- x=1475..1775 (19px clean gap right of ~992px WB_CommonDialogue_C)
local MODAL_BACK_Y     = 368.0

-- Live UMG widget references
local btn_root = nil
local btn_clip_canvas = nil
local btn_clip_slot = nil
local btn_control = nil
local btn_sb = nil
local btn_slot = nil
local btn_img_normal = nil
local btn_img_hover = nil
local btn_has_normal_tex = false
local btn_has_hover_tex = false
local btn_text_block = nil

local modal_root = nil
local modal_backdrop_btn = nil
local modal_header_tb = nil
local modal_empty_tb = nil
local modal_desc_native = nil
local modal_desc_cat_tb = nil
local modal_desc_ribbon = nil
local modal_desc_title_tb = nil
local modal_desc_body_tb = nil
local modal_desc_meta_tb = nil
local back_btn_control = nil
local back_img_normal = nil
local back_img_hover = nil
local back_has_normal_tex = false
local back_has_hover_tex = false
local back_text_block = nil
local card_slots = {} -- array [1..MAX_CARD_SLOTS] of slot tables
local saved_hidden_widgets = {}
local saved_hidden_keys = {}

-- Cached assets, subsystems & font
local tex_cache = {}
local cached_font_obj = nil
local cached_font_typeface = nil
local cached_sc_sub = nil
local cached_main_sub = nil
local cached_prog_sub = nil
local cached_hover_se = nil
local player_card_cd_widgets = {} -- [card_fullname] = { card = w, img = im, tb = UTextBlock, slot = oslot }
local patched_dialogue_widgets = {} -- [dlg_fullname] = true
local cd_tooltip_logged_once = false
local dialogue_poll_cache = {} -- live non-modal WB_CommonDialogue_C instances
local last_dlg_scan_clock = 0.0
local assets_dir = nil

-- State
local state = {
    in_duel = false,
    btn_phase_allowed = false, -- true during active duel phases where StatusCheck may appear
    vanilla_phase = 0,         -- live UBCS_StatusCheckSubsystem:GetAvailablePhase() (0=None,1=Card,2=Glass,3=Hand)
    vanilla_hc_avail = false,  -- live UBCS_StatusCheckSubsystem:IsHandCheckAvailable()
    vanilla_status_open = false,
    btn_layout_mode = nil,     -- "framed" (SelectTrickCard), "glass" (SelectGlassPlayer), "full" (SuggestChangeRules/PlayDrinkToBoard)
    modal_open = false,
    steal_mode = false,        -- true when player activated Adrenaline and must pick a card to steal
    btn_visible = false,       -- logical target (true when button should be slid in)
    btn_hovered = false,
    back_hovered = false,
    hovered_card_idx = 0,
    selected_card_idx = 1,
    anim_progress = 0.0,       -- 0.0 = hidden (+500px off-screen right), 1.0 = fully visible (X=0)
    anim_active = false,
    anim_gen = 0,
    anim_dir = 0,
    anim_start_clock = 0.0,
    anim_start_progress = 0.0,
    last_click_clock = 0.0,
    prev_btn_pressed = false,
    prev_back_pressed = false,
    prev_backdrop_pressed = false,
    prev_card_pressed = false,
    pending_refresh = false,
    pending_destroy = false,
    is_hard_cached = nil,
    native_cm_warned = false,
    player_cd_anim_active = false,
}

-- Snapshot of displayed cards for hover inspection
local displayed_cards = {}

function HudFamHand.set_logger(fn)
    logger_fn = fn
end

local function log(msg)
    local s = "[HUD-FAM] " .. tostring(msg)
    Helpers.log(s)
    if logger_fn then
        pcall(logger_fn, s)
    end
end

local function get_assets_dir()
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
    if f then f:close(); return true end
    return false
end

local function clear_runtime_caches(clear_assets)
    cached_sc_sub = nil
    cached_main_sub = nil
    cached_prog_sub = nil
    state.is_hard_cached = nil
    player_card_cd_widgets = {}
    patched_dialogue_widgets = {}
    dialogue_poll_cache = {}
    last_dlg_scan_clock = 0.0
    if clear_assets then
        tex_cache = {}
        cached_font_obj = nil
        cached_font_typeface = nil
        cached_hover_se = nil
    end
end

local function play_card_hover_sound()
    local pc = Helpers.get_player_controller()
    if not pc then return end
    if not (cached_hover_se and Helpers.is_valid(cached_hover_se)) then
        pcall(function() cached_hover_se = StaticFindObject(CARD_HOVER_SE_PATH) end)
        if not Helpers.is_valid(cached_hover_se) then
            pcall(function() cached_hover_se = LoadAsset(CARD_HOVER_SE_PATH) end)
        end
    end
    if not Helpers.is_valid(cached_hover_se) then return end
    local played = false
    pcall(function()
        local alib = StaticFindObject("/Script/Bacchus.Default__BCS_AudioLibrary")
        if Helpers.is_valid(alib) then
            alib:PlaySE(pc, cached_hover_se, 1.0)
            played = true
        end
    end)
    if not played then
        pcall(function()
            local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
            if Helpers.is_valid(gs) then
                gs:PlaySound2D(pc, cached_hover_se, 1.0, 1.0, 0.0, nil, nil, false)
            end
        end)
    end
end

local function is_duel_allowed()
    if not Config.HUD_ENABLED then return false end
    if not state.in_duel then return false end
    if not (cached_main_sub and Helpers.is_valid(cached_main_sub)) then
        cached_main_sub = Helpers.get_main_game_subsystem()
    end
    if not cached_main_sub then return false end
    local director = Helpers.safe_get(cached_main_sub, "MainGameDirector")
    if not Helpers.is_valid(director) then return false end
    if Config.HARD_MODE_ONLY then
        if state.is_hard_cached == nil then
            if not (cached_prog_sub and Helpers.is_valid(cached_prog_sub)) then
                cached_prog_sub = Helpers.get_progress_subsystem()
            end
            if cached_prog_sub then
                local ok, diff = pcall(function() return cached_prog_sub:GetDifficulty() end)
                if ok and diff ~= nil then
                    state.is_hard_cached = (diff == 1)
                end
            end
        end
        if state.is_hard_cached ~= true then
            return false
        end
    end
    return true
end

local function load_texture_optional(filename, world_ctx)
    local cached = tex_cache[filename]
    if cached and Helpers.is_valid(cached) then
        return cached
    end
    local full_path = get_assets_dir() .. "/" .. filename
    if not file_exists(full_path) then return nil end
    local rlib = nil
    pcall(function() rlib = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary") end)
    if not Helpers.is_valid(rlib) then return nil end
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
                        break
                    end
                end
            end
        end
    end)
    return cached_font_obj, cached_font_typeface
end

local function make_widget(class_path, outer)
    local cls = StaticFindObject(class_path)
    if not Helpers.is_valid(cls) then return nil end
    local ok, obj = pcall(function() return StaticConstructObject(cls, outer) end)
    if ok and Helpers.is_valid(obj) then return obj end
    return nil
end

local function style_text(tb, size, color, shadow_a, outline_size, shadow_off)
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
            font.Size = size
            if font.OutlineSettings then
                font.OutlineSettings.OutlineSize = outline_size or 2
                font.OutlineSettings.OutlineColor = COL_BLACK
            end
            tb.Font = font
            -- Also invoke SetFont() so Slate invalidates glyph size immediately on foreign widgets (e.g. WB_MainGame_SkillCard_C)
            pcall(function() tb:SetFont(font) end)
        end
    end)
    pcall(function()
        tb:SetColorAndOpacity({
            SpecifiedColor = color or COL_WHITE,
            ColorUseRule = 0,
        })
    end)
    local so = shadow_off or 2.0
    pcall(function()
        tb:SetShadowOffset({ X = so, Y = so })
        tb:SetShadowColorAndOpacity({ R = 0.0, G = 0.0, B = 0.0, A = shadow_a or 0.85 })
    end)
    pcall(function() tb:SetVisibility(VIS_HIT_TEST_INVISIBLE) end)
end

local function unwrap_val(v)
    if type(v) == "userdata" then
        local ok, inner = pcall(function() return v:get() end)
        if ok then return inner end
    end
    return v
end

-- Extract localized title, description, and cooked card texture directly from UBCS_SkillItemDataAsset
local function extract_card_display(card)
    if not card or card.id == nil then return nil end
    local is_passive = (Config.PASSIVE_ALCOHOL_OFFSETS[card.id] ~= nil)
    local title = FamHand.skill_name(card.id)
    local desc = ""
    local icon_tex = nil
    local asset = FamHand.get_skill_asset(card.id)

    if Helpers.is_valid(asset) then
        pcall(function()
            local nm = asset.ItemName
            if nm then
                local s = nm:ToString()
                if s and s ~= "" then title = s end
            end
        end)
        pcall(function()
            local ic = asset.Icon
            if Helpers.is_valid(ic) then icon_tex = ic end
        end)

        local want_rank0 = is_passive and 0 or math.max(0, math.min(3, (tonumber(card.rank) or 1) - 1))
        pcall(function()
            local sdm = asset.SkillDataMap
            if sdm and sdm.ForEach then
                sdm:ForEach(function(_, sd_ref)
                    local sd = unwrap_val(sd_ref)
                    if not sd then return end
                    if not Helpers.is_valid(icon_tex) then
                        pcall(function()
                            local icons = Helpers.array_to_table(sd.Icons)
                            if icons[1] and Helpers.is_valid(icons[1]) then
                                icon_tex = icons[1]
                            end
                        end)
                    end
                    if desc == "" then
                        pcall(function()
                            local rdm = sd.RankDataMap
                            if rdm and rdm.ForEach then
                                local first_desc = ""
                                rdm:ForEach(function(rk_ref, rd_ref)
                                    local rk = tonumber(unwrap_val(rk_ref))
                                    local rd = unwrap_val(rd_ref)
                                    if rd then
                                        local ok_d, dtxt = pcall(function()
                                            return rd.SkillDescriptionMain and rd.SkillDescriptionMain:ToString() or ""
                                        end)
                                        if ok_d and dtxt and dtxt ~= "" then
                                            if first_desc == "" then first_desc = dtxt end
                                            if rk == want_rank0 then desc = dtxt end
                                        end
                                    end
                                end)
                                if desc == "" then desc = first_desc end
                            end
                        end)
                    end
                end)
            end
        end)
    end

    local full_title = title
    if not is_passive then
        if (tonumber(card.rank) or 1) >= 4 then
            full_title = I18N.t("hud_fam_rank_max_fmt", title)
        else
            full_title = I18N.t("hud_fam_rank_fmt", title, tonumber(card.rank) or 1)
        end
    end

    local req_alc = FamHand.get_required_alcohol(card.id, card.rank)
    local unlock_turn = FamHand.cooldowns[card.id]
    local cd_left = 0
    if unlock_turn and FamHand.turn_seq < unlock_turn then
        cd_left = unlock_turn - FamHand.turn_seq
    end

    local meta_str = ""
    if is_passive then
        local off = Config.PASSIVE_ALCOHOL_OFFSETS[card.id] or 0
        local tl = tonumber(card.turns_left) or 0
        meta_str = string.format("%s (%+d)  •  %s",
            I18N.t("hud_fam_category_passive"), off, I18N.t("hud_fam_meta_turns", tl))
    else
        local st_part = (cd_left > 0) and I18N.format_available_in(cd_left) or I18N.t("hud_fam_meta_ready")
        meta_str = string.format("%s  •  %s", I18N.t("hud_fam_meta_req", req_alc), st_part)
    end

    return {
        card = card,
        is_passive = is_passive,
        title = title,
        full_title = full_title,
        desc = desc,
        meta = meta_str,
        icon_tex = icon_tex,
        cd_left = cd_left,
    }
end

local function restore_other_ui(skip_refresh)
    for i = #saved_hidden_widgets, 1, -1 do
        local entry = saved_hidden_widgets[i]
        if entry and entry.widget and Helpers.is_valid(entry.widget) then
            pcall(function() entry.widget:SetVisibility(entry.vis) end)
        end
    end
    saved_hidden_widgets = {}
    saved_hidden_keys = {}
    pcall(function() HudUI.set_suppressed(false, skip_refresh) end)
end

local function hide_other_ui()
    pcall(function() HudUI.set_suppressed(true) end)
    -- Compare by GetFullName() as well as userdata equality because FindAllOf() can return fresh wrappers
    local skip_names = {}
    local function add_skip(w)
        if w and Helpers.is_valid(w) then
            local sn = Helpers.safe_name(w)
            if sn and sn ~= "" then skip_names[sn] = true end
        end
    end
    add_skip(modal_root)
    add_skip(btn_root)
    add_skip(modal_desc_native)

    local hidden_names = {}
    pcall(function()
        local all = FindAllOf("UserWidget") or {}
        for _, w in ipairs(all) do
            if Helpers.is_valid(w) then
                local nm = Helpers.safe_name(w)
                if nm and nm ~= ""
                    and not nm:find("Default__", 1, true)
                    and not skip_names[nm]
                    and not saved_hidden_keys[nm]
                then
                    local ok_vp, in_vp = pcall(function() return w:IsInViewport() end)
                    if ok_vp and in_vp == true then
                        local ok_v, cur_vis = pcall(function() return w:GetVisibility() end)
                        if ok_v and cur_vis ~= nil and cur_vis ~= VIS_COLLAPSED and cur_vis ~= VIS_HIDDEN then
                            saved_hidden_keys[nm] = true
                            saved_hidden_widgets[#saved_hidden_widgets + 1] = { widget = w, vis = cur_vis }
                            pcall(function() w:SetVisibility(VIS_COLLAPSED) end)
                            local short_cls = nm:match("^([^%s]+)") or nm
                            hidden_names[#hidden_names + 1] = short_cls
                        end
                    end
                end
            end
        end
    end)
    if #hidden_names > 0 then
        log(string.format("Hid %d viewport widget(s) while modal open: %s", #hidden_names, table.concat(hidden_names, ", ")))
    end
end

function HudFamHand.destroy()
    state.anim_active = false
    state.anim_gen = state.anim_gen + 1
    state.anim_dir = 0
    state.player_cd_anim_active = false
    restore_other_ui(true)
    if btn_root and Helpers.is_valid(btn_root) then
        pcall(function() btn_root:RemoveFromParent() end)
    end
    if modal_root and Helpers.is_valid(modal_root) then
        pcall(function() modal_root:RemoveFromParent() end)
    end
    btn_root = nil
    btn_clip_canvas = nil
    btn_clip_slot = nil
    btn_control = nil
    btn_sb = nil
    btn_slot = nil
    btn_img_normal = nil
    btn_img_hover = nil
    btn_has_normal_tex = false
    btn_has_hover_tex = false
    btn_text_block = nil
    clear_runtime_caches(false)

    modal_root = nil
    modal_backdrop_btn = nil
    modal_header_tb = nil
    modal_empty_tb = nil
    modal_desc_native = nil
    modal_desc_cat_tb = nil
    modal_desc_ribbon = nil
    modal_desc_title_tb = nil
    modal_desc_body_tb = nil
    modal_desc_meta_tb = nil
    back_btn_control = nil
    back_img_normal = nil
    back_img_hover = nil
    back_has_normal_tex = false
    back_has_hover_tex = false
    back_text_block = nil
    card_slots = {}
    displayed_cards = {}

    state.modal_open = false
    state.steal_mode = false
    state.btn_visible = false
    state.vanilla_phase = 0
    state.vanilla_hc_avail = false
    state.vanilla_status_open = false
    state.btn_layout_mode = nil
    state.btn_hovered = false
    state.back_hovered = false
    state.hovered_card_idx = 0
    state.anim_progress = 0.0
    state.anim_start_clock = 0.0
    state.anim_start_progress = 0.0
    state.prev_btn_pressed = false
    state.prev_back_pressed = false
    state.prev_backdrop_pressed = false
    state.prev_card_pressed = false
    state.native_cm_warned = false
end

local MOD_MARKER_TEXTS = {
    ["Проверить руку Фамм"] = true,
    ["Check Fam's hand"] = true,
    ["Карты Фамм"] = true,
    ["Fam's Cards"] = true,
    ["Выберите карту для кражи"] = true,
    ["Pick a card to steal"] = true,
}

local function cleanup_orphaned_mod_widgets()
    -- Remove any duplicate bare UserWidgets left in the viewport by previous Lua VMs after Ctrl+R hot-reload.
    local removed = 0
    local my_btn_name = (btn_root and Helpers.is_valid(btn_root)) and Helpers.safe_name(btn_root) or ""
    local my_modal_name = (modal_root and Helpers.is_valid(modal_root)) and Helpers.safe_name(modal_root) or ""
    pcall(function()
        local tbs = FindAllOf("TextBlock") or {}
        local uws = FindAllOf("UserWidget") or {}
        local uw_trees = {}
        for _, w in ipairs(uws) do
            if Helpers.is_valid(w) then
                local wn = Helpers.safe_name(w)
                if wn:find("^UserWidget ", 1) and wn ~= my_btn_name and wn ~= my_modal_name then
                    local ok_vp, in_vp = pcall(function() return w:IsInViewport() end)
                    if ok_vp and in_vp == true then
                        local wt = Helpers.safe_get(w, "WidgetTree")
                        if Helpers.is_valid(wt) then
                            uw_trees[Helpers.safe_name(wt)] = w
                        end
                    end
                end
            end
        end
        if next(uw_trees) == nil then return end
        local to_remove = {}
        for _, tb in ipairs(tbs) do
            if Helpers.is_valid(tb) then
                local ok_t, txt = pcall(function() return tb:GetText():ToString() end)
                if ok_t and txt and MOD_MARKER_TEXTS[txt] then
                    local ok_o, outer = pcall(function() return tb:GetOuter() end)
                    if ok_o and Helpers.is_valid(outer) then
                        local owner = uw_trees[Helpers.safe_name(outer)]
                        if owner then
                            to_remove[Helpers.safe_name(owner)] = owner
                        end
                    end
                end
            end
        end
        for _, w in pairs(to_remove) do
            pcall(function() w:RemoveFromParent() end)
            removed = removed + 1
        end
    end)
    if removed > 0 then
        log(string.format("Cleaned up %d orphaned mod widget(s) from prior hot-reload.", removed))
    end
end

local last_pause_check_clock = -1.0
local cached_pause_open = false

local function is_pause_menu_open()
    local now = os.clock()
    if last_pause_check_clock >= 0 and (now - last_pause_check_clock) < 0.15 then
        return cached_pause_open
    end
    last_pause_check_clock = now
    local open = false
    pcall(function()
        local menus = FindAllOf("BCS_GameMenuWidget") or {}
        for _, m in ipairs(menus) do
            if Helpers.is_valid(m) then
                local mn = Helpers.safe_name(m)
                if not mn:find("Default__", 1, true) then
                    local ok_vp, in_vp = pcall(function() return m:IsInViewport() end)
                    if ok_vp and in_vp == true then
                        local ok_v, vis = pcall(function() return m:GetVisibility() end)
                        if ok_v and vis ~= VIS_COLLAPSED and vis ~= VIS_HIDDEN then
                            open = true
                            break
                        end
                    end
                end
            end
        end
    end)
    cached_pause_open = open
    return open
end

local function build_widgets()
    if btn_root and Helpers.is_valid(btn_root)
        and modal_root and Helpers.is_valid(modal_root)
        and btn_control and Helpers.is_valid(btn_control)
        and btn_clip_slot and Helpers.is_valid(btn_clip_slot)
        and back_btn_control and Helpers.is_valid(back_btn_control)
        and modal_backdrop_btn and Helpers.is_valid(modal_backdrop_btn)
    then
        return true
    end
    HudFamHand.destroy()
    cleanup_orphaned_mod_widgets()

    local pc = Helpers.get_player_controller()
    if not pc then return false, "PlayerController unavailable" end

    local wbl = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    local uw_cls = StaticFindObject("/Script/UMG.UserWidget")
    if not Helpers.is_valid(wbl) or not Helpers.is_valid(uw_cls) then
        return false, "UMG WidgetBlueprintLibrary/UserWidget missing"
    end

    -- Load all 6 custom textures once (pinned permanently to UImage UPROPERTY children)
    local tex_btn_n   = load_texture_optional("fam_btn_normal.png", pc)
    local tex_btn_h   = load_texture_optional("fam_btn_hover.png", pc)
    local tex_bg      = load_texture_optional("fam_hand_bg.png", pc)
    local tex_header  = load_texture_optional("fam_hand_header.png", pc)
    local tex_back_n  = load_texture_optional("back_btn_normal.png", pc)
    local tex_back_h  = load_texture_optional("back_btn_hover.png", pc)

    -- =========================================================================
    -- WIDGET 1: RIGHT-EDGE TRIGGER BUTTON ("Проверить руку Фамм", ZOrder=45)
    -- UOverlay hosts border images + label with zero UButton padding shift,
    -- topped by an empty transparent UButton hit-target. Right edge overhangs
    -- clip boundary by 22px so only the open horizontal lines meet the edge.
    -- =========================================================================
    local ok_bw, bw = pcall(function() return wbl:Create(pc, uw_cls, pc) end)
    if not ok_bw or not Helpers.is_valid(bw) then
        return false, "Failed to create trigger button UserWidget"
    end
    local btree = Helpers.safe_get(bw, "WidgetTree")
    if not Helpers.is_valid(btree) then
        btree = make_widget("/Script/UMG.WidgetTree", bw)
        if not btree then return false, "Failed to create btn WidgetTree" end
        pcall(function() bw.WidgetTree = btree end)
    end
    local bcanvas = make_widget("/Script/UMG.CanvasPanel", btree)
    if not bcanvas then return false, "Failed to create btn CanvasPanel" end
    pcall(function() btree.RootWidget = bcanvas end)
    pcall(function() bcanvas:SetVisibility(VIS_SELF_HIT_TEST_INVISIBLE) end)
    pcall(function() bw:SetVisibility(VIS_COLLAPSED) end)

    local b_clip = make_widget("/Script/UMG.CanvasPanel", btree)
    local b_btn  = make_widget("/Script/UMG.Button", btree)
    local b_sb   = make_widget("/Script/UMG.SizeBox", btree)
    local b_ov   = make_widget("/Script/UMG.Overlay", btree)
    local b_in   = make_widget("/Script/UMG.Image", btree)
    local b_ih   = make_widget("/Script/UMG.Image", btree)
    local b_tb   = make_widget("/Script/UMG.TextBlock", btree)
    local b_clip_slot = nil
    local b_cslot = nil

    if b_clip and b_btn and b_sb and b_ov and b_in and b_ih and b_tb then
        pcall(function()
            -- ClipToBounds (1) prevents our button from poking out over the gothic frame on SelectTrickCard
            -- and ensures it emerges strictly at the same edge as vanilla's button (x=1782 or x=1920).
            b_clip:SetVisibility(VIS_SELF_HIT_TEST_INVISIBLE)
            b_clip:SetClipping(1)
            b_clip_slot = bcanvas:AddChildToCanvas(b_clip)
            if Helpers.is_valid(b_clip_slot) then
                b_clip_slot:SetAnchors({ Minimum = { X = 0.0, Y = 0.0 }, Maximum = { X = 1.0, Y = 1.0 } })
                b_clip_slot:SetOffsets({ Left = 0.0, Top = 0.0, Right = 0.0, Bottom = 0.0 })
            end

            b_sb:SetWidthOverride(BTN_FULL_WIDTH)
            b_sb:SetHeightOverride(BTN_HEIGHT)
            b_sb:SetVisibility(VIS_SELF_HIT_TEST_INVISIBLE)
            -- Start tucked off-screen right (exact vanilla SlideOffsetX=500.0)
            b_sb:SetRenderTranslation({ X = SLIDE_OFFSET_X, Y = 0.0 })
            b_ov:SetVisibility(VIS_SELF_HIT_TEST_INVISIBLE)

            -- fam_btn_normal.png provides the torn-edge border (alpha=0 interior)
            if tex_btn_n then
                b_in:SetBrushFromTexture(tex_btn_n, false)
                b_in:SetVisibility(VIS_HIT_TEST_INVISIBLE)
            else
                b_in:SetVisibility(VIS_COLLAPSED)
            end
            local sn = b_ov:AddChildToOverlay(b_in)
            if Helpers.is_valid(sn) then
                sn:SetHorizontalAlignment(0)
                sn:SetVerticalAlignment(0)
            end

            if tex_btn_h then b_ih:SetBrushFromTexture(tex_btn_h, false) end
            b_ih:SetVisibility(VIS_COLLAPSED)
            local sh = b_ov:AddChildToOverlay(b_ih)
            if Helpers.is_valid(sh) then
                sh:SetHorizontalAlignment(0)
                sh:SetVerticalAlignment(0)
            end

            style_text(b_tb, 21.5, COL_WHITE, 0.90)
            b_tb:SetText(FText(I18N.t("hud_btn_fam_hand")))
            local st = b_ov:AddChildToOverlay(b_tb)
            if Helpers.is_valid(st) then
                st:SetHorizontalAlignment(2) -- HAlign_Center
                st:SetVerticalAlignment(2)   -- VAlign_Center
                -- Extra right padding centers label inside the visible portion (excluding 22px clipped overhang)
                st:SetPadding({ Left = 10, Top = 0, Right = 32, Bottom = 2 })
            end

            -- Empty transparent hit-target layered over visuals so UButton default padding never shifts the border
            b_btn:SetBackgroundColor(COL_TRANSPARENT)
            b_btn:SetColorAndOpacity(COL_TRANSPARENT)
            b_btn:SetVisibility(VIS_VISIBLE)
            local sbtn = b_ov:AddChildToOverlay(b_btn)
            if Helpers.is_valid(sbtn) then
                sbtn:SetHorizontalAlignment(0) -- HAlign_Fill
                sbtn:SetVerticalAlignment(0)   -- VAlign_Fill
            end

            b_sb:SetContent(b_ov)

            b_cslot = b_clip:AddChildToCanvas(b_sb)
            if Helpers.is_valid(b_cslot) then
                b_cslot:SetAnchors({ Minimum = { X = 1.0, Y = 0.483 }, Maximum = { X = 1.0, Y = 0.483 } })
                b_cslot:SetAlignment({ X = 1.0, Y = 0.5 })
                b_cslot:SetPosition({ X = BTN_OVERHANG_R, Y = BTN_POS_Y_HIGH })
                b_cslot:SetAutoSize(true)
            end
        end)
    end

    local ok_ba = pcall(function() bw:AddToViewport(45) end)
    if not ok_ba then
        return false, "AddToViewport(45) failed for trigger button"
    end

    -- =========================================================================
    -- WIDGET 2: FULLSCREEN MODAL FRAME ("Карты Фамм", ZOrder=MODAL_ZORDER)
    -- =========================================================================
    local ok_mw, mw = pcall(function() return wbl:Create(pc, uw_cls, pc) end)
    if not ok_mw or not Helpers.is_valid(mw) then
        pcall(function() bw:RemoveFromParent() end)
        return false, "Failed to create modal UserWidget"
    end
    local mtree = Helpers.safe_get(mw, "WidgetTree")
    if not Helpers.is_valid(mtree) then
        mtree = make_widget("/Script/UMG.WidgetTree", mw)
        if not mtree then
            pcall(function() bw:RemoveFromParent() end)
            return false, "Failed to create modal WidgetTree"
        end
        pcall(function() mw.WidgetTree = mtree end)
    end
    local mcanvas = make_widget("/Script/UMG.CanvasPanel", mtree)
    if not mcanvas then
        pcall(function() bw:RemoveFromParent() end)
        return false, "Failed to create modal CanvasPanel"
    end
    pcall(function() mtree.RootWidget = mcanvas end)
    pcall(function() mcanvas:SetVisibility(VIS_SELF_HIT_TEST_INVISIBLE) end)
    pcall(function() mw:SetVisibility(VIS_COLLAPSED) end)

    -- 2.1 Fullscreen dark dimmer placed directly on CanvasPanel (NOT inside UButton:SetContent,
    -- because UButtonSlot defaults to HAlign_Center/VAlign_Center and shrinks a childless Border to 0x0!)
    local backdrop_fill = make_widget("/Script/UMG.Border", mtree)
    local backdrop_btn = make_widget("/Script/UMG.Button", mtree)
    if backdrop_fill then
        pcall(function()
            backdrop_fill:SetBrushColor(COL_BACKDROP)
            backdrop_fill:SetVisibility(VIS_HIT_TEST_INVISIBLE)
            local fslot = mcanvas:AddChildToCanvas(backdrop_fill)
            if Helpers.is_valid(fslot) then
                fslot:SetAnchors({ Minimum = { X = 0.0, Y = 0.0 }, Maximum = { X = 1.0, Y = 1.0 } })
                fslot:SetOffsets({ Left = 0, Top = 0, Right = 0, Bottom = 0 })
            end
        end)
    end
    if backdrop_btn then
        pcall(function()
            backdrop_btn:SetBackgroundColor(COL_TRANSPARENT)
            backdrop_btn:SetColorAndOpacity(COL_TRANSPARENT)
            backdrop_btn:SetVisibility(VIS_VISIBLE)
            local slot = mcanvas:AddChildToCanvas(backdrop_btn)
            if Helpers.is_valid(slot) then
                slot:SetAnchors({ Minimum = { X = 0.0, Y = 0.0 }, Maximum = { X = 1.0, Y = 1.0 } })
                slot:SetOffsets({ Left = 0, Top = 0, Right = 0, Bottom = 0 })
            end
        end)
    end

    -- 2.2 Main Center Card Frame (fam_hand_bg.png, 1024x518 -> 1280x648 matching concept)
    local frame_sb = make_widget("/Script/UMG.SizeBox", mtree)
    local frame_ov = make_widget("/Script/UMG.Overlay", mtree)
    local frame_img = make_widget("/Script/UMG.Image", mtree)
    local cards_hbox = make_widget("/Script/UMG.HorizontalBox", mtree)
    local empty_tb = make_widget("/Script/UMG.TextBlock", mtree)
    local built_slots = {}

    if frame_sb and frame_ov and frame_img and cards_hbox and empty_tb then
        pcall(function()
            frame_sb:SetWidthOverride(MODAL_FRAME_W)
            frame_sb:SetHeightOverride(MODAL_FRAME_H)
            frame_sb:SetVisibility(VIS_SELF_HIT_TEST_INVISIBLE)
            frame_ov:SetVisibility(VIS_SELF_HIT_TEST_INVISIBLE)

            if tex_bg then
                frame_img:SetBrushFromTexture(tex_bg, true)
                frame_img:SetColorAndOpacity(COL_FRAME_BG)
            else
                frame_img:SetColorAndOpacity(COL_DESC_BG)
            end
            frame_img:SetVisibility(VIS_HIT_TEST_INVISIBLE)
            local fbg_s = frame_ov:AddChildToOverlay(frame_img)
            if Helpers.is_valid(fbg_s) then
                fbg_s:SetHorizontalAlignment(0)
                fbg_s:SetVerticalAlignment(0)
            end

            -- Pre-allocate 5 visual-only card slots inside HorizontalBox (no name captions on cards)
            cards_hbox:SetVisibility(VIS_SELF_HIT_TEST_INVISIBLE)
            for i = 1, MAX_CARD_SLOTS do
                local c_btn = make_widget("/Script/UMG.Button", mtree)
                local c_sb  = make_widget("/Script/UMG.SizeBox", mtree)
                local c_ov  = make_widget("/Script/UMG.Overlay", mtree)
                local c_bg  = make_widget("/Script/UMG.Border", mtree)
                local c_img = make_widget("/Script/UMG.Image", mtree)
                local c_cd_tb = make_widget("/Script/UMG.TextBlock", mtree)

                if c_btn and c_sb and c_ov and c_bg and c_img and c_cd_tb then
                    local c_hslot = nil
                    pcall(function()
                        -- Host visuals directly in SizeBox -> Overlay topped by empty transparent UButton
                        -- so UE5 UButton default ContentPadding never expands slots past the 1280px frame.
                        c_sb:SetWidthOverride(256.0)
                        c_sb:SetHeightOverride(380.0)
                        c_sb:SetVisibility(VIS_COLLAPSED)
                        c_ov:SetVisibility(VIS_SELF_HIT_TEST_INVISIBLE)

                        c_bg:SetBrushColor(COL_FALLBACK_CARD)
                        c_bg:SetVisibility(VIS_HIT_TEST_INVISIBLE)
                        local s_bg = c_ov:AddChildToOverlay(c_bg)
                        if Helpers.is_valid(s_bg) then
                            s_bg:SetHorizontalAlignment(0)
                            s_bg:SetVerticalAlignment(0)
                        end

                        c_img:SetVisibility(VIS_HIT_TEST_INVISIBLE)
                        local s_im = c_ov:AddChildToOverlay(c_img)
                        if Helpers.is_valid(s_im) then
                            s_im:SetHorizontalAlignment(0)
                            s_im:SetVerticalAlignment(0)
                        end

                        -- Centered bare cooldown digit (~25% of card height, NO box / NO label)
                        style_text(c_cd_tb, math.floor(380.0 * FAM_CD_DIGIT_HEIGHT_RATIO), COL_WHITE, 0.90, 4, 2.5)
                        c_cd_tb:SetVisibility(VIS_COLLAPSED)
                        local s_cd = c_ov:AddChildToOverlay(c_cd_tb)
                        if Helpers.is_valid(s_cd) then
                            s_cd:SetHorizontalAlignment(2) -- HAlign_Center
                            s_cd:SetVerticalAlignment(2)   -- VAlign_Center
                        end

                        c_btn:SetBackgroundColor(COL_TRANSPARENT)
                        c_btn:SetColorAndOpacity(COL_TRANSPARENT)
                        c_btn:SetVisibility(VIS_VISIBLE)
                        local s_btn = c_ov:AddChildToOverlay(c_btn)
                        if Helpers.is_valid(s_btn) then
                            s_btn:SetHorizontalAlignment(0)
                            s_btn:SetVerticalAlignment(0)
                        end

                        c_sb:SetContent(c_ov)

                        c_hslot = cards_hbox:AddChildToHorizontalBox(c_sb)
                        if Helpers.is_valid(c_hslot) then
                            c_hslot:SetPadding({ Left = 10, Top = 0, Right = 10, Bottom = 0 })
                            c_hslot:SetVerticalAlignment(2) -- VAlign_Center
                        end
                    end)
                    built_slots[i] = {
                        btn = c_btn,
                        sb = c_sb,
                        hslot = c_hslot,
                        img = c_img,
                        bg = c_bg,
                        cd_tb = c_cd_tb,
                        base_angle = 0.0,
                    }
                end
            end

            local ch_slot = frame_ov:AddChildToOverlay(cards_hbox)
            if Helpers.is_valid(ch_slot) then
                ch_slot:SetHorizontalAlignment(2) -- HAlign_Center
                ch_slot:SetVerticalAlignment(2)   -- VAlign_Center
                ch_slot:SetPadding({ Left = 24, Top = 46, Right = 24, Bottom = 34 })
            end

            style_text(empty_tb, 26.0, COL_CATEGORY_TEXT, 0.85)
            empty_tb:SetText(FText(I18N.t("hud_fam_empty")))
            empty_tb:SetVisibility(VIS_COLLAPSED)
            local em_slot = frame_ov:AddChildToOverlay(empty_tb)
            if Helpers.is_valid(em_slot) then
                em_slot:SetHorizontalAlignment(2)
                em_slot:SetVerticalAlignment(2)
            end

            frame_sb:SetContent(frame_ov)

            local cslot = mcanvas:AddChildToCanvas(frame_sb)
            if Helpers.is_valid(cslot) then
                cslot:SetAnchors({ Minimum = { X = 0.5, Y = 0.5 }, Maximum = { X = 0.5, Y = 0.5 } })
                cslot:SetAlignment({ X = 0.5, Y = 0.5 })
                cslot:SetPosition({ X = 0.0, Y = MODAL_FRAME_Y })
                cslot:SetAutoSize(true)
            end
        end)
    end

    -- 2.3 Top Header Banner ("Карты Фамм" / "Fam's Cards", overlapping top edge of frame)
    local hdr_sb = make_widget("/Script/UMG.SizeBox", mtree)
    local hdr_ov = make_widget("/Script/UMG.Overlay", mtree)
    local hdr_img = make_widget("/Script/UMG.Image", mtree)
    local hdr_tb = make_widget("/Script/UMG.TextBlock", mtree)
    if hdr_sb and hdr_ov and hdr_img and hdr_tb then
        pcall(function()
            -- Exact 720:221 (3.26:1) aspect ratio of fam_hand_header.png
            hdr_sb:SetWidthOverride(MODAL_HDR_W)
            hdr_sb:SetHeightOverride(MODAL_HDR_H)
            hdr_sb:SetVisibility(VIS_HIT_TEST_INVISIBLE)
            hdr_ov:SetVisibility(VIS_HIT_TEST_INVISIBLE)

            if tex_header then
                hdr_img:SetBrushFromTexture(tex_header, true)
                hdr_img:SetVisibility(VIS_HIT_TEST_INVISIBLE)
            else
                hdr_img:SetVisibility(VIS_COLLAPSED)
            end
            local hs = hdr_ov:AddChildToOverlay(hdr_img)
            if Helpers.is_valid(hs) then
                hs:SetHorizontalAlignment(0)
                hs:SetVerticalAlignment(0)
            end

            style_text(hdr_tb, 34.0, COL_WHITE, 0.95)
            hdr_tb:SetText(FText(I18N.t("hud_fam_cards")))
            -- Matches upward ribbon tilt in femme_hand_header_design1.png
            pcall(function() hdr_tb:SetRenderTransformAngle(-5.2) end)
            local hts = hdr_ov:AddChildToOverlay(hdr_tb)
            if Helpers.is_valid(hts) then
                hts:SetHorizontalAlignment(2) -- HAlign_Center
                hts:SetVerticalAlignment(2)   -- VAlign_Center
                hts:SetPadding({ Left = 158, Top = 0, Right = 74, Bottom = 16 })
            end

            hdr_sb:SetContent(hdr_ov)

            local cslot = mcanvas:AddChildToCanvas(hdr_sb)
            if Helpers.is_valid(cslot) then
                cslot:SetAnchors({ Minimum = { X = 0.5, Y = 0.5 }, Maximum = { X = 0.5, Y = 0.5 } })
                cslot:SetAlignment({ X = 0.5, Y = 0.5 })
                cslot:SetPosition({ X = MODAL_HDR_X, Y = MODAL_HDR_Y })
                cslot:SetAutoSize(true)
            end
        end)
    end

    -- 2.4 Bottom Description Plaque: reuse native game WB_CommonDialogue_C (exact art/brush/divider!)
    local native_dlg = nil
    local desc_cat_tb = nil
    local desc_ribbon = nil
    local desc_ttl_tb = nil
    local desc_bdy_tb = nil
    local desc_mta_tb = nil

    local dlg_cls = nil
    pcall(function() dlg_cls = StaticFindObject(NATIVE_DIALOGUE_PATH) end)
    if not Helpers.is_valid(dlg_cls) then
        pcall(function() dlg_cls = LoadAsset(NATIVE_DIALOGUE_PATH) end)
    end
    if Helpers.is_valid(dlg_cls) then
        local ok_d, d = pcall(function() return wbl:Create(pc, dlg_cls, pc) end)
        if ok_d and Helpers.is_valid(d) then
            native_dlg = d
            pcall(function()
                native_dlg:SetVisibility(VIS_HIT_TEST_INVISIBLE)
                native_dlg:SetRenderOpacity(1.0)
                local cslot = mcanvas:AddChildToCanvas(native_dlg)
                if Helpers.is_valid(cslot) then
                    cslot:SetAnchors({ Minimum = { X = 0.5, Y = 0.5 }, Maximum = { X = 0.5, Y = 0.5 } })
                    cslot:SetAlignment({ X = 0.5, Y = 0.5 })
                    cslot:SetPosition({ X = 0.0, Y = MODAL_DESC_Y })
                    cslot:SetAutoSize(true)
                end
            end)
            log("Reused native game plaque: WB_CommonDialogue_C")
        else
            log("WARN: Failed to instantiate WB_CommonDialogue_C: " .. tostring(d))
        end
    else
        log("WARN: WB_CommonDialogue_C class unavailable; using fallback description box.")
    end

    if not native_dlg then
        -- Fallback only if native WB_CommonDialogue_C could not be loaded
        local desc_sb     = make_widget("/Script/UMG.SizeBox", mtree)
        local desc_border = make_widget("/Script/UMG.Border", mtree)
        local desc_vbox   = make_widget("/Script/UMG.VerticalBox", mtree)
        desc_cat_tb = make_widget("/Script/UMG.TextBlock", mtree)
        desc_ribbon = make_widget("/Script/UMG.Border", mtree)
        desc_ttl_tb = make_widget("/Script/UMG.TextBlock", mtree)
        desc_bdy_tb = make_widget("/Script/UMG.TextBlock", mtree)
        desc_mta_tb = make_widget("/Script/UMG.TextBlock", mtree)

        if desc_sb and desc_border and desc_vbox and desc_cat_tb and desc_ribbon and desc_ttl_tb and desc_bdy_tb and desc_mta_tb then
            pcall(function()
                desc_sb:SetWidthOverride(980.0)
                desc_sb:SetHeightOverride(216.0)
                desc_sb:SetVisibility(VIS_HIT_TEST_INVISIBLE)

                desc_border:SetBrushColor(COL_DESC_BG)
                desc_border:SetPadding({ Left = 28, Top = 14, Right = 28, Bottom = 14 })
                desc_border:SetVisibility(VIS_HIT_TEST_INVISIBLE)

                style_text(desc_cat_tb, 16.0, COL_CATEGORY_TEXT, 0.70)
                local s1 = desc_vbox:AddChildToVerticalBox(desc_cat_tb)
                if Helpers.is_valid(s1) then
                    s1:SetHorizontalAlignment(2)
                    s1:SetPadding({ Left = 0, Top = 0, Right = 0, Bottom = 4 })
                end

                desc_ribbon:SetBrushColor(COL_RIBBON_TRICK)
                desc_ribbon:SetPadding({ Left = 44, Top = 5, Right = 44, Bottom = 6 })
                desc_ribbon:SetVisibility(VIS_HIT_TEST_INVISIBLE)
                style_text(desc_ttl_tb, 24.0, COL_WHITE, 0.90)
                desc_ribbon:SetContent(desc_ttl_tb)
                local s2 = desc_vbox:AddChildToVerticalBox(desc_ribbon)
                if Helpers.is_valid(s2) then
                    s2:SetHorizontalAlignment(2)
                    s2:SetPadding({ Left = 0, Top = 0, Right = 0, Bottom = 12 })
                end

                style_text(desc_bdy_tb, 18.0, COL_DESC_TEXT, 0.80)
                pcall(function() desc_bdy_tb:SetAutoWrapText(true) end)
                local s3 = desc_vbox:AddChildToVerticalBox(desc_bdy_tb)
                if Helpers.is_valid(s3) then
                    s3:SetHorizontalAlignment(0)
                    s3:SetPadding({ Left = 6, Top = 0, Right = 6, Bottom = 10 })
                end

                style_text(desc_mta_tb, 16.0, COL_META_TEXT, 0.80)
                local s4 = desc_vbox:AddChildToVerticalBox(desc_mta_tb)
                if Helpers.is_valid(s4) then
                    s4:SetHorizontalAlignment(0)
                    s4:SetPadding({ Left = 6, Top = 0, Right = 6, Bottom = 0 })
                end

                desc_border:SetContent(desc_vbox)
                desc_sb:SetContent(desc_border)

                local cslot = mcanvas:AddChildToCanvas(desc_sb)
                if Helpers.is_valid(cslot) then
                    cslot:SetAnchors({ Minimum = { X = 0.5, Y = 0.5 }, Maximum = { X = 0.5, Y = 0.5 } })
                    cslot:SetAlignment({ X = 0.5, Y = 0.5 })
                    cslot:SetPosition({ X = 0.0, Y = MODAL_DESC_Y })
                    cslot:SetAutoSize(true)
                end
            end)
        end
    end

    -- 2.5 Bottom-Right "Назад" / "Back" Button (matching back_button_not_active.png & Back_button_active.png)
    local bk_btn = make_widget("/Script/UMG.Button", mtree)
    local bk_sb  = make_widget("/Script/UMG.SizeBox", mtree)
    local bk_ov  = make_widget("/Script/UMG.Overlay", mtree)
    local bk_in  = make_widget("/Script/UMG.Image", mtree)
    local bk_ih  = make_widget("/Script/UMG.Image", mtree)
    local bk_tb  = make_widget("/Script/UMG.TextBlock", mtree)

    if bk_btn and bk_sb and bk_ov and bk_in and bk_ih and bk_tb then
        pcall(function()
            -- Exact 360:86 (4.19:1) aspect ratio with zero UButton content padding shift
            bk_sb:SetWidthOverride(MODAL_BACK_W)
            bk_sb:SetHeightOverride(MODAL_BACK_H)
            bk_sb:SetVisibility(VIS_SELF_HIT_TEST_INVISIBLE)
            bk_ov:SetVisibility(VIS_SELF_HIT_TEST_INVISIBLE)

            if tex_back_n then
                bk_in:SetBrushFromTexture(tex_back_n, true)
                bk_in:SetVisibility(VIS_HIT_TEST_INVISIBLE)
            else
                bk_in:SetVisibility(VIS_COLLAPSED)
            end
            local sn = bk_ov:AddChildToOverlay(bk_in)
            if Helpers.is_valid(sn) then
                sn:SetHorizontalAlignment(0)
                sn:SetVerticalAlignment(0)
            end

            if tex_back_h then bk_ih:SetBrushFromTexture(tex_back_h, true) end
            bk_ih:SetVisibility(VIS_COLLAPSED)
            local sh = bk_ov:AddChildToOverlay(bk_ih)
            if Helpers.is_valid(sh) then
                sh:SetHorizontalAlignment(0)
                sh:SetVerticalAlignment(0)
            end

            style_text(bk_tb, 25.0, COL_DARK_TEXT, 0.0)
            bk_tb:SetText(FText(I18N.t("hud_btn_back")))
            local st = bk_ov:AddChildToOverlay(bk_tb)
            if Helpers.is_valid(st) then
                st:SetHorizontalAlignment(2)
                st:SetVerticalAlignment(2)
                st:SetPadding({ Left = 14, Top = 0, Right = 14, Bottom = 5 })
            end

            bk_btn:SetBackgroundColor(COL_TRANSPARENT)
            bk_btn:SetColorAndOpacity(COL_TRANSPARENT)
            bk_btn:SetVisibility(VIS_VISIBLE)
            local s_btn = bk_ov:AddChildToOverlay(bk_btn)
            if Helpers.is_valid(s_btn) then
                s_btn:SetHorizontalAlignment(0)
                s_btn:SetVerticalAlignment(0)
            end

            bk_sb:SetContent(bk_ov)

            local cslot = mcanvas:AddChildToCanvas(bk_sb)
            if Helpers.is_valid(cslot) then
                cslot:SetAnchors({ Minimum = { X = 0.5, Y = 0.5 }, Maximum = { X = 0.5, Y = 0.5 } })
                cslot:SetAlignment({ X = 0.0, Y = 0.5 })
                cslot:SetPosition({ X = MODAL_BACK_X, Y = MODAL_BACK_Y })
                cslot:SetAutoSize(true)
            end
        end)
    end

    local ok_ma = pcall(function() mw:AddToViewport(MODAL_ZORDER) end)
    if not ok_ma then
        pcall(function() bw:RemoveFromParent() end)
        return false, "AddToViewport(" .. tostring(MODAL_ZORDER) .. ") failed for modal"
    end

    btn_root = bw
    btn_clip_canvas = b_clip
    btn_clip_slot = b_clip_slot
    btn_control = b_btn
    btn_sb = b_sb
    btn_slot = b_cslot
    btn_img_normal = b_in
    btn_img_hover = b_ih
    btn_has_normal_tex = (tex_btn_n ~= nil)
    btn_has_hover_tex = (tex_btn_h ~= nil)
    btn_text_block = b_tb
    state.btn_layout_mode = nil

    modal_root = mw
    modal_backdrop_btn = backdrop_btn
    modal_header_tb = hdr_tb
    modal_empty_tb = empty_tb
    modal_desc_native = native_dlg
    modal_desc_cat_tb = desc_cat_tb
    modal_desc_ribbon = desc_ribbon
    modal_desc_title_tb = desc_ttl_tb
    modal_desc_body_tb = desc_bdy_tb
    modal_desc_meta_tb = desc_mta_tb
    back_btn_control = bk_btn
    back_img_normal = bk_in
    back_img_hover = bk_ih
    back_has_normal_tex = (tex_back_n ~= nil)
    back_has_hover_tex = (tex_back_h ~= nil)
    back_text_block = bk_tb
    card_slots = built_slots

    log(string.format("Fam's Hand button (ZOrder=45) & modal frame (ZOrder=%d, nativeDlg=%s) constructed.",
        MODAL_ZORDER, tostring(native_dlg ~= nil)))
    return true
end

local function update_description_panel(idx)
    local info = displayed_cards[idx]
    local is_red = false
    local cat = I18N.t("hud_fam_cards")
    local heading = I18N.t("hud_fam_cards")
    local body = (#displayed_cards == 0) and I18N.t("hud_fam_empty") or I18N.t("hud_fam_hover_hint")
    local meta = ""

    if info then
        is_red = info.is_passive or false
        cat = info.is_passive and I18N.t("hud_fam_category_passive") or I18N.t("hud_fam_category_trick")
        heading = info.full_title
        body = (info.desc ~= "") and info.desc or info.full_title
        meta = info.meta or ""
    end

    if modal_desc_native and Helpers.is_valid(modal_desc_native) then
        local ok_cm, err_cm = pcall(function()
            local fn = modal_desc_native["Change Manual"]
            if fn then
                fn(modal_desc_native, is_red, false, FText(cat), FText(heading), FText(body), FText(meta))
            else
                error("Change Manual function missing")
            end
        end)
        if not ok_cm then
            if not state.native_cm_warned then
                state.native_cm_warned = true
                log("WARN: WB_CommonDialogue_C Change Manual failed (" .. tostring(err_cm) .. "); falling back to direct child properties.")
            end
            pcall(function()
                local set_col = modal_desc_native["Set Text Head Coloder"]
                if set_col then set_col(modal_desc_native, is_red) end
            end)
            pcall(function()
                local t = Helpers.safe_get(modal_desc_native, "Text_Type")
                if Helpers.is_valid(t) then t:SetText(FText(cat)) end
            end)
            pcall(function()
                local h = Helpers.safe_get(modal_desc_native, "Text_Heading")
                if Helpers.is_valid(h) then h:SetText(FText(heading)) end
            end)
            pcall(function()
                local m = modal_desc_native["00_Text_Main"]
                if Helpers.is_valid(m) then m:SetText(FText(body)) end
            end)
        end

        -- Bytecode of WB_CommonDialogue_C:Change Manual ignores IsTwoLine, Desc Sub, WidgetSwitcher_Bottom,
        -- and ApplyMainTextHeight — drive them explicitly so card metadata renders instead of stale defaults.
        pcall(function()
            local am = modal_desc_native.ApplyMainTextHeight
            if am then am(modal_desc_native) end
        end)
        pcall(function()
            local tc = Helpers.safe_get(modal_desc_native, "HorizontalBox_TrickCost")
            if Helpers.is_valid(tc) then tc:SetVisibility(VIS_COLLAPSED) end
        end)
        pcall(function()
            local ws = Helpers.safe_get(modal_desc_native, "WidgetSwitcher_Bottom")
            local nv0 = modal_desc_native["00_Text_NeedValue_00"]
            local nv1 = modal_desc_native["00_Text_NeedValue_01"]
            if meta ~= "" then
                if Helpers.is_valid(ws) then
                    pcall(function() ws:SetActiveWidgetIndex(0) end)
                    ws:SetVisibility(VIS_HIT_TEST_INVISIBLE)
                end
                if Helpers.is_valid(nv0) then
                    nv0:SetText(FText(meta))
                    nv0:SetColorAndOpacity({
                        SpecifiedColor = (info and info.cd_left > 0) and COL_META_TEXT or COL_WHITE,
                        ColorUseRule = 0,
                    })
                    nv0:SetVisibility(VIS_HIT_TEST_INVISIBLE)
                end
                if Helpers.is_valid(nv1) then
                    nv1:SetText(FText(""))
                    nv1:SetVisibility(VIS_COLLAPSED)
                end
            else
                if Helpers.is_valid(ws) then ws:SetVisibility(VIS_COLLAPSED) end
                if Helpers.is_valid(nv0) then nv0:SetText(FText("")) end
                if Helpers.is_valid(nv1) then nv1:SetText(FText("")) end
            end
        end)
        pcall(function()
            modal_desc_native:SetVisibility(VIS_HIT_TEST_INVISIBLE)
        end)
        return
    end

    if modal_desc_cat_tb and Helpers.is_valid(modal_desc_cat_tb) then
        pcall(function() modal_desc_cat_tb:SetText(FText(cat)) end)
    end
    if modal_desc_ribbon and Helpers.is_valid(modal_desc_ribbon) then
        local rcol = COL_RIBBON_TRICK
        if info and info.is_passive then
            rcol = COL_RIBBON_PASS
        elseif info and info.cd_left > 0 then
            rcol = COL_RIBBON_CD
        end
        pcall(function() modal_desc_ribbon:SetBrushColor(rcol) end)
    end
    if modal_desc_title_tb and Helpers.is_valid(modal_desc_title_tb) then
        pcall(function() modal_desc_title_tb:SetText(FText(heading)) end)
    end
    if modal_desc_body_tb and Helpers.is_valid(modal_desc_body_tb) then
        pcall(function() modal_desc_body_tb:SetText(FText(body)) end)
    end
    if modal_desc_meta_tb and Helpers.is_valid(modal_desc_meta_tb) then
        pcall(function() modal_desc_meta_tb:SetText(FText(meta)) end)
    end
end

local function populate_modal_cards()
    displayed_cards = {}
    local n = math.min(MAX_CARD_SLOTS, #FamHand.cards)
    for i = 1, n do
        displayed_cards[i] = extract_card_display(FamHand.cards[i])
    end

    if modal_header_tb and Helpers.is_valid(modal_header_tb) then
        pcall(function() modal_header_tb:SetText(FText(I18N.t("hud_fam_cards"))) end)
    end
    if modal_empty_tb and Helpers.is_valid(modal_empty_tb) then
        pcall(function()
            modal_empty_tb:SetText(FText(I18N.t("hud_fam_empty")))
            modal_empty_tb:SetVisibility((n == 0) and VIS_HIT_TEST_INVISIBLE or VIS_COLLAPSED)
        end)
    end
    if back_text_block and Helpers.is_valid(back_text_block) then
        pcall(function() back_text_block:SetText(FText(I18N.t("hud_btn_back"))) end)
    end

    -- Scale cards generously for 1..4 cards (matching concept 1093px span), tighter for 5 cards inside 1232px frame
    local card_w = (n >= 5) and 216.0 or 256.0
    local card_h = (n >= 5) and 320.0 or 380.0
    local card_pad = (n >= 5) and 7.0 or 10.0

    -- Fan angles centered symmetrically for 1..5 cards (visual art only — no name captions on cards)
    for i = 1, MAX_CARD_SLOTS do
        local slot = card_slots[i]
        if slot and Helpers.is_valid(slot.sb) then
            local info = displayed_cards[i]
            if info then
                local center = (n + 1) * 0.5
                local angle = (i - center) * 2.8
                slot.base_angle = angle
                pcall(function()
                    slot.sb:SetWidthOverride(card_w)
                    slot.sb:SetHeightOverride(card_h)
                    if slot.hslot and Helpers.is_valid(slot.hslot) then
                        slot.hslot:SetPadding({ Left = card_pad, Top = 0, Right = card_pad, Bottom = 0 })
                    end
                    slot.sb:SetVisibility(VIS_SELF_HIT_TEST_INVISIBLE)
                    slot.sb:SetRenderTransformAngle(angle)
                    slot.sb:SetRenderScale({ X = 1.0, Y = 1.0 })
                    slot.sb:SetRenderTranslation({ X = 0.0, Y = math.abs(i - center) * 7.0 })
                end)
                if Helpers.is_valid(slot.img) then
                    if info.icon_tex and Helpers.is_valid(info.icon_tex) then
                        pcall(function()
                            slot.img:SetBrushFromTexture(info.icon_tex, false)
                            slot.img:SetColorAndOpacity((info.cd_left > 0) and COL_CARD_DIM or COL_WHITE)
                            slot.img:SetVisibility(VIS_HIT_TEST_INVISIBLE)
                        end)
                        pcall(function() slot.bg:SetVisibility(VIS_COLLAPSED) end)
                    else
                        pcall(function() slot.img:SetVisibility(VIS_COLLAPSED) end)
                        pcall(function() slot.bg:SetVisibility(VIS_HIT_TEST_INVISIBLE) end)
                    end
                end
                if Helpers.is_valid(slot.cd_tb) then
                    if info.cd_left > 0 then
                        style_text(slot.cd_tb, math.floor(card_h * FAM_CD_DIGIT_HEIGHT_RATIO), COL_WHITE, 0.90, 4, 2.5)
                        pcall(function()
                            slot.cd_tb:SetText(FText(tostring(info.cd_left)))
                            slot.cd_tb:SetVisibility(VIS_HIT_TEST_INVISIBLE)
                        end)
                    else
                        pcall(function() slot.cd_tb:SetVisibility(VIS_COLLAPSED) end)
                    end
                end
            else
                pcall(function() slot.sb:SetVisibility(VIS_COLLAPSED) end)
            end
        end
    end

    state.hovered_card_idx = 0
    state.selected_card_idx = (n > 0) and 1 or 0
    update_description_panel(state.selected_card_idx)
end

local function update_button_visuals()
    if btn_text_block and Helpers.is_valid(btn_text_block) then
        pcall(function() btn_text_block:SetText(FText(I18N.t("hud_btn_fam_hand"))) end)
    end
    local show_hover = (state.btn_hovered and btn_has_hover_tex)
    if btn_img_normal and Helpers.is_valid(btn_img_normal) then
        pcall(function() btn_img_normal:SetVisibility((btn_has_normal_tex and not show_hover) and VIS_HIT_TEST_INVISIBLE or VIS_COLLAPSED) end)
    end
    if btn_img_hover and Helpers.is_valid(btn_img_hover) then
        pcall(function() btn_img_hover:SetVisibility(show_hover and VIS_HIT_TEST_INVISIBLE or VIS_COLLAPSED) end)
    end
end

local function update_back_visuals()
    local show_hover = (state.back_hovered and back_has_hover_tex)
    if back_img_normal and Helpers.is_valid(back_img_normal) then
        pcall(function() back_img_normal:SetVisibility((back_has_normal_tex and not show_hover) and VIS_HIT_TEST_INVISIBLE or VIS_COLLAPSED) end)
    end
    if back_img_hover and Helpers.is_valid(back_img_hover) then
        pcall(function() back_img_hover:SetVisibility(show_hover and VIS_HIT_TEST_INVISIBLE or VIS_COLLAPSED) end)
    end
    if back_text_block and Helpers.is_valid(back_text_block) then
        pcall(function()
            back_text_block:SetColorAndOpacity({
                SpecifiedColor = show_hover and COL_WHITE or COL_DARK_TEXT,
                ColorUseRule = 0,
            })
            back_text_block:SetShadowColorAndOpacity({ R = 0.0, G = 0.0, B = 0.0, A = show_hover and 0.75 or 0.0 })
        end)
    end
end

local function apply_btn_layout_for_phase(force)
    local mode = "full"
    if state.vanilla_phase == 1 then
        mode = "framed" -- SelectTrickCard gothic picture frame (inner right x=1782, vanilla y=482..563)
    elseif state.vanilla_phase == 2 then
        mode = "glass"  -- SelectGlassPlayer (full screen x=1920, vanilla y=574..655)
    end
    if state.btn_layout_mode == mode then return end
    -- Avoid teleporting mid-slide-out; apply cleanly on next slide-in or once hidden
    if not force and not state.btn_visible and state.anim_progress > 0.001 then
        return
    end
    state.btn_layout_mode = mode

    local clip_r = (mode == "framed") and BTN_FRAME_CLIP_R or 0.0
    local w = (mode == "framed") and BTN_FRAME_WIDTH or BTN_FULL_WIDTH
    local py = (mode == "glass") and BTN_POS_Y_GLASS or BTN_POS_Y_HIGH

    if btn_clip_slot and Helpers.is_valid(btn_clip_slot) then
        pcall(function()
            btn_clip_slot:SetOffsets({ Left = 0.0, Top = 0.0, Right = clip_r, Bottom = 0.0 })
        end)
    end
    if btn_sb and Helpers.is_valid(btn_sb) then
        pcall(function() btn_sb:SetWidthOverride(w) end)
    end
    if btn_slot and Helpers.is_valid(btn_slot) then
        pcall(function() btn_slot:SetPosition({ X = BTN_OVERHANG_R, Y = py }) end)
    end
    log(string.format("Button layout mode -> %s (clipRight=%.0f, w=%.0f, posY=%.0f)", mode, clip_r, w, py))
end

local function apply_btn_slide_transform()
    if not btn_root or not Helpers.is_valid(btn_root) then return end
    local p = math.max(0.0, math.min(1.0, state.anim_progress or 0.0))
    if p <= 0.001 then
        pcall(function() btn_root:SetVisibility(VIS_COLLAPSED) end)
        if btn_sb and Helpers.is_valid(btn_sb) then
            pcall(function() btn_sb:SetRenderTranslation({ X = SLIDE_OFFSET_X, Y = 0.0 }) end)
        end
    else
        -- Smoothstep ease-in-out matches vanilla slide-in timing without jumping ahead on frame 1
        local eased = p * p * (3.0 - 2.0 * p)
        local tx = (1.0 - eased) * SLIDE_OFFSET_X
        pcall(function() btn_root:SetVisibility(VIS_SELF_HIT_TEST_INVISIBLE) end)
        if btn_sb and Helpers.is_valid(btn_sb) then
            pcall(function() btn_sb:SetRenderTranslation({ X = tx, Y = 0.0 }) end)
        end
    end
end

-- Per-frame GameThread slide animator (runs ONLY while transitioning; zero idle overhead, zero LoopAsync)
local function ensure_slide_anim(target_vis)
    local want_dir = target_vis and 1 or -1
    local want_prog = target_vis and 1.0 or 0.0
    if math.abs((state.anim_progress or 0.0) - want_prog) <= 0.0005 then
        state.anim_progress = want_prog
        state.anim_active = false
        state.anim_dir = 0
        apply_btn_slide_transform()
        return
    end
    if state.anim_active and state.anim_dir == want_dir then
        return
    end
    state.anim_gen = state.anim_gen + 1
    local my_gen = state.anim_gen
    state.anim_dir = want_dir
    state.anim_start_clock = os.clock()
    state.anim_start_progress = state.anim_progress or 0.0
    state.anim_active = true
    local dur = target_vis and SLIDE_IN_SECONDS or SLIDE_OUT_SECONDS

    local step
    step = function()
        local ok_s, err_s = pcall(function()
            if not state.anim_active or state.anim_gen ~= my_gen then return end
            if not state.in_duel or state.pending_destroy or not btn_root or not Helpers.is_valid(btn_root) then
                state.anim_active = false
                state.anim_dir = 0
                return
            end
            local elapsed = math.max(0.0, os.clock() - state.anim_start_clock)
            local next_p = state.anim_start_progress + want_dir * (elapsed / dur)
            if want_dir == 1 and next_p >= 1.0 then
                state.anim_progress = 1.0
                state.anim_active = false
                state.anim_dir = 0
                apply_btn_slide_transform()
                return
            elseif want_dir == -1 and next_p <= 0.0 then
                state.anim_progress = 0.0
                state.anim_active = false
                state.anim_dir = 0
                apply_btn_slide_transform()
                apply_btn_layout_for_phase(true)
                return
            end
            state.anim_progress = next_p
            apply_btn_slide_transform()
            ExecuteInGameThreadAfterFrames(1, step)
        end)
        if not ok_s then
            state.anim_active = false
            state.anim_dir = 0
            log("ERR: slide animation step failed: " .. tostring(err_s))
        end
    end
    ExecuteInGameThreadAfterFrames(1, step)
end

local function get_sc_sub_cached()
    if cached_sc_sub and Helpers.is_valid(cached_sc_sub) then
        return cached_sc_sub
    end
    cached_sc_sub = Helpers.get_status_check_subsystem()
    return cached_sc_sub
end

local function query_vanilla_status_check()
    local avail_phase = 0
    local hc_avail = false
    local sc_open = false
    local sc_sub = get_sc_sub_cached()
    if sc_sub then
        local ok_p, pval = pcall(function() return sc_sub:GetAvailablePhase() end)
        if ok_p and pval ~= nil then
            avail_phase = tonumber(pval) or 0
        end
        local ok_hc, hcval = pcall(function() return sc_sub:IsHandCheckAvailable() end)
        if ok_hc then
            hc_avail = (hcval == true)
        end
        local ok_o, oval = pcall(function() return sc_sub:IsStatusCheckOpen() end)
        if ok_o then
            sc_open = (oval == true)
        else
            local scr = Helpers.safe_get(sc_sub, "Screen")
            sc_open = Helpers.is_valid(scr)
        end
    end
    if avail_phase ~= state.vanilla_phase or sc_open ~= state.vanilla_status_open or hc_avail ~= state.vanilla_hc_avail then
        log(string.format("Vanilla StatusCheck state: phase %d->%d | hcAvail=%s | open=%s",
            state.vanilla_phase, avail_phase, tostring(hc_avail), tostring(sc_open)))
        state.vanilla_phase = avail_phase
        state.vanilla_hc_avail = hc_avail
        state.vanilla_status_open = sc_open
    end
    return avail_phase, hc_avail, sc_open
end

local function should_button_be_visible()
    if not is_duel_allowed() then return false end
    if not state.btn_phase_allowed then return false end
    if state.modal_open or state.vanilla_status_open then return false end
    if is_pause_menu_open() then return false end
    if Config.FAM_BTN_ONLY_HAND_CHECK then
        return (state.vanilla_phase == 3) or state.vanilla_hc_avail
    end
    return (state.vanilla_phase ~= 0) or state.vanilla_hc_avail
end

function HudFamHand.open_modal(source, opts)
    if not is_duel_allowed() then return false, "not in Hard duel" end
    local ok, err = build_widgets()
    if not ok then return false, err end

    -- Populate atomically before flipping modal_open so a card-read error can never wedge the UI
    local ok_pop, pop_err = pcall(populate_modal_cards)
    if not ok_pop then
        log("ERR: populate_modal_cards failed: " .. tostring(pop_err))
        return false, tostring(pop_err)
    end

    local is_steal = (opts and opts.steal_mode == true) or false
    state.steal_mode = is_steal
    if modal_header_tb and Helpers.is_valid(modal_header_tb) then
        local hdr_txt = is_steal and I18N.t("hud_fam_steal_header") or I18N.t("hud_fam_cards")
        pcall(function() modal_header_tb:SetText(FText(hdr_txt)) end)
    end

    state.modal_open = true
    state.back_hovered = false
    state.prev_back_pressed = true
    state.prev_backdrop_pressed = true -- require fresh click after modal opens
    state.prev_card_pressed = true     -- require fresh click before stealing a card
    state.btn_visible = false
    state.btn_hovered = false
    state.anim_active = false
    state.anim_gen = state.anim_gen + 1
    state.anim_dir = 0
    state.anim_progress = 0.0
    apply_btn_slide_transform()
    update_button_visuals()
    hide_other_ui()
    update_back_visuals()
    if modal_root and Helpers.is_valid(modal_root) then
        pcall(function() modal_root:SetVisibility(VIS_SELF_HIT_TEST_INVISIBLE) end)
    end
    if modal_desc_native and Helpers.is_valid(modal_desc_native) then
        local ok_req = pcall(function()
            local req_in = modal_desc_native["Request In"]
            if req_in then
                req_in(modal_desc_native)
            else
                error("Request In missing")
            end
        end)
        if not ok_req then
            pcall(function() modal_desc_native:SetRenderOpacity(1.0) end)
        end
    end
    log(string.format("Opened Fam's Hand modal [%s] (cards=%d).", tostring(source or "ui"), #displayed_cards))
    return true
end

function HudFamHand.close_modal(source, skip_sc_query)
    if not state.modal_open then return false end
    state.modal_open = false
    state.steal_mode = false
    state.back_hovered = false
    state.hovered_card_idx = 0
    if modal_header_tb and Helpers.is_valid(modal_header_tb) then
        pcall(function() modal_header_tb:SetText(FText(I18N.t("hud_fam_cards"))) end)
    end
    if modal_root and Helpers.is_valid(modal_root) then
        pcall(function() modal_root:SetVisibility(VIS_COLLAPSED) end)
    end
    restore_other_ui()
    if skip_sc_query then
        state.btn_visible = false
        state.anim_active = false
        state.anim_gen = state.anim_gen + 1
        state.anim_dir = 0
        state.anim_progress = 0.0
        apply_btn_slide_transform()
        state.pending_refresh = true
    else
        HudFamHand.refresh()
    end
    log(string.format("Closed Fam's Hand modal [%s].", tostring(source or "ui")))
    return true
end

function HudFamHand.refresh()
    if not is_duel_allowed() then
        if state.modal_open then
            state.modal_open = false
            if modal_root and Helpers.is_valid(modal_root) then
                pcall(function() modal_root:SetVisibility(VIS_COLLAPSED) end)
            end
            restore_other_ui()
        end
        state.btn_visible = false
        state.anim_active = false
        state.anim_gen = state.anim_gen + 1
        state.anim_dir = 0
        state.anim_progress = 0.0
        apply_btn_slide_transform()
        return false, "inactive"
    end

    local ok, err = build_widgets()
    if not ok then return false, err end

    query_vanilla_status_check()
    state.btn_visible = should_button_be_visible()
    apply_btn_layout_for_phase(state.btn_layout_mode == nil)
    update_button_visuals()
    ensure_slide_anim(state.btn_visible)

    if state.modal_open then
        local ok_pop, pop_err = pcall(populate_modal_cards)
        if not ok_pop then
            log("ERR: populate_modal_cards during refresh failed: " .. tostring(pop_err))
        end
        update_back_visuals()
    end
    return true, string.format("btn=%s phase=%d scOpen=%s modal=%s cards=%d anim=%.2f",
        tostring(state.btn_visible), state.vanilla_phase, tostring(state.vanilla_status_open),
        tostring(state.modal_open), #FamHand.cards, state.anim_progress)
end

-- Forward declarations for helpers defined below poll_interactions
local sync_single_player_card_transform
local ensure_player_cd_anim
local apply_dialogue_cooldown_override

local function poll_interactions()
    if state.pending_destroy then
        state.pending_destroy = false
        state.pending_refresh = false
        HudFamHand.destroy()
        return
    end
    if not state.in_duel or not Config.HUD_ENABLED then return end
    if state.pending_refresh then
        state.pending_refresh = false
        HudFamHand.refresh()
    end
    if not btn_root or not Helpers.is_valid(btn_root) then return end
    local now = os.clock()

    -- Keep active player card cooldown digits smoothly glued per-frame & enforce tooltip cooldown override
    if not state.modal_open then
        local has_active_cd = false
        for _, entry in pairs(player_card_cd_widgets) do
            if entry and entry.active then
                has_active_cd = true
                sync_single_player_card_transform(entry)
            end
        end
        if has_active_cd then
            ensure_player_cd_anim()
        else
            state.player_cd_anim_active = false
        end
        if state.vanilla_phase == 1 or state.vanilla_status_open then
            if (now - last_dlg_scan_clock) > 0.35 then
                last_dlg_scan_clock = now
                local my_dlg_name = (modal_desc_native and Helpers.is_valid(modal_desc_native)) and Helpers.safe_name(modal_desc_native) or ""
                pcall(function()
                    local dlgs = FindAllOf("WB_CommonDialogue_C") or {}
                    local next_cache = {}
                    for _, d in ipairs(dlgs) do
                        if Helpers.is_valid(d) then
                            local dn = Helpers.safe_name(d)
                            if dn ~= "" and not dn:find("Default__", 1, true) and dn ~= my_dlg_name then
                                next_cache[#next_cache + 1] = d
                            end
                        end
                    end
                    dialogue_poll_cache = next_cache
                end)
            end
            for _, d in ipairs(dialogue_poll_cache) do
                if Helpers.is_valid(d) then
                    local ok_v, vis = pcall(function() return d:GetVisibility() end)
                    if ok_v and vis ~= VIS_COLLAPSED and vis ~= VIS_HIDDEN then
                        pcall(apply_dialogue_cooldown_override, d, nil)
                    end
                end
            end
        end
    end

    -- Always mirror live vanilla StatusCheckSubsystem trigger & open state
    query_vanilla_status_check()
    local target_vis = should_button_be_visible()
    state.btn_visible = target_vis
    apply_btn_layout_for_phase(state.btn_layout_mode == nil)

    -- Trigger smooth per-frame GameThread slide animation when visibility target diverges from progress
    ensure_slide_anim(target_vis)
    if not target_vis and state.btn_hovered then
        state.btn_hovered = false
        update_button_visuals()
    end

    -- 1. Trigger button hover & click (defer visibility collapse by 1 frame so Slate finishes mouse press)
    if target_vis and state.anim_progress > 0.60 and btn_control and Helpers.is_valid(btn_control) then
        local ok_h, hov = pcall(function() return btn_control:IsHovered() end)
        local is_hov = (ok_h and hov == true)
        if is_hov ~= state.btn_hovered then
            state.btn_hovered = is_hov
            update_button_visuals()
        end
        local ok_p, prs = pcall(function() return btn_control:IsPressed() end)
        local is_prs = (ok_p and prs == true)
        if is_prs and not state.prev_btn_pressed and (now - state.last_click_clock) > 0.25 then
            state.last_click_clock = now
            state.prev_btn_pressed = true
            ExecuteInGameThreadAfterFrames(1, function()
                if state.in_duel and not state.modal_open and not state.vanilla_status_open then
                    HudFamHand.open_modal("button_click")
                end
            end)
            return
        end
        state.prev_btn_pressed = is_prs
    else
        state.prev_btn_pressed = false
    end

    -- 2. Modal interactions (Back button, backdrop click, card hover zoom & description)
    if not state.modal_open then return end

    if back_btn_control and Helpers.is_valid(back_btn_control) then
        local ok_h, hov = pcall(function() return back_btn_control:IsHovered() end)
        local is_hov = (ok_h and hov == true)
        if is_hov ~= state.back_hovered then
            state.back_hovered = is_hov
            update_back_visuals()
        end
        local ok_p, prs = pcall(function() return back_btn_control:IsPressed() end)
        local is_prs = (ok_p and prs == true)
        if is_prs and not state.prev_back_pressed and (now - state.last_click_clock) > 0.25 then
            state.last_click_clock = now
            state.prev_back_pressed = true
            ExecuteInGameThreadAfterFrames(1, function()
                HudFamHand.close_modal("back_button")
            end)
            return
        end
        state.prev_back_pressed = is_prs
    end

    if modal_backdrop_btn and Helpers.is_valid(modal_backdrop_btn) then
        local ok_p, prs = pcall(function() return modal_backdrop_btn:IsPressed() end)
        local is_prs = (ok_p and prs == true)
        if is_prs and not state.prev_backdrop_pressed and (now - state.last_click_clock) > 0.25 then
            state.last_click_clock = now
            state.prev_backdrop_pressed = true
            ExecuteInGameThreadAfterFrames(1, function()
                HudFamHand.close_modal("backdrop_click")
            end)
            return
        end
        state.prev_backdrop_pressed = is_prs
    end

    local new_hov_idx = 0
    local pressed_card_idx = 0
    local n = #displayed_cards
    for i = 1, n do
        local slot = card_slots[i]
        if slot and Helpers.is_valid(slot.btn) then
            local ok_h, hov = pcall(function() return slot.btn:IsHovered() end)
            if ok_h and hov == true and new_hov_idx == 0 then
                new_hov_idx = i
            end
            if state.steal_mode then
                local ok_p, prs = pcall(function() return slot.btn:IsPressed() end)
                if ok_p and prs == true and pressed_card_idx == 0 then
                    pressed_card_idx = i
                end
            end
        end
    end
    if state.steal_mode then
        local any_pressed = (pressed_card_idx > 0)
        if any_pressed and not state.prev_card_pressed and (now - state.last_click_clock) > 0.25 then
            state.last_click_clock = now
            state.prev_card_pressed = true
            local pick_slot = pressed_card_idx
            ExecuteInGameThreadAfterFrames(1, function()
                local ok_st, st_res = pcall(CustomCards.play_adrenaline, pick_slot)
                log(string.format("Adrenaline steal click [slot=%d] -> ok=%s (%s)",
                    pick_slot, tostring(ok_st), tostring(st_res)))
                HudFamHand.close_modal("adrenaline_stolen")
                ExecuteInGameThreadAfterFrames(2, sync_player_card_cd_overlays)
            end)
            return
        end
        state.prev_card_pressed = any_pressed
    else
        state.prev_card_pressed = false
    end
    if new_hov_idx ~= state.hovered_card_idx then
        local old_idx = state.hovered_card_idx
        state.hovered_card_idx = new_hov_idx
        local center = (n + 1) * 0.5
        if old_idx >= 1 and old_idx <= n and card_slots[old_idx] and Helpers.is_valid(card_slots[old_idx].sb) then
            local sl = card_slots[old_idx]
            pcall(function()
                sl.sb:SetRenderScale({ X = 1.0, Y = 1.0 })
                sl.sb:SetRenderTransformAngle(sl.base_angle or 0.0)
                sl.sb:SetRenderTranslation({ X = 0.0, Y = math.abs(old_idx - center) * 7.0 })
            end)
        end
        if new_hov_idx >= 1 and new_hov_idx <= n and card_slots[new_hov_idx] and Helpers.is_valid(card_slots[new_hov_idx].sb) then
            local sl = card_slots[new_hov_idx]
            pcall(function()
                sl.sb:SetRenderScale({ X = 1.08, Y = 1.08 })
                sl.sb:SetRenderTransformAngle(0.0)
                sl.sb:SetRenderTranslation({ X = 0.0, Y = -16.0 })
            end)
            state.selected_card_idx = new_hov_idx
            update_description_panel(new_hov_idx)
            play_card_hover_sound()
        end
    end
end

-- Copy card.Image live RenderTransform onto full-card wrapper Overlay so digit tracks Start/Focus/UnFocus/tilt identically
sync_single_player_card_transform = function(entry)
    if not entry or not entry.wrap or not Helpers.is_valid(entry.wrap) then return end
    local im = entry.img
    if not (im and Helpers.is_valid(im)) and entry.card and Helpers.is_valid(entry.card) then
        im = Helpers.safe_get(entry.card, "Image")
        entry.img = im
    end
    if not (im and Helpers.is_valid(im)) then return end
    pcall(function()
        local rt = im.RenderTransform
        if rt then
            if rt.Translation then
                entry.wrap:SetRenderTranslation({ X = rt.Translation.X or 0.0, Y = rt.Translation.Y or 0.0 })
            end
            if rt.Scale then
                entry.wrap:SetRenderScale({ X = rt.Scale.X or 1.0, Y = rt.Scale.Y or 1.0 })
            end
            if rt.Angle ~= nil then
                entry.wrap:SetRenderTransformAngle(rt.Angle or 0.0)
            end
        end
    end)
end

-- Per-frame GameThread transform sync for active player card CD digits (matches smooth button slide mechanism)
ensure_player_cd_anim = function()
    if state.player_cd_anim_active then return end
    state.player_cd_anim_active = true
    local step
    step = function()
        local ok, keep = pcall(function()
            if not state.player_cd_anim_active or not state.in_duel or state.modal_open or state.pending_destroy then
                return false
            end
            local any_active = false
            for _, entry in pairs(player_card_cd_widgets) do
                if entry and entry.active and entry.wrap and Helpers.is_valid(entry.wrap) then
                    any_active = true
                    sync_single_player_card_transform(entry)
                end
            end
            return any_active
        end)
        if ok and keep then
            ExecuteInGameThreadAfterFrames(1, step)
        else
            state.player_cd_anim_active = false
        end
    end
    ExecuteInGameThreadAfterFrames(1, step)
end

-- Centered bare cooldown digit right under the rose rank strip on ALL live player hand cards (SelectTrickCard + HandCheck)
local function sync_player_card_cd_overlays()
    if not Config.HUD_ENABLED or (Config.HARD_MODE_ONLY and state.is_hard_cached == false) then return end
    pcall(function()
        local cards = FindAllOf("WB_MainGame_SkillCard_C") or {}
        for _, card in ipairs(cards) do
            if Helpers.is_valid(card) then
                local cname = Helpers.safe_name(card)
                if cname ~= "" and not cname:find("Default__", 1, true) then
                    local skill = Helpers.safe_get(card, "SkillData")
                    local sid = Helpers.is_valid(skill) and tonumber(Helpers.safe_get(skill, "SkillItemID")) or nil
                    local unlock = sid and PlayerRules.cooldowns[sid] or nil
                    local cd_left = (unlock and PlayerRules.turn_seq < unlock) and (unlock - PlayerRules.turn_seq) or 0

                    local entry = player_card_cd_widgets[cname]
                    if cd_left > 0 then
                        if not entry or not Helpers.is_valid(entry.wrap) or not Helpers.is_valid(entry.tb) then
                            local ov = Helpers.safe_get(card, "Overlay_13")
                            if Helpers.is_valid(ov) then
                                local wrap = make_widget("/Script/UMG.Overlay", card)
                                local tb = make_widget("/Script/UMG.TextBlock", card)
                                if wrap and tb then
                                    local tslot = nil
                                    pcall(function()
                                        wrap:SetVisibility(VIS_HIT_TEST_INVISIBLE)
                                        wrap:SetRenderTransformPivot({ X = 0.5, Y = 0.5 })
                                        tslot = wrap:AddChildToOverlay(tb)
                                        if Helpers.is_valid(tslot) then
                                            tslot:SetHorizontalAlignment(2) -- HAlign_Center
                                            tslot:SetVerticalAlignment(1)   -- VAlign_Top
                                            tslot:SetPadding({ Left = 0, Top = PLAYER_CD_TOP_PADDING, Right = 0, Bottom = 0 })
                                        end
                                        local wslot = ov:AddChildToOverlay(wrap)
                                        if Helpers.is_valid(wslot) then
                                            wslot:SetHorizontalAlignment(0) -- HAlign_Fill (matches card.Image bounds!)
                                            wslot:SetVerticalAlignment(0)   -- VAlign_Fill
                                        end
                                    end)
                                    entry = { card = card, img = Helpers.safe_get(card, "Image"), wrap = wrap, tb = tb, slot = tslot, active = true }
                                    player_card_cd_widgets[cname] = entry
                                end
                            end
                        end
                        if entry and Helpers.is_valid(entry.wrap) and Helpers.is_valid(entry.tb) then
                            entry.card = card
                            entry.active = true
                            if entry.slot and Helpers.is_valid(entry.slot) then
                                pcall(function()
                                    entry.slot:SetHorizontalAlignment(2) -- HAlign_Center
                                    entry.slot:SetVerticalAlignment(1)   -- VAlign_Top
                                    entry.slot:SetPadding({ Left = 0, Top = PLAYER_CD_TOP_PADDING, Right = 0, Bottom = 0 })
                                end)
                            end
                            style_text(entry.tb, PLAYER_CD_FONT_SIZE, COL_WHITE, 0.90, 3, 2.5)
                            pcall(function()
                                entry.tb:SetText(FText(tostring(cd_left)))
                                entry.tb:SetVisibility(VIS_HIT_TEST_INVISIBLE)
                                entry.wrap:SetVisibility(VIS_HIT_TEST_INVISIBLE)
                            end)
                            sync_single_player_card_transform(entry)
                            ensure_player_cd_anim()
                        end
                    elseif entry and Helpers.is_valid(entry.wrap) then
                        entry.active = false
                        pcall(function() entry.wrap:SetVisibility(VIS_COLLAPSED) end)
                    end
                end
            end
        end
    end)
end

-- Override vanilla "Недоступно" on hovered player card tooltips ONLY when blocked by cooldown
apply_dialogue_cooldown_override = function(dlg, skill_hint)
    if not Config.HUD_ENABLED then return end
    if Config.HARD_MODE_ONLY and not Helpers.is_hard_mode_active() then return end
    if not Helpers.is_valid(dlg) then return end
    local dname = Helpers.safe_name(dlg)
    if dname == "" or dname:find("Default__", 1, true) then return end
    if modal_desc_native and Helpers.is_valid(modal_desc_native) and dname == Helpers.safe_name(modal_desc_native) then
        return
    end

    local skill = (skill_hint and Helpers.is_valid(skill_hint)) and skill_hint or Helpers.safe_get(dlg, "SkillItemData")
    local sid = Helpers.is_valid(skill) and tonumber(Helpers.safe_get(skill, "SkillItemID")) or nil
    local unlock = sid and PlayerRules.cooldowns[sid] or nil
    local cd_left = (unlock and PlayerRules.turn_seq < unlock) and (unlock - PlayerRules.turn_seq) or 0

    local ws = Helpers.safe_get(dlg, "WidgetSwitcher_Bottom")
    local nv0 = nil
    local nv1 = nil
    pcall(function() nv0 = dlg["00_Text_NeedValue_00"] end)
    pcall(function() nv1 = dlg["00_Text_NeedValue_01"] end)

    if cd_left > 0 then
        local txt = I18N.format_available_in(cd_left)
        pcall(function()
            if Helpers.is_valid(ws) then
                ws:SetActiveWidgetIndex(0)
                ws:SetVisibility(VIS_HIT_TEST_INVISIBLE)
            end
            if Helpers.is_valid(nv0) then
                nv0:SetText(FText(txt))
                nv0:SetColorAndOpacity({ SpecifiedColor = COL_META_TEXT, ColorUseRule = 0 })
                nv0:SetVisibility(VIS_HIT_TEST_INVISIBLE)
            end
            if Helpers.is_valid(nv1) then
                nv1:SetText(FText(""))
                nv1:SetVisibility(VIS_COLLAPSED)
            end
        end)
        patched_dialogue_widgets[dname] = true
        if not cd_tooltip_logged_once then
            cd_tooltip_logged_once = true
            log(string.format("Overrode player tooltip cooldown for SkillID=%d -> '%s'", sid, txt))
        end
    elseif patched_dialogue_widgets[dname] then
        -- Restore vanilla layout for non-cooldown cards on the same reused tooltip widget
        patched_dialogue_widgets[dname] = nil
        pcall(function()
            if Helpers.is_valid(nv0) then
                nv0:SetColorAndOpacity({ SpecifiedColor = COL_WHITE, ColorUseRule = 0 })
            end
            if Helpers.is_valid(nv1) then
                nv1:SetVisibility(VIS_HIT_TEST_INVISIBLE)
            end
        end)
    end
end

local function on_dialogue_change_by_skill_post(dlg_param, skill_param)
    local dlg = unwrap_val(dlg_param)
    local skill = unwrap_val(skill_param)
    -- Apply immediately AND re-apply next frame after ExecuteUbergraph_WB_CommonDialogue finishes
    pcall(apply_dialogue_cooldown_override, dlg, skill)
    ExecuteInGameThreadAfterFrames(1, function()
        pcall(apply_dialogue_cooldown_override, dlg, skill)
    end)
end

local function set_phase(in_duel, btn_allowed)
    state.in_duel = in_duel
    state.btn_phase_allowed = btn_allowed and true or false
    if not in_duel then
        -- Defer teardown out of K2_ActivateAbility / ClientRestart pre-hook to next GameThread tick
        state.pending_refresh = false
        state.pending_destroy = true
    else
        state.pending_destroy = false
        if not btn_allowed and state.modal_open then
            HudFamHand.close_modal("phase_changed", true)
        else
            state.pending_refresh = true
        end
    end
end

local function try_hook(key, fn_path, pre_cb, post_cb)
    if hooked[key] then return true end
    local fn_obj = nil
    pcall(function() fn_obj = StaticFindObject(fn_path) end)
    if not Helpers.is_valid(fn_obj) then return false end
    local ok, err = pcall(function()
        if post_cb then
            RegisterHook(fn_path, pre_cb or function() end, post_cb)
        else
            RegisterHook(fn_path, pre_cb)
        end
    end)
    if ok then
        hooked[key] = true
        log("HOOK attached: " .. key)
        return true
    end
    log("HOOK failed (" .. key .. "): " .. tostring(err))
    return false
end

function HudFamHand.try_attach_bp_hooks()
    local all_done = true
    for _, t in ipairs(bp_hook_targets) do
        if not hooked[t.key] then
            if not try_hook(t.key, t.path, t.pre, t.post) then
                all_done = false
            end
        end
    end
    all_bp_hooked = all_done
    return all_done
end

function HudFamHand.get_status_lines()
    return {
        string.format("  FamHandUI: InDuel=%s | BtnAllowed=%s | VanillaPhase=%d | VanillaOpen=%s | BtnVis=%s | Anim=%.2f | ModalOpen=%s | Cards=%d",
            tostring(state.in_duel), tostring(state.btn_phase_allowed),
            state.vanilla_phase, tostring(state.vanilla_status_open),
            tostring(state.btn_visible), state.anim_progress, tostring(state.modal_open), #FamHand.cards),
    }
end

function HudFamHand.init()
    if initialized then return end
    initialized = true

    UIHooks.subscribe("fam_hand_updated", function()
        if state.modal_open then
            state.pending_refresh = true
        end
    end)

    -- Hide our button while vanilla StatusCheck / HandCheck is open (avoid re-entrant query inside post-hook)
    -- Also sync player card CD digits onto freshly spawned WB_MainGame_SkillCard_C inside HandCheck modal!
    UIHooks.subscribe("fam_hand_opened", function(payload)
        local reason = (payload and payload.reason) and string.lower(tostring(payload.reason)) or ""
        if reason:find("status", 1, true) or reason:find("hand_check", 1, true) or reason:find("handcheck", 1, true) then
            state.vanilla_status_open = true
            if state.modal_open then
                HudFamHand.close_modal("vanilla_status_check", true)
            end
            ExecuteInGameThreadAfterFrames(1, sync_player_card_cd_overlays)
            ExecuteInGameThreadWithDelay(150, sync_player_card_cd_overlays)
            ExecuteInGameThreadWithDelay(350, sync_player_card_cd_overlays)
        end
    end)
    UIHooks.subscribe("fam_hand_closed", function()
        state.vanilla_status_open = false
    end)

    -- Keep player hand cooldown digits in sync with PlayerRules
    for _, ev in ipairs({ "player_cooldown_set", "player_trick_canceled", "player_card_sealed", "player_card_unsealed" }) do
        UIHooks.subscribe(ev, function()
            ExecuteInGameThreadAfterFrames(1, sync_player_card_cd_overlays)
        end)
    end

    -- Adrenaline (ID=301): open Fam's Cards modal in steal mode, or waste cleanly if empty
    UIHooks.subscribe("player_adrenaline_played", function()
        ExecuteInGameThreadAfterFrames(2, function()
            if #FamHand.cards == 0 then
                log(I18N.t("hud_adrenaline_wasted"))
                pcall(CustomCards.play_adrenaline)
                return
            end
            HudFamHand.open_modal("adrenaline_steal", { steal_mode = true })
        end)
    end)

    bp_hook_targets = {
        {
            key = "FAMUI_SuggestChangeRules",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SuggestChangeRules.GA_MainGameState_SuggestChangeRules_C:K2_ActivateAbility",
            pre = function() set_phase(true, true) end,
        },
        {
            key = "FAMUI_PlayDrinkToBoard",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_PlayDrinkToBoard.GA_MainGameState_PlayDrinkToBoard_C:K2_ActivateAbility",
            pre = function() set_phase(true, true) end,
        },
        {
            key = "FAMUI_SelectTrickCard",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectTrickCard.GA_MainGameState_SelectTrickCard_C:K2_ActivateAbility",
            pre = function()
                set_phase(true, true)
                ExecuteInGameThreadWithDelay(150, sync_player_card_cd_overlays)
            end,
        },
        {
            key = "FAMUI_SelectTrickCard_SetupUI",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectTrickCard.GA_MainGameState_SelectTrickCard_C:Setup Card UI",
            pre = function()
                ExecuteInGameThreadAfterFrames(1, sync_player_card_cd_overlays)
                ExecuteInGameThreadWithDelay(150, sync_player_card_cd_overlays)
            end,
        },
        {
            key = "FAMUI_SelectTrickCard_RestartV2",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectTrickCard.GA_MainGameState_SelectTrickCard_C:Restart V2",
            pre = function()
                ExecuteInGameThreadAfterFrames(1, sync_player_card_cd_overlays)
            end,
        },
        {
            key = "FAMUI_Dialogue_ChangeBySkill",
            path = "/Game/Bacchus/Art/UI/Common/WB_CommonDialogue.WB_CommonDialogue_C:Change By SkillItem",
            pre = function(dlg_param, skill_param)
                pcall(on_dialogue_change_by_skill_post, dlg_param, skill_param)
            end,
        },
        {
            key = "FAMUI_SelectGlassPlayer",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectGlassPlayer.GA_MainGameState_SelectGlassPlayer_C:K2_ActivateAbility",
            pre = function() set_phase(true, true) end,
        },
        {
            key = "FAMUI_Cheer",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_Cheer.GA_MainGameState_Cheer_C:K2_ActivateAbilityFromEvent",
            pre = function() set_phase(true, false) end,
        },
        {
            key = "FAMUI_DrawCard",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_DrawCard.GA_MainGameState_DrawCard_C:K2_ActivateAbility",
            pre = function() set_phase(true, false) end,
        },
        {
            key = "FAMUI_BustBartender",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_BustBartender.GA_MainGameState_BustBartender_C:K2_ActivateAbility",
            pre = function() set_phase(false, false) end,
        },
        {
            key = "FAMUI_BustPlayer",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_BustPlayer.GA_MainGameState_BustPlayer_C:K2_ActivateAbility",
            pre = function() set_phase(false, false) end,
        },
        {
            key = "FAMUI_BustBoth",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_BustBoth.GA_MainGameState_BustBoth_C:K2_ActivateAbility",
            pre = function() set_phase(false, false) end,
        },
        {
            key = "FAMUI_GameOver",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_GameOver.GA_MainGameState_GameOver_C:K2_ActivateAbility",
            pre = function() set_phase(false, false) end,
        },
        {
            key = "FAMUI_OnEndMainGame",
            path = "/Game/Bacchus/Gameplay/MainGame/BP_MainGameDirector.BP_MainGameDirector_C:OnEndMainGame",
            pre = function() set_phase(false, false) end,
        },
    }

    HudFamHand.try_attach_bp_hooks()
    pcall(function()
        RegisterHook("/Script/Engine.PlayerController:ClientRestart", function()
            clear_runtime_caches(true)
            set_phase(false, false)
            ExecuteInGameThreadWithDelay(500, function()
                HudFamHand.try_attach_bp_hooks()
            end)
        end)
    end)

    local retry_handle = nil
    retry_handle = LoopInGameThreadWithDelay(1500, function()
        if all_bp_hooked then
            if retry_handle then pcall(CancelDelayedAction, retry_handle) end
            return true
        end
        HudFamHand.try_attach_bp_hooks()
        return false
    end)

    -- Pure GameThread interaction & StatusCheck slide-sync poller (20 Hz, NO LoopAsync / NO m_async_lua!)
    -- Runs strictly inside engine_tick_hook holding m_game_thread_execution_mutex, eliminating RE-UE4SS #1493/#1180.
    LoopInGameThreadWithDelay(50, function()
        local ok, err = pcall(poll_interactions)
        if not ok then
            log("ERR: poll_interactions failed: " .. tostring(err))
        end
        return false
    end)

    -- Hot-reload recovery if already mid-duel
    ExecuteInGameThreadAfterFrames(1, function()
        local sub = Helpers.get_main_game_subsystem()
        local director = sub and Helpers.safe_get(sub, "MainGameDirector")
        if Helpers.is_valid(director) then
            set_phase(true, true)
        end
    end)

    log("Stage 3 Phase 2 HudFamHand initialized (trigger button + Fam's Cards modal frame).")
end

return HudFamHand
