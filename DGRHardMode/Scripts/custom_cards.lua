-- DGR-HardMode Step 2C: New player cards skeleton (Bad Buzz analog & Adrenaline) + Fam hand inspection
-- Console-first skeleton per v1.0 design decisions; deck/hand acquisition binding deferred.
-- Hooks UBCS_StatusCheckSubsystem (OpenStatusCheck / OpenHandCheck / CloseStatusCheck)
-- to display Fam's hand in console and emit UIHooks events for future Stage 3 UMG overlay.
-- Rule: All technical output is strictly EN.
local Config = require("config")
local Helpers = require("helpers")
local UIHooks = require("ui_hooks")
local FamHand = require("fam_hand")
local PlayerRules = require("player_rules")

local CustomCards = {}

local logger_fn = nil
local hooked = {}
local initialized = false
local last_open_time = -1.0
local last_status_open = false
local cached_sc_sub = nil
local cached_prog_sub = nil

-- Runtime-injected custom player cards (v1.1.0: Adrenaline ID=301 + Liver Shot ID=302 + lazy vanilla card back)
local adrenaline_asset = nil
local adrenaline_tex = nil
local adrenaline_back_tex = nil
local adrenaline_registered_prog_key = nil
local adrenaline_registered_once = false
local early_return_miss_logged = false
local adrenaline_noop_effects = {}
local adrenaline_diag_logged = false
local adrenaline_last_unlocked = nil
local adrenaline_assets_dir = nil

local liver_shot_asset = nil
local liver_shot_tex = nil
local liver_shot_rank_texs = {}
local liver_shot_registered_prog_key = nil
local liver_shot_noop_effects = {}
local liver_shot_diag_logged = false
local liver_shot_last_unlocked = nil

local std_frame_tex = nil
local std_heading_tex = nil
local cached_font_obj = nil
local cached_font_typeface = nil

local soul_dareka03_patched_lang = nil
local SOUL_DAREKA03_PATH = "/Game/Bacchus/Gameplay/MainGame/Soul/DA_Soul_Unique_Dareka03.DA_Soul_Unique_Dareka03"
local soul_gluttony04_patched_lang = nil
local SOUL_GLUTTONY04_PATH = "/Game/Bacchus/Gameplay/MainGame/Soul/DA_Soul_Unique_Gluttony04.DA_Soul_Unique_Gluttony04"
local patched_tricklists = {} -- [tl_fullname] = { tl=w, cards={...}, frame_ui={...} }
local tricklist_diag_logged = {}
local tricklist_attempts = {} -- [tl_fullname] = { count=n, next_time=t, gave_up=bool }
local tricklist_scan_tick = 0
local tricklist_click_handle = nil
local MAX_TRICKLIST_ATTEMPTS = 3
local TRICKLIST_RETRY_DELAY_SEC = 1.5
local MAX_BACK_TEX_RETRIES = 2
local adrenaline_pool_mode = nil -- nil | "native_array" | "draw_hook"
local adrenaline_pool_attempted = false
local in_draw_card_state = false
local draw_card_started_at = -1.0
local draw_card_random_calls = 0
local draw_pool_skip_logged = false
local pending_special_restores = {} -- [drink_key] = { drink=obj, orig=asset }

-- Reusable registry for custom cards participating in the standard turn-end draw pool
-- (hooked into UBCS_DrinkDataAsset:GetAdditionalSkillRandom for 100% native WB DrawCard animation).
CustomCards.standard_draw_pool = {}
-- Reusable registry for custom cards that randomly replace a drink's AdditionalSpecialSkill (e.g. Doping -> Liver Shot).
CustomCards.special_draw_replacements = {}

-- Forward declaration so helpers above can call log() safely
local function log(msg)
    local s = "[CUSTOM-CARD] " .. tostring(msg)
    Helpers.log(s)
    if logger_fn then
        pcall(logger_fn, s)
    end
end

local function get_assets_dir()
    if adrenaline_assets_dir then return adrenaline_assets_dir end
    local info = debug.getinfo(1, "S")
    local src = info and info.source or ""
    src = src:gsub("^@", ""):gsub("\\", "/")
    local mod_root = src:match("^(.*)/Scripts/[^/]+$")
    if mod_root and mod_root ~= "" then
        adrenaline_assets_dir = mod_root .. "/assets"
    else
        adrenaline_assets_dir = Config.ASSETS_DIR
    end
    return adrenaline_assets_dir
end

local function file_exists(path)
    local f = io.open(path, "rb")
    if f then f:close(); return true end
    return false
end

local function object_key(obj)
    if not Helpers.is_valid(obj) then return nil end
    local ok_addr, addr = pcall(function() return obj:GetAddress() end)
    if ok_addr and addr ~= nil and addr ~= 0 then
        return "addr:" .. tostring(addr)
    end
    local nm = Helpers.safe_name(obj)
    if nm and nm ~= "Invalid" and nm ~= "Unknown" then
        return "name:" .. nm
    end
    return nil
end

local function resolve_card_back_texture(tl, ctx)
    -- Prefer the game's own TrickList CardBackTexture soft reference first (zero disk import / GC churn).
    -- Each resolution strategy is isolated in its own pcall so a wrapper error cannot skip LoadAsset_Blocking.
    if Helpers.is_valid(tl) then
        local ok_cbt, cbt = pcall(function() return tl.CardBackTexture end)
        if ok_cbt and cbt ~= nil then
            local tl_back = nil
            local ok_get, bt_get = pcall(function()
                if cbt.Get then return cbt:Get() end
                return nil
            end)
            if ok_get and Helpers.is_valid(bt_get) then
                tl_back = bt_get
            end
            if not tl_back then
                local ok_ls, bt_ls = pcall(function()
                    if cbt.LoadSynchronous then return cbt:LoadSynchronous() end
                    return nil
                end)
                if ok_ls and Helpers.is_valid(bt_ls) then
                    tl_back = bt_ls
                end
            end
            if not tl_back then
                local ok_lab, bt_lab = pcall(function()
                    local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
                    if Helpers.is_valid(ksl) and ksl.LoadAsset_Blocking then
                        return ksl:LoadAsset_Blocking(cbt)
                    end
                    return nil
                end)
                if ok_lab and Helpers.is_valid(bt_lab) then
                    tl_back = bt_lab
                end
            end
            if Helpers.is_valid(tl_back) then
                return tl_back, "tl.CardBackTexture"
            end
        end
    end

    -- Fallback: lazy-load local card_back.png ONLY when a locked TrickList actually opens
    if adrenaline_back_tex and Helpers.is_valid(adrenaline_back_tex) then
        return adrenaline_back_tex, "cached_png"
    end
    local back_path = get_assets_dir() .. "/card_back.png"
    if not file_exists(back_path) then
        return nil, "missing_png"
    end
    local world_ctx = Helpers.is_valid(ctx) and ctx or (Helpers.is_valid(tl) and tl or Helpers.get_progress_subsystem())
    if not Helpers.is_valid(world_ctx) then
        return nil, "no_ctx"
    end
    local rlib = nil
    pcall(function() rlib = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary") end)
    if not Helpers.is_valid(rlib) then
        return nil, "no_rlib"
    end
    local ok_bt, btex = pcall(function() return rlib:ImportFileAsTexture2D(world_ctx, back_path) end)
    if ok_bt and Helpers.is_valid(btex) then
        adrenaline_back_tex = btex
        log("Lazy-loaded fallback card_back.png for locked TrickList card.")
        return adrenaline_back_tex, "lazy_png"
    end
    log("WARN: ImportFileAsTexture2D failed for card_back.png: " .. tostring(btex))
    return nil, "import_failed"
end

local function tarray_contains_skill_id(arr, target_id)
    local list = Helpers.array_to_table(arr)
    for _, item in ipairs(list) do
        if Helpers.is_valid(item) then
            local sid = tonumber(Helpers.safe_get(item, "SkillItemID"))
            if sid == target_id then return true end
        end
    end
    return false
end

function CustomCards.get_adrenaline_asset()
    if adrenaline_asset and Helpers.is_valid(adrenaline_asset) then
        return adrenaline_asset
    end
    return nil
end

-- Unlock condition: ALL standard trick cards (Check=1, Double-Fist=2, Cool Off=3) must be at MAX rank.
local STANDARD_UNLOCK_IDS = { 1, 2, 3 }

function CustomCards.is_adrenaline_unlocked(prog)
    prog = prog or Helpers.get_progress_subsystem()
    if not prog then return false, "no_prog" end
    local lib = nil
    pcall(function() lib = StaticFindObject("/Script/Bacchus.Default__BCS_SkillDataFunctionLibrary") end)
    local max_r = lib and tonumber(Helpers.safe_get(lib, function(o) return o:GetMaxSkillRank() end))
    local req_max = (max_r and max_r > 0) and max_r or 3
    local parts = {}
    local all_max = true
    for _, sid in ipairs(STANDARD_UNLOCK_IDS) do
        local r = tonumber(Helpers.safe_get(prog, function(o) return o:GetSkillRank(sid) end)) or 0
        parts[#parts + 1] = string.format("%d=%d", sid, r)
        if r < req_max then
            all_max = false
        end
    end
    return all_max, string.format("%s (need>=%d)", table.concat(parts, ","), req_max)
end

function CustomCards.get_adrenaline_texture()
    if adrenaline_tex and Helpers.is_valid(adrenaline_tex) then
        return adrenaline_tex
    end
    return nil
end

function CustomCards.get_adrenaline_rank_texts()
    local I18N = require("i18n")
    return {
        I18N.t("card_adrenaline_desc_lv1"),
        I18N.t("card_adrenaline_desc_lv2"),
        I18N.t("card_adrenaline_desc_lv3"),
        I18N.t("card_adrenaline_desc_lv4"),
    }
end

function CustomCards.get_liver_shot_asset()
    if liver_shot_asset and Helpers.is_valid(liver_shot_asset) then
        return liver_shot_asset
    end
    return nil
end

function CustomCards.get_liver_shot_texture()
    if liver_shot_tex and Helpers.is_valid(liver_shot_tex) then
        return liver_shot_tex
    end
    return nil
end

function CustomCards.get_liver_shot_rank_texts()
    local I18N = require("i18n")
    return {
        I18N.t("card_liver_shot_desc_lv1"),
        I18N.t("card_liver_shot_desc_lv2"),
        I18N.t("card_liver_shot_desc_lv3"),
        I18N.t("card_liver_shot_desc_lv4"),
    }
end

-- Unlock condition for Liver Shot (ID=302): Doping (ID=7) must be at MAX rank (>= 3 per DA_Soul_Unique_Gluttony04.RankUpTo=3).
function CustomCards.is_liver_shot_unlocked(prog)
    prog = prog or Helpers.get_progress_subsystem()
    if not prog then return false, "no_prog" end
    local doping_id = Config.SKILL_IDS.DOPING or 7
    local lib = nil
    pcall(function() lib = StaticFindObject("/Script/Bacchus.Default__BCS_SkillDataFunctionLibrary") end)
    local max_r = lib and tonumber(Helpers.safe_get(lib, function(o) return o:GetMaxSkillRank() end))
    local req_max = (max_r and max_r > 0) and max_r or 3
    local r = tonumber(Helpers.safe_get(prog, function(o) return o:GetSkillRank(doping_id) end)) or 0
    return (r >= req_max), string.format("%d=%d (need>=%d)", doping_id, r, req_max)
end

local function try_add_to_unlocked_pool(prog, inst, sid)
    local arr = Helpers.safe_get(prog, "UnlockedSkillItems")
    if tarray_contains_skill_id(arr, sid) then
        adrenaline_pool_mode = "native_array"
        return true, "already_in_pool", nil
    end
    if not arr then
        return false, "no_array", "UnlockedSkillItems is nil"
    end

    -- Attempt A1: standard RE-UE4SS TArray:Add()
    local ok1, err1 = pcall(function() arr:Add(inst) end)
    if ok1 and tarray_contains_skill_id(Helpers.safe_get(prog, "UnlockedSkillItems"), sid) then
        adrenaline_pool_mode = "native_array"
        return true, "tarray_add", nil
    end

    -- Attempt A2: write at index GetArrayNum() + 1 (in case :Add throws on UE 5.8 TArray<UObject*>)
    local ok2, err2 = pcall(function()
        local n = arr:GetArrayNum()
        arr[n + 1] = inst
    end)
    if ok2 and tarray_contains_skill_id(Helpers.safe_get(prog, "UnlockedSkillItems"), sid) then
        adrenaline_pool_mode = "native_array"
        return true, "tarray_index_append", nil
    end

    -- Fallback to native GetAdditionalSkillRandom standard-draw pool hook
    adrenaline_pool_mode = "draw_hook"
    local err_detail = string.format("Add(%s: %s) | Index(%s: %s)",
        tostring(ok1), tostring(err1), tostring(ok2), tostring(err2))
    return false, "draw_hook", err_detail
end

function CustomCards.ensure_adrenaline_registered(reason)
    if not Config.ADRENALINE_ENABLED then return false, "ADRENALINE_ENABLED=false" end
    local prog = Helpers.get_progress_subsystem()
    if not prog then return false, "PlayerProgressSubsystem unavailable" end

    local sid = Config.SKILL_IDS.ADRENALINE
    local unlocked_ok, unlock_info = CustomCards.is_adrenaline_unlocked(prog)

    local asset_ok = (adrenaline_asset ~= nil and Helpers.is_valid(adrenaline_asset))
    local prog_key = object_key(prog)
    local same_prog = (adrenaline_registered_prog_key ~= nil and prog_key ~= nil and adrenaline_registered_prog_key == prog_key)
    local tex_ok = (adrenaline_tex ~= nil and Helpers.is_valid(adrenaline_tex))
    local back_ok = (adrenaline_back_tex ~= nil and Helpers.is_valid(adrenaline_back_tex))

    if asset_ok and same_prog and tex_ok then
        local in_unlocked = tarray_contains_skill_id(Helpers.safe_get(prog, "UnlockedSkillItems"), sid)
        if unlocked_ok and not in_unlocked then
            if adrenaline_pool_mode == "draw_hook" and adrenaline_pool_attempted then
                return true, "draw_hook_active"
            end
            adrenaline_pool_attempted = true
            local ok_re, how_re, err_re = try_add_to_unlocked_pool(prog, adrenaline_asset, sid)
            pcall(function() prog.SkillItemCache:Add(sid, adrenaline_asset) end)
            FamHand.register_custom_asset(sid, adrenaline_asset)
            adrenaline_last_unlocked = true
            if ok_re then
                log(string.format("Adrenaline (ID=%d) UNLOCKED into standard pool via %s! [%s] (%s)",
                    sid, how_re, tostring(reason or "sync"), unlock_info))
            else
                log(string.format(
                    "Adrenaline (ID=%d) UnlockedSkillItems insert unavailable (%s) -> using standard_draw_pool hook [%s] (%s)",
                    sid, tostring(err_re), tostring(reason or "sync"), unlock_info))
            end
            return ok_re, how_re
        elseif unlocked_ok ~= adrenaline_last_unlocked then
            adrenaline_last_unlocked = unlocked_ok
            log(string.format("Adrenaline (ID=%d) unlock state -> %s (%s)", sid, tostring(unlocked_ok), unlock_info))
        end
        return true, unlocked_ok and "already_unlocked" or "locked_cached"
    end

    if adrenaline_registered_once and not early_return_miss_logged then
        early_return_miss_logged = true
        log(string.format(
            "Adrenaline early-return missed [%s]: valid(asset)=%s same_prog=%s (cur=%s reg=%s) valid(tex)=%s valid(back_tex)=%s",
            tostring(reason or "sync"), tostring(asset_ok), tostring(same_prog),
            tostring(prog_key), tostring(adrenaline_registered_prog_key),
            tostring(tex_ok), tostring(back_ok)
        ))
    end

    -- 1. Load normalized 452x800 card texture (exact vanilla bbox 9,9..444,792)
    --    Note: card_back.png is lazy-loaded only when a locked TrickList opens without CardBackTexture.
    if not tex_ok then
        local icon_path = get_assets_dir() .. "/" .. (Config.ADRENALINE_ICON_FILE or "adrenaline_card_lv4.png")
        if not file_exists(icon_path) then
            log("ERR: Missing Adrenaline texture: " .. icon_path)
            return false, "missing texture"
        end
        local rlib = nil
        pcall(function() rlib = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary") end)
        if not Helpers.is_valid(rlib) then
            return false, "KismetRenderingLibrary unavailable"
        end
        local ok_t, tex_obj = pcall(function() return rlib:ImportFileAsTexture2D(prog, icon_path) end)
        if not ok_t or not Helpers.is_valid(tex_obj) then
            log("ERR: ImportFileAsTexture2D failed for Adrenaline: " .. tostring(tex_obj))
            return false, "texture import failed"
        end
        adrenaline_tex = tex_obj
    end

    -- 2. Clone standard template card (Check, ID=1, bIsSpecial=false) via native UE5 MakeSkillItemInstance
    local check_asset = FamHand.get_skill_asset(Config.SKILL_IDS.CHECK)
    if not Helpers.is_valid(check_asset) then
        return false, "template DA_SkillItemV2_0001 not loaded yet"
    end

    local ok_inst, inst = pcall(function() return prog:MakeSkillItemInstance(check_asset, prog) end)
    if not ok_inst or not Helpers.is_valid(inst) then
        log("ERR: MakeSkillItemInstance(Check) failed: " .. tostring(inst))
        return false, "MakeSkillItemInstance failed"
    end

    -- 3. Configure metadata for standard card pool
    local I18N = require("i18n")
    local cname = I18N.t("card_adrenaline_name") or "Adrenaline"
    local rank_descs = {
        I18N.t("card_adrenaline_desc_lv1") or "???",
        I18N.t("card_adrenaline_desc_lv2") or "???",
        I18N.t("card_adrenaline_desc_lv3") or "???",
        I18N.t("card_adrenaline_desc_lv4") or "Steal a chosen card from Femme's hand.",
    }

    local req_base = Config.ADRENALINE_REQUIRED_ALCOHOL or 38
    local req_ranks = Config.FALLBACK_RANK_REQ[sid] or { 38, 38, 38, 38 }
    local draw_rate = Helpers.safe_get(check_asset, "RandomDrawRate")
    local draw_decay = Helpers.safe_get(check_asset, "HandCountDrawDecay")

    pcall(function()
        inst.SkillItemID = sid
        inst.bIsEnabled = true
        inst.bIsSpecial = false -- standard card pool
        inst.bCanSelect = true
        inst.bRequiresUnopenedGlass = false
        inst.bAutoRemove = false
        inst.bNoFadeOnMovieFinish = true
        inst.ItemName = FText(cname)
        inst.Icon = adrenaline_tex
        inst.RequiredAlcohol = req_base
        inst.bRequiredAlcoholIsPercentage = false
        inst.RankRequiredAlcoholMode = 0 -- EBCS_RankRequiredAlcoholMode::Fixed
        if draw_rate ~= nil then inst.RandomDrawRate = draw_rate end
        if draw_decay ~= nil then inst.HandCountDrawDecay = draw_decay end
    end)

    -- Clear inherited DescriptionImage from Check (DA_SkillItemV2_0001) so ApplyTrickDescriptionImage won't show Check art
    local function probe_desc_img()
        local parts = {}
        local ok_di, di = pcall(function() return inst.DescriptionImage end)
        if not ok_di then return "read_err:" .. tostring(di) end
        if di == nil then return "nil" end
        local ok_ap, ap = pcall(function()
            if di.GetAssetPathName then return di:GetAssetPathName() end
            return nil
        end)
        if ok_ap and ap ~= nil then parts[#parts + 1] = "path=" .. Helpers.safe_str(ap) end
        local ok_dg, dg = pcall(function()
            if di.Get then return di:Get() end
            return nil
        end)
        if ok_dg then parts[#parts + 1] = "loaded=" .. tostring(Helpers.is_valid(dg)) end
        if #parts == 0 then parts[#parts + 1] = "type=" .. type(di) end
        return table.concat(parts, ",")
    end
    local desc_img_state = "untouched"
    local ok_di_ksl, err_di_ksl = pcall(function()
        local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
        if Helpers.is_valid(ksl) and ksl.MakeSoftObjectPath and ksl.Conv_SoftObjPathToSoftObjRef then
            local empty_path = ksl:MakeSoftObjectPath("")
            local empty_ref = ksl:Conv_SoftObjPathToSoftObjRef(empty_path)
            if empty_ref == nil then error("Conv_SoftObjPathToSoftObjRef returned nil") end
            inst.DescriptionImage = empty_ref
            desc_img_state = "cleared_ksl(" .. probe_desc_img() .. ")"
        else
            error("KSL soft path converters unavailable")
        end
    end)
    if not ok_di_ksl then
        local ok_di_nil, err_di_nil = pcall(function()
            inst.DescriptionImage = nil
            desc_img_state = "cleared_nil(" .. probe_desc_img() .. ")"
        end)
        if not ok_di_nil then
            desc_img_state = "err(ksl=" .. tostring(err_di_ksl) .. ";nil=" .. tostring(err_di_nil) .. ")"
            log("WARN: Failed to clear inst.DescriptionImage: " .. desc_img_state)
        end
    end

    local rra_diag = "n/a"
    pcall(function()
        local rra = inst.RankRequiredAlcohol
        if rra and rra.GetArrayNum and rra:GetArrayNum() >= 4 then
            for i = 1, 4 do
                rra[i] = req_ranks[i]
            end
            local rb = {}
            for i = 1, 4 do
                rb[#rb + 1] = tostring(rra[i])
            end
            rra_diag = table.concat(rb, ",")
        end
    end)

    -- 4. Patch SkillDataMap & RankDataMap in-place (neutralize Check's glass-opening SkillEffects!)
    local noop_cls = nil
    pcall(function() noop_cls = StaticFindObject("/Script/Bacchus.BCS_SkillEffect_ActivateDirectorAbility") end)
    adrenaline_noop_effects = {}

    local sdm_seen = 0
    local rdm_seen = 0
    local descs_patched = 0
    local effects_cleared = 0
    local ranks_patched = 0
    local icons_patched = 0
    local log_rdm_diag = (not adrenaline_diag_logged)
    local function unwrap_ref(v)
        if type(v) == "userdata" then
            local ok, inner = pcall(function() return v:get() end)
            if ok and inner ~= nil then return inner end
        end
        return v
    end

    local ok_sdm, err_sdm = pcall(function()
        local sdm = inst.SkillDataMap
        if not (sdm and sdm.ForEach) then
            log("WARN: inst.SkillDataMap missing or no ForEach (type=" .. type(sdm) .. ")")
            return
        end
        sdm:ForEach(function(sk_ref, sd_ref)
            sdm_seen = sdm_seen + 1
            local sk_val = unwrap_ref(sk_ref)
            local sd = unwrap_ref(sd_ref)
            if not sd then
                if log_rdm_diag then
                    log(string.format("WARN: SkillDataMap[%d] unwrapped sd is nil (sk_type=%s sd_ref_type=%s)",
                        sdm_seen, type(sk_ref), type(sd_ref)))
                end
                return
            end
            pcall(function() sd.SkillName = FText(cname) end)
            pcall(function() sd.bForceMoveToSelectGlass = false end)
            pcall(function() sd.SkillVideo = nil end)
            pcall(function() sd.SkillScript = nil end)
            pcall(function() sd.ReactionScript = nil end)
            pcall(function() sd.AfterCheerScript = nil end)
            pcall(function()
                local icons = sd.Icons
                if icons and icons.GetArrayNum then
                    local ic_n = icons:GetArrayNum()
                    if ic_n > 0 then
                        for i = 1, ic_n do
                            icons[i] = adrenaline_tex
                            icons_patched = icons_patched + 1
                        end
                    elseif icons.Add then
                        icons:Add(adrenaline_tex)
                        icons_patched = icons_patched + 1
                    end
                end
            end)
            local ok_rdm, err_rdm = pcall(function()
                local rdm = sd.RankDataMap
                if not rdm then
                    log("WARN: sd.RankDataMap is nil (skillKey=" .. tostring(sk_val) .. ")")
                    return
                end
                if not rdm.ForEach then
                    log("WARN: sd.RankDataMap has no ForEach (type=" .. type(rdm) .. ")")
                    return
                end
                local local_rdm_seen = 0
                rdm:ForEach(function(rk_ref, rd_ref)
                    local_rdm_seen = local_rdm_seen + 1
                    rdm_seen = rdm_seen + 1
                    local rk_val = unwrap_ref(rk_ref)
                    local rk_num = tonumber(rk_val)
                    if rk_num == nil and log_rdm_diag then
                        log(string.format("WARN: RankDataMap[%s:%d] non-numeric rank key: %s (type=%s)",
                            tostring(sk_val), local_rdm_seen, tostring(rk_val), type(rk_val)))
                    end
                    local rk = rk_num or 0
                    local rd = unwrap_ref(rd_ref)
                    local eff_type = "n/a"
                    local eff_num = -1
                    if log_rdm_diag and local_rdm_seen <= 4 then
                        local ok_ef_probe, ef_probe = pcall(function() return rd and rd.SkillEffects or nil end)
                        if ok_ef_probe then
                            eff_type = type(ef_probe)
                            if ef_probe and ef_probe.GetArrayNum then
                                local ok_en, en = pcall(function() return ef_probe:GetArrayNum() end)
                                if ok_en then eff_num = tonumber(en) or -1 end
                            end
                        else
                            eff_type = "err:" .. tostring(ef_probe)
                        end
                        log(string.format(
                            "RankDataMap[%s:%d] rk=%s (rk_ref=%s) rd_ref=%s rd=%s SkillEffects=%s (num=%d)",
                            tostring(sk_val), local_rdm_seen, tostring(rk_val),
                            type(rk_ref), type(rd_ref), type(rd), eff_type, eff_num
                        ))
                    end
                    if not rd then
                        log(string.format("WARN: RankDataMap[%s:%d] unwrapped rd is nil", tostring(sk_val), local_rdm_seen))
                        return
                    end
                    -- Ranks 0,1,2 (Lv.1..3) = "???" | Rank 3 (MAX) = full description
                    local dtxt = rank_descs[rk + 1] or rank_descs[4]
                    local rank_did_patch = false
                    local ok_desc, err_desc = pcall(function() rd.SkillDescriptionMain = FText(dtxt) end)
                    if ok_desc then
                        local desc_persisted = "n/a"
                        if log_rdm_diag then
                            local ok_rb, rb = pcall(function()
                                return rd.SkillDescriptionMain and rd.SkillDescriptionMain:ToString() or ""
                            end)
                            if ok_rb then
                                desc_persisted = (rb == dtxt) and "match" or ("mismatch(" .. tostring(rb) .. ")")
                            else
                                desc_persisted = "rb_err:" .. tostring(rb)
                            end
                        end
                        if desc_persisted == "match" or desc_persisted == "n/a" then
                            descs_patched = descs_patched + 1
                            rank_did_patch = true
                        elseif log_rdm_diag then
                            log(string.format("WARN: RankDataMap[%s:%d] SkillDescriptionMain write did not persist: %s",
                                tostring(sk_val), rk, desc_persisted))
                        end
                    else
                        log(string.format("WARN: RankDataMap[%s:%d] SkillDescriptionMain failed: %s",
                            tostring(sk_val), rk, tostring(err_desc)))
                    end
                    local ok_eff, err_eff = pcall(function()
                        local effs = rd.SkillEffects
                        if not effs then
                            error("rd.SkillEffects is nil (type=" .. type(effs) .. ")")
                        end
                        local before_n = -1
                        if effs.GetArrayNum then
                            local ok_bn, bn = pcall(function() return effs:GetArrayNum() end)
                            if ok_bn then before_n = tonumber(bn) or -1 end
                        end
                        local noop = nil
                        if Helpers.is_valid(noop_cls) then
                            local ok_n, obj = pcall(function() return StaticConstructObject(noop_cls, inst) end)
                            if ok_n and Helpers.is_valid(obj) then
                                noop = obj
                                pcall(function() noop.OwnerSkillItem = inst end)
                                pcall(function() noop.bActivateAfterSkillMovie = false end)
                                pcall(function() noop.AbilityClass = nil end)
                                adrenaline_noop_effects[#adrenaline_noop_effects + 1] = noop
                            elseif log_rdm_diag then
                                log(string.format("WARN: RankDataMap[%s:%d] noop StaticConstructObject failed: ok=%s obj=%s",
                                    tostring(sk_val), rk, tostring(ok_n), tostring(obj)))
                            end
                        end
                        local cleared_ok = false
                        local noop_added = false
                        -- Overwrite existing slots in-place when possible: RE-UE4SS TArray:Add() after :Empty()
                        -- throws "TArray index out of range" on UE 5.8 nested struct arrays.
                        if noop and before_n >= 1 then
                            for i = 1, before_n do
                                effs[i] = noop
                            end
                            cleared_ok = true
                            noop_added = true
                        elseif effs.Empty then
                            effs:Empty()
                            cleared_ok = true
                        else
                            log(string.format("WARN: RankDataMap[%s:%d] SkillEffects cannot be cleared (type=%s, num=%d)",
                                tostring(sk_val), rk, type(effs), before_n))
                        end
                        local after_n = -1
                        if effs.GetArrayNum then
                            local ok_an, an = pcall(function() return effs:GetArrayNum() end)
                            if ok_an then after_n = tonumber(an) or -1 end
                        end
                        if log_rdm_diag then
                            log(string.format(
                                "RankDataMap[%s:%d] SkillEffects %d->%d (cleared=%s noopAdded=%s)",
                                tostring(sk_val), rk, before_n, after_n,
                                tostring(cleared_ok), tostring(noop_added)
                            ))
                        end
                        if cleared_ok then
                            effects_cleared = effects_cleared + 1
                            rank_did_patch = true
                        end
                    end)
                    if not ok_eff then
                        log(string.format("WARN: RankDataMap[%s:%d] SkillEffects patch failed: %s",
                            tostring(sk_val), rk, tostring(err_eff)))
                    end
                    if rank_did_patch then
                        ranks_patched = ranks_patched + 1
                    end
                end)
                if log_rdm_diag then
                    local rdm_num_s = "n/a"
                    pcall(function()
                        if rdm.GetMapNum then rdm_num_s = tostring(rdm:GetMapNum())
                        elseif rdm.Num then rdm_num_s = tostring(rdm:Num()) end
                    end)
                    log(string.format("RankDataMap summary [skillKey=%s]: entriesSeen=%d mapNum=%s",
                        tostring(sk_val), local_rdm_seen, rdm_num_s))
                end
            end)
            if not ok_rdm then
                log("WARN: RankDataMap patch error: " .. tostring(err_rdm))
            end
        end)
    end)
    if not ok_sdm then
        log("WARN: SkillDataMap patch error: " .. tostring(err_sdm))
    end

    -- 5. Pin & register in FamHand and SkillItemCache always; add to UnlockedSkillItems ONLY when unlocked
    adrenaline_asset = inst
    adrenaline_registered_prog_key = prog_key
    adrenaline_registered_once = true
    FamHand.register_custom_asset(sid, inst)

    local ok_cache = pcall(function() prog.SkillItemCache:Add(sid, inst) end)
    local already_in_unlocked = tarray_contains_skill_id(Helpers.safe_get(prog, "UnlockedSkillItems"), sid)
    local ok_unlock = already_in_unlocked
    local unlock_how = already_in_unlocked and "already_in_pool" or "locked"
    local unlock_err = nil
    if unlocked_ok and not already_in_unlocked then
        adrenaline_pool_attempted = true
        ok_unlock, unlock_how, unlock_err = try_add_to_unlocked_pool(prog, inst, sid)
        if not ok_unlock then
            log(string.format("Adrenaline (ID=%d) UnlockedSkillItems insert unavailable (%s) -> standard_draw_pool hook armed.",
                sid, tostring(unlock_err)))
        end
    end
    adrenaline_last_unlocked = unlocked_ok

    -- Default to MAX rank so the 4 lit roses on T_CARD_Adrenaline_LVL_4.png match the active rank
    local lib = nil
    pcall(function() lib = StaticFindObject("/Script/Bacchus.Default__BCS_SkillDataFunctionLibrary") end)
    local max_r = lib and tonumber(Helpers.safe_get(lib, function(o) return o:GetMaxSkillRank() end))
    local cur_r = tonumber(Helpers.safe_get(prog, function(o) return o:GetSkillRank(sid) end))
    if cur_r == nil or cur_r <= 0 then
        local target_r = (max_r == 4) and 4 or 3
        pcall(function() prog:SetSkillRank(sid, target_r) end)
    end

    local has_usable = Helpers.safe_get(inst, function(o) return o:HasUsableTrick() end)
    local final_in_unlocked = tarray_contains_skill_id(Helpers.safe_get(prog, "UnlockedSkillItems"), sid)
    local saved_r = Helpers.safe_get(prog, function(o) return o:GetSkillRank(sid) end)
    local eff_req = lib and Helpers.safe_get(lib, function(o)
        return o:GetEffectiveTrickRequiredAlcohol(Helpers.get_main_game_subsystem() or prog, inst)
    end)

    if not adrenaline_diag_logged then
        adrenaline_diag_logged = true
        log(string.format(
            "Registered Adrenaline (ID=%d) [%s] | unlocked=%s (%s) inPool=%s (addOk=%s) cacheOk=%s rank=%s/%s | reqAlc=%d rra=[%s] effReq=%s | drawRate=%s decay=%s | descImg=%s | sdm=%d rdm=%d icons=%d descOk=%d effCleared=%d ranksPatched=%d | HasUsableTrick=%s",
            sid, tostring(reason or "init"), tostring(unlocked_ok), unlock_info,
            tostring(final_in_unlocked), tostring(ok_unlock),
            tostring(ok_cache), tostring(saved_r), tostring(max_r),
            req_base, rra_diag, tostring(eff_req),
            tostring(draw_rate), tostring(draw_decay), desc_img_state,
            sdm_seen, rdm_seen, icons_patched, descs_patched, effects_cleared, ranks_patched, tostring(has_usable)
        ))
    end
    return final_in_unlocked, unlocked_ok and "registered_unlocked" or "registered_locked"
end

function CustomCards.ensure_liver_shot_registered(reason)
    if not Config.LIVER_SHOT_ENABLED then return false, "LIVER_SHOT_ENABLED=false" end
    local prog = Helpers.get_progress_subsystem()
    if not prog then return false, "PlayerProgressSubsystem unavailable" end

    local sid = Config.SKILL_IDS.LIVER_SHOT
    local unlocked_ok, unlock_info = CustomCards.is_liver_shot_unlocked(prog)

    local asset_ok = (liver_shot_asset ~= nil and Helpers.is_valid(liver_shot_asset))
    local prog_key = object_key(prog)
    local same_prog = (liver_shot_registered_prog_key ~= nil and prog_key ~= nil and liver_shot_registered_prog_key == prog_key)
    local all_tex_ok = true
    for i = 1, 4 do
        if not (liver_shot_rank_texs[i] and Helpers.is_valid(liver_shot_rank_texs[i])) then
            all_tex_ok = false
            break
        end
    end
    local tex_ok = all_tex_ok and (liver_shot_tex ~= nil and Helpers.is_valid(liver_shot_tex))

    if asset_ok and same_prog and tex_ok then
        if unlocked_ok ~= liver_shot_last_unlocked then
            liver_shot_last_unlocked = unlocked_ok
            log(string.format("Liver Shot (ID=%d) unlock state -> %s (%s)", sid, tostring(unlocked_ok), unlock_info))
        end
        return true, unlocked_ok and "already_unlocked" or "locked_cached"
    end

    if not all_tex_ok then
        local rlib = nil
        pcall(function() rlib = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary") end)
        if not Helpers.is_valid(rlib) then
            return false, "KismetRenderingLibrary unavailable"
        end
        local icon_files = Config.LIVER_SHOT_ICON_FILES or {}
        for i = 1, 4 do
            if not (liver_shot_rank_texs[i] and Helpers.is_valid(liver_shot_rank_texs[i])) then
                local fname = icon_files[i] or string.format("liver_shot_card_lv%d.png", i)
                local icon_path = get_assets_dir() .. "/" .. fname
                if file_exists(icon_path) then
                    local ok_t, tex_obj = pcall(function() return rlib:ImportFileAsTexture2D(prog, icon_path) end)
                    if ok_t and Helpers.is_valid(tex_obj) then
                        liver_shot_rank_texs[i] = tex_obj
                    else
                        log(string.format("ERR: ImportFileAsTexture2D failed for Liver Shot Lv.%d (%s): %s", i, fname, tostring(tex_obj)))
                    end
                else
                    log(string.format("WARN: Missing Liver Shot Lv.%d texture: %s", i, icon_path))
                end
            end
        end
        liver_shot_tex = liver_shot_rank_texs[4] or liver_shot_rank_texs[1]
        if not Helpers.is_valid(liver_shot_tex) then
            return false, "missing liver shot textures"
        end
    end

    local check_asset = FamHand.get_skill_asset(Config.SKILL_IDS.CHECK)
    if not Helpers.is_valid(check_asset) then
        return false, "template DA_SkillItemV2_0001 not loaded yet"
    end

    local ok_inst, inst = pcall(function() return prog:MakeSkillItemInstance(check_asset, prog) end)
    if not ok_inst or not Helpers.is_valid(inst) then
        log("ERR: MakeSkillItemInstance(Check) failed for Liver Shot: " .. tostring(inst))
        return false, "MakeSkillItemInstance failed"
    end

    local I18N = require("i18n")
    local cname = I18N.t("card_liver_shot_name") or "Liver Shot"
    local rank_descs = CustomCards.get_liver_shot_rank_texts()
    local req_base = Config.LIVER_SHOT_REQUIRED_ALCOHOL or 1
    local req_ranks = Config.FALLBACK_RANK_REQ[sid] or { 1, 13, 25, 37 }

    pcall(function()
        inst.SkillItemID = sid
        inst.bIsEnabled = true
        inst.bIsSpecial = true
        inst.bCanSelect = true
        inst.bRequiresUnopenedGlass = false
        inst.bAutoRemove = false
        inst.bNoFadeOnMovieFinish = true
        inst.ItemName = FText(cname)
        inst.Icon = liver_shot_tex
        inst.RequiredAlcohol = req_base
    end)

    -- Clear inherited DescriptionImage using Conv_SoftObjPathToSoftObjRef (FSoftObjectPath -> TSoftObjectPtr)
    local ok_di_ksl = pcall(function()
        local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
        if Helpers.is_valid(ksl) and ksl.MakeSoftObjectPath and ksl.Conv_SoftObjPathToSoftObjRef then
            local empty_path = ksl:MakeSoftObjectPath("")
            local empty_ref = ksl:Conv_SoftObjPathToSoftObjRef(empty_path)
            if empty_ref == nil then error("Conv_SoftObjPathToSoftObjRef returned nil") end
            inst.DescriptionImage = empty_ref
        else
            error("KSL soft path converters unavailable")
        end
    end)
    if not ok_di_ksl then
        pcall(function() inst.DescriptionImage = nil end)
    end

    -- Keep Check's default per-rank alcohol mode and apply { 1, 13, 25, 37 }
    local rra_diag = "n/a"
    pcall(function()
        local rra = inst.RankRequiredAlcohol
        if rra and rra.GetArrayNum and rra:GetArrayNum() >= 4 then
            for i = 1, 4 do
                rra[i] = req_ranks[i]
            end
            local rb = {}
            for i = 1, 4 do rb[#rb + 1] = tostring(rra[i]) end
            rra_diag = table.concat(rb, ",")
        end
    end)

    -- Patch SkillDataMap & RankDataMap in-place (neutralize Check's SkillEffects!)
    local noop_cls = nil
    pcall(function() noop_cls = StaticFindObject("/Script/Bacchus.BCS_SkillEffect_ActivateDirectorAbility") end)
    liver_shot_noop_effects = {}

    local function unwrap_ref(v)
        if type(v) == "userdata" then
            local ok, inner = pcall(function() return v:get() end)
            if ok and inner ~= nil then return inner end
        end
        return v
    end

    local icons_patched = 0
    local descs_patched = 0
    local effects_cleared = 0
    pcall(function()
        local sdm = inst.SkillDataMap
        if not (sdm and sdm.ForEach) then return end
        sdm:ForEach(function(_, sd_ref)
            local sd = unwrap_ref(sd_ref)
            if not sd then return end
            pcall(function() sd.SkillName = FText(cname) end)
            pcall(function() sd.bForceMoveToSelectGlass = false end)
            pcall(function() sd.SkillVideo = nil end)
            pcall(function() sd.SkillScript = nil end)
            pcall(function() sd.ReactionScript = nil end)
            pcall(function() sd.AfterCheerScript = nil end)
            pcall(function()
                local icons = sd.Icons
                if icons and icons.GetArrayNum then
                    local ic_n = icons:GetArrayNum()
                    if ic_n > 0 then
                        for i = 1, ic_n do
                            icons[i] = liver_shot_rank_texs[i] or liver_shot_tex
                            icons_patched = icons_patched + 1
                        end
                    elseif icons.Add then
                        for i = 1, 4 do
                            icons:Add(liver_shot_rank_texs[i] or liver_shot_tex)
                            icons_patched = icons_patched + 1
                        end
                    end
                end
            end)
            pcall(function()
                local rdm = sd.RankDataMap
                if not (rdm and rdm.ForEach) then return end
                rdm:ForEach(function(rk_ref, rd_ref)
                    local rk = tonumber(unwrap_ref(rk_ref)) or 0
                    local rd = unwrap_ref(rd_ref)
                    if not rd then return end
                    local dtxt = rank_descs[rk + 1] or rank_descs[4]
                    if pcall(function() rd.SkillDescriptionMain = FText(dtxt) end) then
                        descs_patched = descs_patched + 1
                    end
                    pcall(function()
                        local effs = rd.SkillEffects
                        if not effs then return end
                        local before_n = -1
                        if effs.GetArrayNum then
                            local ok_bn, bn = pcall(function() return effs:GetArrayNum() end)
                            if ok_bn then before_n = tonumber(bn) or -1 end
                        end
                        local noop = nil
                        if Helpers.is_valid(noop_cls) then
                            local ok_n, obj = pcall(function() return StaticConstructObject(noop_cls, inst) end)
                            if ok_n and Helpers.is_valid(obj) then
                                noop = obj
                                pcall(function() noop.OwnerSkillItem = inst end)
                                pcall(function() noop.bActivateAfterSkillMovie = false end)
                                pcall(function() noop.AbilityClass = nil end)
                                liver_shot_noop_effects[#liver_shot_noop_effects + 1] = noop
                            end
                        end
                        if noop and before_n >= 1 then
                            for i = 1, before_n do
                                effs[i] = noop
                            end
                            effects_cleared = effects_cleared + 1
                        elseif effs.Empty then
                            effs:Empty()
                            effects_cleared = effects_cleared + 1
                        end
                    end)
                end)
            end)
        end)
    end)

    liver_shot_asset = inst
    liver_shot_registered_prog_key = prog_key
    FamHand.register_custom_asset(sid, inst)
    local ok_cache = pcall(function() prog.SkillItemCache:Add(sid, inst) end)
    liver_shot_last_unlocked = unlocked_ok

    -- Default saved rank to MAX so the 4 lit roses on liver_shot_card_lv4.png match
    local lib = nil
    pcall(function() lib = StaticFindObject("/Script/Bacchus.Default__BCS_SkillDataFunctionLibrary") end)
    local max_r = lib and tonumber(Helpers.safe_get(lib, function(o) return o:GetMaxSkillRank() end))
    local cur_r = tonumber(Helpers.safe_get(prog, function(o) return o:GetSkillRank(sid) end))
    if cur_r == nil or cur_r <= 0 then
        local target_r = (max_r == 4) and 4 or 3
        pcall(function() prog:SetSkillRank(sid, target_r) end)
    end

    if not liver_shot_diag_logged then
        liver_shot_diag_logged = true
        log(string.format(
            "Registered Liver Shot (ID=%d) [%s] | unlocked=%s (%s) cacheOk=%s reqAlc=%d rra=[%s] icons=%d descOk=%d effCleared=%d",
            sid, tostring(reason or "init"), tostring(unlocked_ok), unlock_info,
            tostring(ok_cache), req_base, rra_diag, icons_patched, descs_patched, effects_cleared
        ))
    end
    return true, unlocked_ok and "registered_unlocked" or "registered_locked"
end

function CustomCards.set_logger(fn)
    logger_fn = fn
end

local function is_allowed_now()
    if not Config.CUSTOM_CARDS_ENABLED then return false, "CUSTOM_CARDS_ENABLED=false" end
    if Config.HARD_MODE_ONLY and not Helpers.is_hard_mode_active() then
        return false, "not Hard difficulty"
    end
    return true, "ok"
end

local function build_fam_hand_snapshot()
    local snap = {}
    for i, c in ipairs(FamHand.cards) do
        local is_passive = FamHand.is_passive_card(c)
        local off = Config.PASSIVE_ALCOHOL_OFFSETS[c.id]
        local cd = FamHand.cooldowns[c.id]
        local cd_active = (cd ~= nil and FamHand.turn_seq < cd) and cd or nil
        snap[#snap + 1] = {
            slot = i,
            uid = c.uid,
            skill_id = c.id,
            skill_name = FamHand.skill_name(c.id),
            rank = c.rank,
            rank_label = FamHand.rank_label(c.rank),
            is_passive = is_passive,
            passive_offset = off or 0,
            turns_left = is_passive and (tonumber(c.turns_left) or 1) or nil,
            req_alcohol = is_passive and 0 or FamHand.get_required_alcohol(c.id, c.rank),
            cd_until_turn = cd_active,
        }
    end
    return snap
end

function CustomCards.format_fam_hand_panel(reason)
    local snap = build_fam_hand_snapshot()
    local passive_off, passive_names = FamHand.get_passive_alcohol_offset()
    local lines = {}
    lines[#lines + 1] = string.format(
        "=== FAM HAND INSPECT [%s] (Cards=%d/%d, Round=%d, Turn#%d, PassiveOffset=%+d) ===",
        tostring(reason or "inspect"), #snap, Config.FAM_MAX_HAND,
        FamHand.round_number, FamHand.turn_seq, passive_off
    )
    if #snap == 0 then
        lines[#lines + 1] = "  (empty)"
    else
        for _, entry in ipairs(snap) do
            if entry.is_passive then
                lines[#lines + 1] = string.format("  [%d] ID=%d %s [PASSIVE %+d, turns_left=%d]",
                    entry.slot, entry.skill_id, entry.skill_name, entry.passive_offset, entry.turns_left or 1)
            else
                local cd_s = entry.cd_until_turn and (" [CD until T#" .. tostring(entry.cd_until_turn) .. "]") or ""
                lines[#lines + 1] = string.format("  [%d] ID=%d %s (%s) reqAlc=%d%s",
                    entry.slot, entry.skill_id, entry.skill_name, entry.rank_label, entry.req_alcohol, cd_s)
            end
        end
    end
    if #passive_names > 0 then
        lines[#lines + 1] = "  Active passives: " .. table.concat(passive_names, ", ")
    end
    return lines, snap, passive_off
end

function CustomCards.open_fam_hand(reason, force)
    if not force then
        local ok = is_allowed_now()
        if not ok then return false, nil end
    end
    local now = os.clock()
    if not force and last_open_time >= 0 and (now - last_open_time) < 0.35 then
        return false, nil
    end
    last_open_time = now
    local lines, snap, passive_off = CustomCards.format_fam_hand_panel(reason)
    for _, line in ipairs(lines) do
        log(line)
    end
    UIHooks.emit("fam_hand_opened", {
        reason = tostring(reason or "inspect"),
        cards = snap,
        count = #snap,
        max_hand = Config.FAM_MAX_HAND,
        passive_offset = passive_off,
    })
    return true, snap
end

-- Bad Buzz analog (TZ v1.0 §4):
--   1. Auto-opens Fam's hand (UIHooks "fam_hand_opened").
--   2. Breaks 1 random card in Fam's hand (prefers active trick cards; falls back to passive; skips if empty).
--   3. Applies Heavy Drunk debuff (ID=201..204, +1..+4 alcohol, native AutoRemoveRemainTurn) even if hand was empty.
function CustomCards.play_badbuzz(rank)
    local r = math.max(1, math.min(4, math.floor(tonumber(rank) or 1)))
    local rlbl = FamHand.rank_label(r)
    local debuff_id = 200 + r
    local debuff_name = FamHand.skill_name(debuff_id)
    local debuff_off = Config.PASSIVE_ALCOHOL_OFFSETS[debuff_id] or r

    if Config.HARD_MODE_ONLY and not Helpers.is_hard_mode_active() then
        log("NOTE: Running play_badbuzz outside Hard difficulty (console test mode).")
    end

    -- Auto-open Fam's hand so player sees the hand before breaking
    CustomCards.open_fam_hand("bad_buzz", true)

    -- Choose 1 random card to break (prefer non-passive active trick cards first)
    local active_indices = {}
    local all_indices = {}
    for i, c in ipairs(FamHand.cards) do
        all_indices[#all_indices + 1] = i
        if not FamHand.is_passive_card(c) then
            active_indices[#active_indices + 1] = i
        end
    end

    local pool = (#active_indices > 0) and active_indices or all_indices
    local broken_card = nil
    local broken_slot = nil
    if #pool > 0 then
        broken_slot = pool[math.random(1, #pool)]
        broken_card = FamHand.remove_card_at(broken_slot)
        if broken_card then
            local bname = FamHand.skill_name(broken_card.id)
            local brlbl = FamHand.rank_label(broken_card.rank)
            log(string.format("PLAY Bad Buzz (%s) -> BROKE Fam slot [%d]: %s (%s) [uid=%d]",
                rlbl, broken_slot, bname, brlbl, broken_card.uid))
            UIHooks.emit("card_broken", {
                owner = "fam",
                slot = broken_slot,
                skill_id = broken_card.id,
                skill_name = bname,
                rank = broken_card.rank,
                rank_label = brlbl,
            })
        end
    else
        log(string.format("PLAY Bad Buzz (%s) -> Fam hand empty (no card broken; debuff still applied).", rlbl))
    end

    -- Apply Heavy Drunk debuff card (ID=201..204)
    local turns_left = FamHand.get_card_auto_remove_turns(debuff_id)
    local ok_add, add_err = FamHand.add_card(debuff_id, r, true, {
        turns_left = turns_left,
        source = "bad_buzz",
    })
    if not ok_add then
        log("ERR: Failed to apply " .. debuff_name .. ": " .. tostring(add_err))
        return false, "failed to apply debuff: " .. tostring(add_err)
    end
    if FamHand.last_level == 0 then
        FamHand.pin_current_level()
    end

    log(string.format("PLAY Bad Buzz (%s) -> applied %s (%+d alcohol, AutoRemoveRemainTurn=%d) | FamHand=%d/%d",
        rlbl, debuff_name, debuff_off, turns_left, #FamHand.cards, Config.FAM_MAX_HAND))

    local broken_desc = broken_card
        and string.format("broke [%d] %s (%s)", broken_slot, FamHand.skill_name(broken_card.id), FamHand.rank_label(broken_card.rank))
        or "no card broken (empty hand)"
    return true, string.format("Bad Buzz (%s): %s + applied %s (%+d, %d turn(s))",
        rlbl, broken_desc, debuff_name, debuff_off, turns_left)
end

-- Adrenaline (TZ v1.0 §4):
--   1. Auto-opens Fam's hand (UIHooks "fam_hand_opened").
--   2. If Fam's hand is empty -> card is wasted!
--   3. Otherwise steals chosen slot [1..N] from FamHand.cards into player's hand via AddCurrentSkillItemAllowOverLimit.
function CustomCards.play_adrenaline(slot_arg)
    if Config.HARD_MODE_ONLY and not Helpers.is_hard_mode_active() then
        log("NOTE: Running play_adrenaline outside Hard difficulty (console test mode).")
    end

    -- Always auto-open Fam's hand first
    CustomCards.open_fam_hand("adrenaline", true)

    if #FamHand.cards == 0 then
        log("PLAY Adrenaline -> Fam hand is EMPTY! Card WASTED.")
        UIHooks.emit("card_stolen", {
            from = "fam",
            to = "player",
            wasted = true,
            reason = "fam_hand_empty",
        })
        return true, "Adrenaline WASTED (Fam hand is empty)"
    end

    local slot = tonumber(slot_arg)
    if not slot then
        return false, string.format("Choose a slot to steal: play_adrenaline <1..%d>", #FamHand.cards)
    end
    slot = math.floor(slot)
    if slot < 1 or slot > #FamHand.cards then
        return false, string.format("Invalid slot %d (valid range: 1..%d)", slot, #FamHand.cards)
    end

    local prog = Helpers.get_progress_subsystem()
    if not prog then
        return false, "PlayerProgressSubsystem not available"
    end

    local target = FamHand.cards[slot]
    local asset = FamHand.get_skill_asset(target.id)
    if not Helpers.is_valid(asset) then
        return false, string.format("SkillItemDataAsset for ID=%d (%s) not found", target.id, FamHand.skill_name(target.id))
    end

    local before_cnt = #Helpers.array_to_table(Helpers.safe_get(prog, "CurrentSkillItems"))
    local ok_add, add_err = pcall(function()
        prog:AddCurrentSkillItemAllowOverLimit(asset)
    end)
    if not ok_add then
        return false, "AddCurrentSkillItemAllowOverLimit failed: " .. tostring(add_err)
    end

    local stolen = FamHand.remove_card_at(slot)
    local after_cnt = #Helpers.array_to_table(Helpers.safe_get(prog, "CurrentSkillItems"))
    Helpers.refresh_player_hand_ui(prog)
    local sname = FamHand.skill_name(stolen.id)
    local rlbl = FamHand.rank_label(stolen.rank)

    PlayerRules.refresh_seals("custom_card:adrenaline")

    log(string.format("PLAY Adrenaline [slot=%d] -> STOLE %s (%s, ID=%d) from Fam! PlayerHand=%d->%d | FamHand=%d/%d",
        slot, sname, rlbl, stolen.id, before_cnt, after_cnt, #FamHand.cards, Config.FAM_MAX_HAND))
    UIHooks.emit("card_stolen", {
        from = "fam",
        to = "player",
        wasted = false,
        slot = slot,
        skill_id = stolen.id,
        skill_name = sname,
        rank = stolen.rank,
        rank_label = rlbl,
    })

    return true, string.format("Adrenaline stole [%d] %s (%s) -> PlayerHand=%d->%d, FamHand=%d/%d",
        slot, sname, rlbl, before_cnt, after_cnt, #FamHand.cards, Config.FAM_MAX_HAND)
end

local function try_hook(key, fn_path, pre_cb, post_cb)
    if hooked[key] then return true end
    local fn_obj = nil
    pcall(function()
        fn_obj = StaticFindObject(fn_path)
    end)
    if not Helpers.is_valid(fn_obj) then
        return false
    end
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
    else
        log("HOOK failed (" .. key .. "): " .. tostring(err))
        return false
    end
end

function CustomCards.get_hook_status()
    local lines = { "--- CustomCards Hook Status ---" }
    for _, k in ipairs({
        "StatusCheck_OpenStatus",
        "StatusCheck_OpenHand",
        "StatusCheck_Close",
        "Drink_GetAdditionalSkillRandom",
        "Drink_GetAdditionalSkills",
        "DrawCard_Activate",
        "DrawCard_End",
        "DrawCard_OnDrawed",
    }) do
        lines[#lines + 1] = string.format("  %s = %s", k, tostring(hooked[k] == true))
    end
    lines[#lines + 1] = string.format("  StatusCheck_Poller = active (open=%s)", tostring(last_status_open))
    return lines
end

local function patch_soul_dareka03_description(reason)
    local I18N = require("i18n")
    local cur_lang = I18N.get_language() or "en"
    if soul_dareka03_patched_lang == cur_lang then return true end
    local soul = nil
    pcall(function() soul = StaticFindObject(SOUL_DAREKA03_PATH) end)
    if not Helpers.is_valid(soul) then
        pcall(function() soul = LoadAsset(SOUL_DAREKA03_PATH) end)
    end
    if not Helpers.is_valid(soul) then
        return false
    end
    local new_desc = I18N.t("soul_dareka03_desc")
    local ok_p, err_p = pcall(function()
        soul.DescriptionSub = FText(new_desc)
    end)
    if ok_p then
        soul_dareka03_patched_lang = cur_lang
        log(string.format("Patched DA_Soul_Unique_Dareka03.DescriptionSub [%s] (lang=%s).", tostring(reason or "sync"), cur_lang))
        return true
    end
    log(string.format("WARN: Failed to patch DA_Soul_Unique_Dareka03.DescriptionSub: %s", tostring(err_p)))
    return false
end

local function patch_soul_gluttony04_description(reason)
    local I18N = require("i18n")
    local cur_lang = I18N.get_language() or "en"
    if soul_gluttony04_patched_lang == cur_lang then return true end
    local soul = nil
    pcall(function() soul = StaticFindObject(SOUL_GLUTTONY04_PATH) end)
    if not Helpers.is_valid(soul) then
        pcall(function() soul = LoadAsset(SOUL_GLUTTONY04_PATH) end)
    end
    if not Helpers.is_valid(soul) then
        return false
    end
    local new_desc = I18N.t("soul_gluttony04_desc")
    local ok_p, err_p = pcall(function()
        soul.DescriptionSub = FText(new_desc)
    end)
    if ok_p then
        soul_gluttony04_patched_lang = cur_lang
        log(string.format("Patched DA_Soul_Unique_Gluttony04.DescriptionSub [%s] (lang=%s).", tostring(reason or "sync"), cur_lang))
        return true
    end
    log(string.format("WARN: Failed to patch DA_Soul_Unique_Gluttony04.DescriptionSub: %s", tostring(err_p)))
    return false
end

local function restore_pending_special_skills(reason)
    local restored = 0
    for k, rec in pairs(pending_special_restores) do
        if rec.drink and Helpers.is_valid(rec.drink) then
            pcall(function() rec.drink.AdditionalSpecialSkill = rec.orig end)
            restored = restored + 1
        end
        pending_special_restores[k] = nil
    end
    if restored > 0 then
        log(string.format("[DRAW-POOL] Restored %d AdditionalSpecialSkill swap(s) [%s]", restored, tostring(reason or "cleanup")))
    end
end

local function clear_caches()
    restore_pending_special_skills("clear_caches")
    cached_sc_sub = nil
    cached_prog_sub = nil
    last_status_open = false
    adrenaline_registered_prog_key = nil
    adrenaline_registered_once = false
    adrenaline_diag_logged = false
    liver_shot_registered_prog_key = nil
    liver_shot_diag_logged = false
    early_return_miss_logged = false
    soul_dareka03_patched_lang = nil
    soul_gluttony04_patched_lang = nil
    std_frame_tex = nil
    std_heading_tex = nil
    cached_font_obj = nil
    cached_font_typeface = nil
    adrenaline_pool_mode = nil
    adrenaline_pool_attempted = false
    in_draw_card_state = false
    draw_card_started_at = -1.0
    draw_card_random_calls = 0
    draw_pool_skip_logged = false
    patched_tricklists = {}
    tricklist_diag_logged = {}
    tricklist_attempts = {}
    if tricklist_click_handle then
        pcall(CancelDelayedAction, tricklist_click_handle)
        tricklist_click_handle = nil
    end
end

local function load_mod_texture_cached(filename, outer, current_val)
    if current_val and Helpers.is_valid(current_val) then
        return current_val
    end
    local path = get_assets_dir() .. "/" .. filename
    if not file_exists(path) then
        log("ERR: Missing TrickList asset texture: " .. path)
        return nil
    end
    local rlib = nil
    pcall(function() rlib = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary") end)
    if not Helpers.is_valid(rlib) then return nil end
    local ok_t, tex_obj = pcall(function() return rlib:ImportFileAsTexture2D(outer, path) end)
    if ok_t and Helpers.is_valid(tex_obj) then
        return tex_obj
    end
    log(string.format("ERR: ImportFileAsTexture2D failed for %s: %s", filename, tostring(tex_obj)))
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

local function attach_tricklist_std_frame(tl, top_row, pc)
    local canvas_cls = StaticFindObject("/Script/UMG.CanvasPanel")
    local img_cls = StaticFindObject("/Script/UMG.Image")
    local border_cls = StaticFindObject("/Script/UMG.Border")
    local tb_cls = StaticFindObject("/Script/UMG.TextBlock")
    if not (Helpers.is_valid(canvas_cls) and Helpers.is_valid(img_cls)
        and Helpers.is_valid(border_cls) and Helpers.is_valid(tb_cls)) then
        log("WARN: TrickList std frame UMG classes unavailable.")
        return nil
    end

    std_frame_tex = load_mod_texture_cached(Config.TRICKLIST_STD_FRAME_FILE or "tricklist_std_frame.png", pc, std_frame_tex)
    std_heading_tex = load_mod_texture_cached(Config.TRICKLIST_STD_HEADING_FILE or "tricklist_std_heading.png", pc, std_heading_tex)
    if not (Helpers.is_valid(std_frame_tex) and Helpers.is_valid(std_heading_tex)) then
        return nil
    end

    -- Walk up from TopRow to the first enclosing UCanvasPanel
    local parent_canvas = nil
    local row_child = nil
    local cur = top_row
    local chain = {}
    for _ = 1, 8 do
        if not Helpers.is_valid(cur) then break end
        chain[#chain + 1] = Helpers.safe_name(cur):match("^([^ ]+)") or "?"
        local p = nil
        pcall(function() p = cur:GetParent() end)
        if not Helpers.is_valid(p) then break end
        local is_cv = false
        pcall(function() is_cv = (p:IsA(canvas_cls) == true) end)
        if is_cv then
            parent_canvas = p
            row_child = cur
            break
        end
        cur = p
    end
    if not Helpers.is_valid(parent_canvas) then
        pcall(function()
            local wt = tl.WidgetTree
            local rw = wt and wt.RootWidget or nil
            if Helpers.is_valid(rw) and rw:IsA(canvas_cls) then
                parent_canvas = rw
            end
        end)
    end
    if not Helpers.is_valid(parent_canvas) then
        log("WARN: TrickList enclosing CanvasPanel not found (chain=" .. table.concat(chain, "->") .. ")")
        return nil
    end

    -- Diagnostic full ancestor chain above parent_canvas
    local full_chain = {}
    for _, nm in ipairs(chain) do full_chain[#full_chain + 1] = nm end
    local anc = parent_canvas
    for _ = 1, 8 do
        if not Helpers.is_valid(anc) then break end
        full_chain[#full_chain + 1] = Helpers.safe_name(anc):match("^([^ ]+)") or "?"
        local nxt = nil
        pcall(function() nxt = anc:GetParent() end)
        anc = nxt
    end

    local ox = Config.TRICKLIST_CANVAS_OFFSET_X or 130
    local oy = Config.TRICKLIST_CANVAS_OFFSET_Y or 143
    local fx = (Config.TRICKLIST_STD_FRAME_X or 212) - ox
    local fy = (Config.TRICKLIST_STD_FRAME_Y or 152) - oy
    local fw = Config.TRICKLIST_STD_FRAME_W or 862
    local fh = Config.TRICKLIST_STD_FRAME_H or 339
    local hx = (Config.TRICKLIST_STD_HEADING_X or 432) - ox
    local hy = (Config.TRICKLIST_STD_HEADING_Y or 130) - oy
    local hw = Config.TRICKLIST_STD_HEADING_W or 420
    local hh = Config.TRICKLIST_STD_HEADING_H or 44

    local ok_ui, ui_rec = pcall(function()
        local tree = Helpers.safe_get(tl, "WidgetTree")
        if not Helpers.is_valid(tree) then tree = tl end
        local std_canvas = StaticConstructObject(canvas_cls, tree)
        if not Helpers.is_valid(std_canvas) then return nil end
        -- Disable clipping so heading sitting above inner CanvasPanel top edge (hy < 0) is never clipped
        pcall(function() parent_canvas:SetClipping(0) end)
        pcall(function() std_canvas:SetClipping(0) end)
        std_canvas:SetVisibility(3) -- HitTestInvisible
        local root_slot = parent_canvas:AddChildToCanvas(std_canvas)
        if Helpers.is_valid(root_slot) then
            pcall(function()
                root_slot:SetAnchors({ Minimum = { X = 0.0, Y = 0.0 }, Maximum = { X = 1.0, Y = 1.0 } })
                root_slot:SetOffsets({ Left = 0.0, Top = 0.0, Right = 0.0, Bottom = 0.0 })
                root_slot:SetZOrder(1)
            end)
        end

        -- Keep card rows & rank popups cleanly above our 75%-transparent dividing frame
        if Helpers.is_valid(row_child) then
            pcall(function()
                local sl = row_child.Slot
                if Helpers.is_valid(sl) and sl.SetZOrder then sl:SetZOrder(2) end
            end)
        end
        for _, zpair in ipairs({
            { "RankDialogDim", 10 },
            { "RankPopupOnRight", 11 },
            { "RankPopupOnLeft", 11 },
            { "TrickImageOnLeft", 12 },
            { "TrickImageOnRight", 12 },
        }) do
            local w = Helpers.safe_get(tl, zpair[1])
            if Helpers.is_valid(w) then
                pcall(function()
                    local sl = w.Slot
                    if Helpers.is_valid(sl) and sl.SetZOrder then sl:SetZOrder(zpair[2]) end
                end)
            end
        end

        -- 1. Dividing frame (fam_hand_bg 9-slice, 75% transparent)
        local frame_img = StaticConstructObject(img_cls, tree)
        frame_img:SetBrushFromTexture(std_frame_tex, false)
        frame_img:SetVisibility(3)
        local f_slot = std_canvas:AddChildToCanvas(frame_img)
        f_slot:SetAnchors({ Minimum = { X = 0.0, Y = 0.0 }, Maximum = { X = 0.0, Y = 0.0 } })
        f_slot:SetAlignment({ X = 0.0, Y = 0.0 })
        f_slot:SetPosition({ X = fx, Y = fy })
        f_slot:SetSize({ X = fw, Y = fh })

        -- 2. Heading ribbon (FRAME_HEADING_NORMAL cropped)
        local head_img = StaticConstructObject(img_cls, tree)
        head_img:SetBrushFromTexture(std_heading_tex, false)
        head_img:SetVisibility(3)
        local h_slot = std_canvas:AddChildToCanvas(head_img)
        h_slot:SetAnchors({ Minimum = { X = 0.0, Y = 0.0 }, Maximum = { X = 0.0, Y = 0.0 } })
        h_slot:SetAlignment({ X = 0.0, Y = 0.0 })
        h_slot:SetPosition({ X = hx, Y = hy })
        h_slot:SetSize({ X = hw, Y = hh })

        -- 3. Heading label ("Стандартные карты" / "Standard Cards") centered in transparent UBorder
        local I18N = require("i18n")
        local head_box = StaticConstructObject(border_cls, tree)
        head_box:SetBrushColor({ R = 0.0, G = 0.0, B = 0.0, A = 0.0 })
        head_box:SetHorizontalAlignment(2) -- HAlign_Center
        head_box:SetVerticalAlignment(2)   -- VAlign_Center
        head_box:SetPadding({ Left = 0.0, Top = 0.0, Right = 0.0, Bottom = 2.0 })
        head_box:SetVisibility(3)

        local head_txt = StaticConstructObject(tb_cls, tree)
        local fobj, tf = find_game_font()
        pcall(function()
            local font = head_txt.Font
            if font then
                if fobj and Helpers.is_valid(fobj) then font.FontObject = fobj end
                if tf ~= nil then font.TypefaceFontName = tf end
                font.Size = Config.TRICKLIST_STD_HEADING_FONT_SIZE or 22
                if font.OutlineSettings then
                    font.OutlineSettings.OutlineSize = 2
                    font.OutlineSettings.OutlineColor = { R = 0.0, G = 0.0, B = 0.0, A = 1.0 }
                end
                head_txt.Font = font
            end
        end)
        pcall(function()
            head_txt:SetColorAndOpacity({
                SpecifiedColor = { R = 1.0, G = 0.98, B = 0.97, A = 1.0 },
                ColorUseRule = 0,
            })
        end)
        pcall(function()
            head_txt:SetShadowOffset({ X = 2.0, Y = 2.0 })
            head_txt:SetShadowColorAndOpacity({ R = 0.0, G = 0.0, B = 0.0, A = 0.85 })
        end)
        pcall(function() head_txt:SetJustification(1) end) -- Center
        head_txt:SetText(FText(I18N.t("tricklist_standard_heading")))
        head_txt:SetVisibility(3)
        head_box:SetContent(head_txt)

        local t_slot = std_canvas:AddChildToCanvas(head_box)
        t_slot:SetAnchors({ Minimum = { X = 0.0, Y = 0.0 }, Maximum = { X = 0.0, Y = 0.0 } })
        t_slot:SetAlignment({ X = 0.0, Y = 0.0 })
        t_slot:SetPosition({ X = hx, Y = hy })
        t_slot:SetSize({ X = hw, Y = hh })

        return {
            canvas = std_canvas,
            heading_txt = head_txt,
            heading_lang = I18N.get_language() or "en",
        }
    end)

    if ok_ui and ui_rec then
        log(string.format(
            "Attached TrickList std frame & heading (full_chain=%s) -> screen=(%d,%d %dx%d) local=(%d,%d) headLocal=(%d,%d %dx%d) off=(%d,%d)",
            table.concat(full_chain, "->"),
            Config.TRICKLIST_STD_FRAME_X or 220, Config.TRICKLIST_STD_FRAME_Y or 152, fw, fh,
            fx, fy, hx, hy, hw, hh, ox, oy))
        return ui_rec
    end
    log("WARN: attach_tricklist_std_frame failed: " .. tostring(ui_rec))
    return nil
end

local function build_tricklist_card_specs()
    local specs = {}
    if Config.ADRENALINE_ENABLED and adrenaline_asset and Helpers.is_valid(adrenaline_asset) then
        specs[#specs + 1] = {
            key = "adrenaline",
            id = Config.SKILL_IDS.ADRENALINE,
            name_key = "card_adrenaline_name",
            get_asset = function() return adrenaline_asset end,
            get_tex = function() return adrenaline_tex end,
            get_rank_texts = CustomCards.get_adrenaline_rank_texts,
            is_unlocked_fn = CustomCards.is_adrenaline_unlocked,
            hide_req_below_max = true,
            extra_left_gap = 0,
        }
    end
    if Config.LIVER_SHOT_ENABLED and liver_shot_asset and Helpers.is_valid(liver_shot_asset) then
        specs[#specs + 1] = {
            key = "liver_shot",
            id = Config.SKILL_IDS.LIVER_SHOT,
            name_key = "card_liver_shot_name",
            get_asset = function() return liver_shot_asset end,
            get_tex = function() return liver_shot_tex end,
            get_rank_texts = CustomCards.get_liver_shot_rank_texts,
            is_unlocked_fn = CustomCards.is_liver_shot_unlocked,
            hide_req_below_max = false,
            extra_left_gap = Config.TRICKLIST_LIVER_SHOT_GAP_EXTRA or 56,
        }
    end
    return specs
end

local function sync_patched_tricklists(pc, prog)
    local I18N = require("i18n")
    local cur_lang = I18N.get_language() or "en"
    for nm, entry in pairs(patched_tricklists) do
        if not (entry.tl and Helpers.is_valid(entry.tl)) then
            patched_tricklists[nm] = nil
        else
            -- Refresh heading text if language switched while TrickList is open
            if entry.frame_ui and entry.frame_ui.heading_txt and Helpers.is_valid(entry.frame_ui.heading_txt) then
                if entry.frame_ui.heading_lang ~= cur_lang then
                    entry.frame_ui.heading_lang = cur_lang
                    pcall(function() entry.frame_ui.heading_txt:SetText(FText(I18N.t("tricklist_standard_heading"))) end)
                end
            end

            local any_alive = false
            for _, card_rec in ipairs(entry.cards or {}) do
                if card_rec.btn and Helpers.is_valid(card_rec.btn) then
                    any_alive = true
                    local asset = card_rec.spec.get_asset()
                    if prog and Helpers.is_valid(asset) then
                        local ul_now = (card_rec.spec.is_unlocked_fn(prog) == true)
                        if card_rec.is_unlocked ~= ul_now then
                            card_rec.is_unlocked = ul_now
                            card_rec.back_retry_count = 0
                            if not card_rec.is_unlocked and not Helpers.is_valid(card_rec.back_tex) then
                                card_rec.back_tex = resolve_card_back_texture(entry.tl, pc)
                            end
                            pcall(function() card_rec.btn:SetTrick(asset, card_rec.is_unlocked, card_rec.back_tex) end)
                        elseif not card_rec.is_unlocked and not Helpers.is_valid(card_rec.back_tex) and (card_rec.back_retry_count or 0) < MAX_BACK_TEX_RETRIES then
                            card_rec.back_retry_count = (card_rec.back_retry_count or 0) + 1
                            local bt = resolve_card_back_texture(entry.tl, pc)
                            if Helpers.is_valid(bt) then
                                card_rec.back_tex = bt
                                pcall(function() card_rec.btn:SetTrick(asset, false, bt) end)
                            end
                        end
                    end

                    if card_rec.popup_open then
                        local popup_hidden = false
                        pcall(function()
                            local popup_r = Helpers.safe_get(entry.tl, "RankPopupOnRight")
                            if Helpers.is_valid(popup_r) then
                                local pv = popup_r:GetVisibility()
                                if pv == 1 or pv == 2 then popup_hidden = true end
                            end
                        end)
                        if not popup_hidden then
                            pcall(function()
                                local dim = Helpers.safe_get(entry.tl, "RankDialogDim")
                                if Helpers.is_valid(dim) then
                                    local dv = dim:GetVisibility()
                                    if dv == 1 or dv == 2 then popup_hidden = true end
                                end
                            end)
                        end
                        if not popup_hidden then
                            pcall(function()
                                local back_btn = Helpers.safe_get(entry.tl, "BackButton")
                                if Helpers.is_valid(back_btn) then
                                    local bnb = Helpers.safe_get(back_btn, "NavButton")
                                    if Helpers.is_valid(bnb) and bnb:IsPressed() == true then
                                        popup_hidden = true
                                    end
                                end
                            end)
                        end
                        if popup_hidden then
                            card_rec.popup_open = false
                        end
                    end

                    -- Vanilla locked cards cannot be opened or read in TrickList; mirror that strictly.
                    if card_rec.is_unlocked then
                        local is_prs = false
                        pcall(function()
                            local nb = Helpers.safe_get(card_rec.btn, "NavButton")
                            if Helpers.is_valid(nb) then
                                is_prs = (nb:IsPressed() == true)
                            end
                        end)
                        if is_prs and not card_rec.prev_pressed then
                            pcall(function()
                                local tl = entry.tl
                                local rank_descs = card_rec.spec.get_rank_texts()
                                local reqs = Config.FALLBACK_RANK_REQ[card_rec.spec.id] or { 1, 13, 25, 37 }
                                local labels = (cur_lang == "en")
                                    and { "Lv. 1", "Lv. 2", "Lv. 3", "MAX" }
                                    or { "ур. 1", "ур. 2", "ур. 3", "ур. MAX" }
                                local cname = I18N.t(card_rec.spec.name_key)
                                local panels = Helpers.array_to_table(Helpers.safe_get(tl, "RightRankPanels"))
                                for i = 1, math.min(4, #panels) do
                                    local p = panels[i]
                                    if Helpers.is_valid(p) then
                                        local rname = string.format("%s %s", cname, labels[i])
                                        local desc = rank_descs[i] or "???"
                                        local req_val = (card_rec.spec.hide_req_below_max and i < 4)
                                            and "???"
                                            or tostring(reqs[i] or 1)
                                        local req_txt = (cur_lang == "en")
                                            and string.format("Required alcohol : %s", req_val)
                                            or string.format("Требуемый уровень опьянения : %s", req_val)
                                        p:SetContent(FText(rname), FText(desc), FText(req_txt), false)
                                    end
                                end
                                local img_l = Helpers.safe_get(tl, "TrickImageOnLeft")
                                local ctex = card_rec.spec.get_tex()
                                if Helpers.is_valid(img_l) and Helpers.is_valid(ctex) then
                                    img_l:SetBrushFromTexture(ctex, true)
                                end
                                local popup_r = Helpers.safe_get(tl, "RankPopupOnRight")
                                local dim = Helpers.safe_get(tl, "RankDialogDim")
                                if Helpers.is_valid(dim) then dim:SetVisibility(0) end
                                if Helpers.is_valid(popup_r) then popup_r:SetVisibility(0) end
                                card_rec.popup_open = true
                            end)
                        end
                        card_rec.prev_pressed = is_prs
                    else
                        card_rec.prev_pressed = false
                    end
                end
            end
            if not any_alive then
                patched_tricklists[nm] = nil
            end
        end
    end
end

local function ensure_tricklist_click_poller()
    if tricklist_click_handle or next(patched_tricklists) == nil then return end
    tricklist_click_handle = LoopInGameThreadWithDelay(50, function()
        if next(patched_tricklists) == nil then
            local h = tricklist_click_handle
            tricklist_click_handle = nil
            if h then pcall(CancelDelayedAction, h) end
            return true
        end
        pcall(sync_patched_tricklists, nil, nil)
        return false
    end)
end

local function poll_trick_list_widgets()
    if not (Config.ADRENALINE_ENABLED or Config.LIVER_SHOT_ENABLED) then return end
    local card_specs = build_tricklist_card_specs()
    if #card_specs == 0 then return end
    local prog = Helpers.get_progress_subsystem()
    if not prog then return end
    local pc = Helpers.get_player_controller()
    if not pc then return end

    tricklist_scan_tick = tricklist_scan_tick + 1

    -- Hook WB_TrickList_C:Construct lazily once loaded so custom cards & dividing frame appear on frame 1
    if not hooked["TrickList_Construct"] then
        try_hook(
            "TrickList_Construct",
            "/Game/Bacchus/Art/UI/GameMenu/WB_TrickList.WB_TrickList_C:Construct",
            function()
                ExecuteInGameThreadAfterFrames(1, function()
                    pcall(poll_trick_list_widgets)
                end)
            end
        )
    end

    local ok_scan, err_scan = pcall(function()
        local lists = FindAllOf("BCS_TrickListWidget") or {}
        if #lists == 0 then
            local alts = FindAllOf("WB_TrickList_C") or {}
            for _, a in ipairs(alts) do lists[#lists + 1] = a end
        end
        local soul_cls = nil
        pcall(function() soul_cls = StaticFindObject("/Script/Bacchus.BCS_SoulTrickResultWidget") end)
        local now = os.clock()
        for _, tl in ipairs(lists) do
            if Helpers.is_valid(tl) then
                local nm = Helpers.safe_name(tl)
                if nm and not nm:find("Default__", 1, true) then
                    local existing = patched_tricklists[nm]
                    local is_soul = (nm:find("SoulTrickResult", 1, true) ~= nil)
                    if not is_soul and Helpers.is_valid(soul_cls) then
                        local ok_isa, isa = pcall(function() return tl:IsA(soul_cls) end)
                        if ok_isa and isa == true then is_soul = true end
                    end
                    local is_plain_tricklist = (not is_soul) and (
                        nm:find("WB_TrickList_C", 1, true) ~= nil or
                        nm:find("BCS_TrickListWidget", 1, true) ~= nil
                    )
                    if not is_plain_tricklist then
                        if not tricklist_diag_logged[nm] then
                            tricklist_diag_logged[nm] = true
                            log(string.format("TrickList skipped (isSoul=%s): %s", tostring(is_soul), nm))
                        end
                    elseif not existing then
                        local att = tricklist_attempts[nm]
                        if not att then
                            att = { count = 0, next_time = 0, gave_up = false }
                            tricklist_attempts[nm] = att
                        end
                        if not att.gave_up and now >= att.next_time then
                            local top_row = Helpers.safe_get(tl, "TopRow")
                            local card_cls = Helpers.safe_get(tl, "CardClass")
                            local wbl = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
                            local child_cnt = -1
                            if Helpers.is_valid(top_row) then
                                pcall(function() child_cnt = top_row:GetChildrenCount() end)
                            end
                            if not tricklist_diag_logged[nm] then
                                tricklist_diag_logged[nm] = true
                                log(string.format("TrickList found: %s | TopRow=%s (children=%d) | CardClass=%s (%s) | wbl=%s",
                                    nm, tostring(Helpers.is_valid(top_row)), child_cnt,
                                    tostring(Helpers.is_valid(card_cls)), tostring(Helpers.safe_name(card_cls)),
                                    tostring(Helpers.is_valid(wbl))))
                            end
                            if Helpers.is_valid(top_row) and Helpers.is_valid(card_cls) and Helpers.is_valid(wbl) then
                                att.count = att.count + 1
                                att.next_time = now + TRICKLIST_RETRY_DELAY_SEC

                                -- Capture Cool Off's slot styling before appending custom cards
                                local ref_slot = nil
                                local ref_pad = nil
                                pcall(function()
                                    local cnt = top_row:GetChildrenCount()
                                    if cnt >= 1 then
                                        local last = top_row:GetChildAt(cnt - 1)
                                        if Helpers.is_valid(last) then
                                            ref_slot = last.Slot
                                            if Helpers.is_valid(ref_slot) then
                                                local rp = ref_slot.Padding
                                                if rp then
                                                    ref_pad = { Left = rp.Left or 0, Top = rp.Top or 0, Right = rp.Right or 0, Bottom = rp.Bottom or 0 }
                                                end
                                            end
                                        end
                                    end
                                end)

                                local injected = {}
                                for _, spec in ipairs(card_specs) do
                                    local asset = spec.get_asset()
                                    local is_ul = (spec.is_unlocked_fn(prog) == true)
                                    local ok_b, btn = pcall(function() return wbl:Create(pc, card_cls, pc) end)
                                    if ok_b and Helpers.is_valid(btn) then
                                        local back_tex, back_src = nil, "unused_unlocked"
                                        if not is_ul then
                                            back_tex, back_src = resolve_card_back_texture(tl, pc)
                                        end
                                        local ok_st, err_st = pcall(function() btn:SetTrick(asset, is_ul, back_tex) end)
                                        pcall(function() btn:SetNew(false) end)

                                        local new_slot = nil
                                        local ok_add, err_add = pcall(function()
                                            if top_row.AddChildToHorizontalBox then
                                                new_slot = top_row:AddChildToHorizontalBox(btn)
                                            else
                                                new_slot = top_row:AddChild(btn)
                                            end
                                        end)
                                        if new_slot and Helpers.is_valid(new_slot) and ref_slot and Helpers.is_valid(ref_slot) then
                                            if ref_pad then
                                                local pad = {
                                                    Left = ref_pad.Left + (spec.extra_left_gap or 0),
                                                    Top = ref_pad.Top,
                                                    Right = ref_pad.Right,
                                                    Bottom = ref_pad.Bottom,
                                                }
                                                pcall(function() new_slot:SetPadding(pad) end)
                                            else
                                                pcall(function() new_slot:SetPadding(ref_slot.Padding) end)
                                            end
                                            pcall(function() new_slot:SetHorizontalAlignment(ref_slot.HorizontalAlignment) end)
                                            pcall(function() new_slot:SetVerticalAlignment(ref_slot.VerticalAlignment) end)
                                            pcall(function() new_slot:SetSize(ref_slot.Size) end)
                                        end
                                        pcall(function() btn:SetVisibility(0) end)
                                        injected[#injected + 1] = {
                                            spec = spec,
                                            btn = btn,
                                            back_tex = back_tex,
                                            back_retry_count = 0,
                                            is_unlocked = is_ul,
                                            popup_open = false,
                                            prev_pressed = false,
                                        }
                                        log(string.format(
                                            "Injected %s (ID=%d) into TrickList TopRow (unlocked=%s, setTrick=%s/%s, add=%s/%s, extraGap=%d, backTex=%s/%s): %s",
                                            spec.key, spec.id, tostring(is_ul),
                                            tostring(ok_st), tostring(err_st),
                                            tostring(ok_add), tostring(err_add),
                                            spec.extra_left_gap or 0,
                                            tostring(Helpers.is_valid(back_tex)), tostring(back_src), nm
                                        ))
                                    else
                                        log(string.format(
                                            "WARN: TrickList Create(CardClass) failed for %s (attempt %d/%d): ok_b=%s val=%s",
                                            spec.key, att.count, MAX_TRICKLIST_ATTEMPTS, tostring(ok_b), tostring(btn)
                                        ))
                                    end
                                end

                                if #injected > 0 then
                                    local frame_ui = attach_tricklist_std_frame(tl, top_row, pc)
                                    patched_tricklists[nm] = {
                                        tl = tl,
                                        cards = injected,
                                        frame_ui = frame_ui,
                                    }
                                    ensure_tricklist_click_poller()
                                elseif att.count >= MAX_TRICKLIST_ATTEMPTS then
                                    att.gave_up = true
                                    log(string.format("WARN: TrickList Create retries exhausted (%d) for: %s", att.count, nm))
                                end
                            end
                        end
                    end
                end
            end
        end
    end)
    if not ok_scan then
        log("WARN: poll_trick_list_widgets scan error: " .. tostring(err_scan))
    end

    sync_patched_tricklists(pc, prog)
    ensure_tricklist_click_poller()
end

local function is_allowed_now_cached()
    if not Config.CUSTOM_CARDS_ENABLED then return false end
    if not Config.HARD_MODE_ONLY then return true end
    if not (cached_prog_sub and Helpers.is_valid(cached_prog_sub)) then
        cached_prog_sub = Helpers.get_progress_subsystem()
    end
    if not cached_prog_sub then return false end
    local ok, diff = pcall(function() return cached_prog_sub:GetDifficulty() end)
    return ok and diff == 1
end

local function get_sc_sub_cached()
    if cached_sc_sub and Helpers.is_valid(cached_sc_sub) then
        return cached_sc_sub
    end
    cached_sc_sub = Helpers.get_status_check_subsystem()
    return cached_sc_sub
end

local function poll_status_check()
    if not is_allowed_now_cached() then return end
    local sub = get_sc_sub_cached()
    if not sub then
        last_status_open = false
        return
    end
    local is_open = (Helpers.safe_get(sub, function(o) return o:IsStatusCheckOpen() end) == true)
    if not is_open then
        local scr = Helpers.safe_get(sub, "Screen")
        if Helpers.is_valid(scr) then
            is_open = true
        end
    end
    if is_open and not last_status_open then
        last_status_open = true
        local tag = "status_check"
        local scr = Helpers.safe_get(sub, "Screen")
        if Helpers.is_valid(scr) then
            local sn = Helpers.safe_name(scr)
            if sn:find("HandCheck", 1, true) then
                tag = "hand_check"
            end
        end
        CustomCards.open_fam_hand(tag, false)
    elseif not is_open and last_status_open then
        last_status_open = false
        UIHooks.emit("fam_hand_closed", { reason = "status_check_closed" })
    end
end

local function unwrap_param(p)
    if type(p) == "userdata" then
        local ok, inner = pcall(function() return p:get() end)
        if ok and inner ~= nil then return inner end
    end
    return p
end

-- Register a custom card to compete in the standard turn-end draw pool (UBCS_DrinkDataAsset:GetAdditionalSkillRandom).
-- Spec: { id=int, name=string, weight=number|nil, is_enabled=fn()->bool, is_unlocked=fn(prog)->bool, get_asset=fn()->asset }
function CustomCards.register_standard_draw_card(spec)
    if type(spec) ~= "table" or spec.id == nil or type(spec.get_asset) ~= "function" then
        return false, "invalid standard_draw_card spec"
    end
    local entry = {
        id = spec.id,
        name = tostring(spec.name or ("Card_" .. tostring(spec.id))),
        weight = spec.weight,
        is_enabled = (type(spec.is_enabled) == "function") and spec.is_enabled or function() return true end,
        is_unlocked = (type(spec.is_unlocked) == "function") and spec.is_unlocked or function() return true end,
        get_asset = spec.get_asset,
    }
    for i, existing in ipairs(CustomCards.standard_draw_pool) do
        if existing.id == entry.id then
            CustomCards.standard_draw_pool[i] = entry
            return true, "replaced"
        end
    end
    CustomCards.standard_draw_pool[#CustomCards.standard_draw_pool + 1] = entry
    return true, "registered"
end

-- Register a custom card that randomly replaces a drink's AdditionalSpecialSkill (e.g. Doping -> Liver Shot).
-- Spec: { id=int, name=string, target_skill_id=int, chance=number (0..1), is_enabled=fn()->bool, is_unlocked=fn(prog)->bool, get_asset=fn()->asset }
function CustomCards.register_special_draw_replacement(spec)
    if type(spec) ~= "table" or spec.id == nil or spec.target_skill_id == nil or type(spec.get_asset) ~= "function" then
        return false, "invalid special_draw_replacement spec"
    end
    local entry = {
        id = spec.id,
        name = tostring(spec.name or ("SpecialRep_" .. tostring(spec.id))),
        target_skill_id = spec.target_skill_id,
        chance = tonumber(spec.chance) or 0,
        is_enabled = (type(spec.is_enabled) == "function") and spec.is_enabled or function() return true end,
        is_unlocked = (type(spec.is_unlocked) == "function") and spec.is_unlocked or function() return true end,
        get_asset = spec.get_asset,
    }
    for i, existing in ipairs(CustomCards.special_draw_replacements) do
        if existing.id == entry.id then
            CustomCards.special_draw_replacements[i] = entry
            return true, "replaced"
        end
    end
    CustomCards.special_draw_replacements[#CustomCards.special_draw_replacements + 1] = entry
    return true, "registered"
end

local function maybe_replace_drink_special_skill(drink, prog)
    if not Helpers.is_valid(drink) then return end
    local dkey = object_key(drink) or tostring(drink)
    -- Restore any previous pending swap on this exact drink first
    local prev = pending_special_restores[dkey]
    if prev and Helpers.is_valid(prev.drink) then
        pcall(function() prev.drink.AdditionalSpecialSkill = prev.orig end)
        pending_special_restores[dkey] = nil
    end

    local orig_sp = Helpers.safe_get(drink, "AdditionalSpecialSkill")
    if not Helpers.is_valid(orig_sp) then return end
    local orig_sid = tonumber(Helpers.safe_get(orig_sp, "SkillItemID")) or -1
    if orig_sid < 0 then return end

    local drink_id = tonumber(Helpers.safe_get(drink, "DrinkID")) or -1
    for _, rep in ipairs(CustomCards.special_draw_replacements) do
        if rep.target_skill_id == orig_sid and rep.chance > 0 then
            local en_ok, en_val = pcall(rep.is_enabled)
            local ul_ok, ul_val = pcall(rep.is_unlocked, prog)
            local ga_ok, asset = pcall(rep.get_asset)
            if en_ok and en_val ~= false and ul_ok and ul_val == true and ga_ok and Helpers.is_valid(asset) then
                local roll = math.random()
                if roll < rep.chance then
                    local ok_sw, err_sw = pcall(function() drink.AdditionalSpecialSkill = asset end)
                    if ok_sw then
                        pending_special_restores[dkey] = { drink = drink, orig = orig_sp }
                        ExecuteInGameThreadAfterFrames(1, function()
                            pcall(restore_pending_special_skills, "frame1")
                        end)
                        log(string.format("[DRAW-POOL] SpecialSkill(DrinkID=%d, origID=%d) -> REPLACED with %s (ID=%d) (roll=%.3f < %.2f)",
                            drink_id, orig_sid, rep.name, tonumber(rep.id) or -1, roll, rep.chance))
                        return
                    else
                        log(string.format("WARN: SpecialSkill swap failed for DrinkID=%d: %s", drink_id, tostring(err_sw)))
                    end
                else
                    log(string.format("[DRAW-POOL] SpecialSkill(DrinkID=%d, origID=%d) -> kept vanilla (roll=%.3f >= %.2f)",
                        drink_id, orig_sid, roll, rep.chance))
                end
            end
        end
    end
end

local function on_drink_get_additional_skill_random_post(self_param, world_ctx_param)
    draw_card_random_calls = draw_card_random_calls + 1

    local allowed, deny_reason = is_allowed_now()
    if not allowed then
        if not draw_pool_skip_logged then
            draw_pool_skip_logged = true
            log(string.format("[DRAW-POOL] GetAdditionalSkillRandom skipped (%s)", tostring(deny_reason)))
        end
        return nil
    end

    local drink = unwrap_param(self_param)
    local wctx = unwrap_param(world_ctx_param)
    if not Helpers.is_valid(drink) then
        return nil
    end

    -- Guard against non-player callers (Femme/Bartender uses her own deck, guard just in case).
    if Helpers.is_valid(wctx) then
        local wn = string.lower(Helpers.safe_name(wctx))
        if wn:find("bartender", 1, true) or wn:find("fam", 1, true) then
            return nil
        end
    end

    local prog = Helpers.get_progress_subsystem()
    -- Check special-card replacement (e.g. 10% Doping -> Liver Shot) independently of the standard-card roll
    pcall(maybe_replace_drink_special_skill, drink, prog)

    local skills = Helpers.array_to_table(Helpers.safe_get(drink, "AdditionalSkills"))
    if #skills == 0 then
        -- Water / drinks with no standard card slot must never be overridden.
        return nil
    end

    local vanilla_w = 0
    local valid_van = 0
    for _, ws in ipairs(skills) do
        local ok_w, wv = pcall(function() return tonumber(ws.Weight) end)
        if ok_w and wv and wv > 0 then
            vanilla_w = vanilla_w + wv
            valid_van = valid_van + 1
        end
    end
    if vanilla_w <= 0 then
        vanilla_w = #skills * 100
        valid_van = #skills
    end

    local eligible = {}
    local custom_w = 0
    for _, entry in ipairs(CustomCards.standard_draw_pool) do
        local en_ok, en_val = pcall(entry.is_enabled)
        if en_ok and en_val ~= false then
            local ul_ok, ul_val = pcall(entry.is_unlocked, prog)
            if ul_ok and ul_val == true then
                local ga_ok, asset = pcall(entry.get_asset)
                if ga_ok and Helpers.is_valid(asset) then
                    local w = (type(entry.weight) == "number" and entry.weight > 0)
                        and entry.weight
                        or (vanilla_w / math.max(1, valid_van))
                    custom_w = custom_w + w
                    eligible[#eligible + 1] = {
                        entry = entry,
                        asset = asset,
                        weight = w,
                    }
                end
            end
        end
    end

    if #eligible == 0 then
        return nil
    end

    local total_w = vanilla_w + custom_w
    local r = math.random() * total_w
    local drink_id = tonumber(Helpers.safe_get(drink, "DrinkID")) or -1
    local has_sp = Helpers.is_valid(Helpers.safe_get(drink, "AdditionalSpecialSkill"))

    if r < vanilla_w then
        log(string.format("[DRAW-POOL] GetAdditionalSkillRandom(DrinkID=%d, hasSp=%s, inDraw=%s) -> vanilla (roll=%.1f/%.1f, vanW=%d, cusW=%.1f)",
            drink_id, tostring(has_sp), tostring(in_draw_card_state), r, total_w, vanilla_w, custom_w))
        return nil
    end

    local target = r - vanilla_w
    local acc = 0
    local chosen = eligible[#eligible]
    for _, cand in ipairs(eligible) do
        acc = acc + cand.weight
        if acc >= target then
            chosen = cand
            break
        end
    end

    log(string.format("[DRAW-POOL] GetAdditionalSkillRandom(DrinkID=%d, hasSp=%s, inDraw=%s) -> OVERRIDE %s (ID=%d) (roll=%.1f/%.1f, vanW=%d, cusW=%.1f)",
        drink_id, tostring(has_sp), tostring(in_draw_card_state),
        chosen.entry.name, tonumber(chosen.entry.id) or -1, r, total_w, vanilla_w, custom_w))
    return chosen.asset
end

local function attach_draw_pool_hooks()
    try_hook(
        "Drink_GetAdditionalSkillRandom",
        "/Script/Bacchus.BCS_DrinkDataAsset:GetAdditionalSkillRandom",
        function() end,
        on_drink_get_additional_skill_random_post
    )
    try_hook(
        "Drink_GetAdditionalSkills",
        "/Script/Bacchus.BCS_DrinkDataAsset:GetAdditionalSkills",
        function(self_param)
            if not in_draw_card_state then return end
            local drink = unwrap_param(self_param)
            local drink_id = Helpers.is_valid(drink) and (tonumber(Helpers.safe_get(drink, "DrinkID")) or -1) or -1
            log(string.format("[DRAW-POOL] Drink::GetAdditionalSkills called (DrinkID=%d)", drink_id))
        end
    )
    try_hook(
        "DrawCard_Activate",
        "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_DrawCard.GA_MainGameState_DrawCard_C:K2_ActivateAbility",
        function()
            in_draw_card_state = true
            draw_card_started_at = os.clock()
            draw_card_random_calls = 0
            pcall(restore_pending_special_skills, "DrawCard_Activate")
            log("[DRAW-POOL] DrawCard::Activate")
        end
    )
    try_hook(
        "DrawCard_End",
        "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_DrawCard.GA_MainGameState_DrawCard_C:K2_OnEndAbility",
        function()
            in_draw_card_state = false
            pcall(restore_pending_special_skills, "DrawCard_End")
        end
    )
    try_hook(
        "DrawCard_OnDrawed",
        "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_DrawCard.GA_MainGameState_DrawCard_C:On Drawed",
        function(self_param)
            local ab = unwrap_param(self_param)
            local ids = {}
            if Helpers.is_valid(ab) then
                local items = Helpers.array_to_table(Helpers.safe_get(ab, "Skill Item Datas"))
                for _, item in ipairs(items) do
                    if Helpers.is_valid(item) then
                        ids[#ids + 1] = tostring(tonumber(Helpers.safe_get(item, "SkillItemID")) or -1)
                    else
                        ids[#ids + 1] = "nil"
                    end
                end
            end
            log(string.format("[DRAW-POOL] DrawCard::OnDrawed randomCalls=%d SkillItemDatas=[%s]",
                draw_card_random_calls, table.concat(ids, ",")))
        end
    )
end

function CustomCards.init()
    if initialized then return end
    initialized = true

    -- Register Adrenaline into the reusable standard turn-end draw pool
    CustomCards.register_standard_draw_card({
        id = Config.SKILL_IDS.ADRENALINE,
        name = "Adrenaline",
        weight = Config.ADRENALINE_DRAW_WEIGHT,
        is_enabled = function() return Config.ADRENALINE_ENABLED == true end,
        is_unlocked = function(prog)
            local ok = CustomCards.is_adrenaline_unlocked(prog)
            return ok == true
        end,
        get_asset = function() return adrenaline_asset end,
    })

    -- Register Liver Shot (ID=302): 10% chance to replace Doping (ID=7) when drawn
    CustomCards.register_special_draw_replacement({
        id = Config.SKILL_IDS.LIVER_SHOT,
        name = "Liver Shot",
        target_skill_id = Config.SKILL_IDS.DOPING or 7,
        chance = Config.LIVER_SHOT_REPLACE_CHANCE or 0.10,
        is_enabled = function() return Config.LIVER_SHOT_ENABLED == true end,
        is_unlocked = function(prog)
            local ok = CustomCards.is_liver_shot_unlocked(prog)
            return ok == true
        end,
        get_asset = function() return liver_shot_asset end,
    })

    -- Execute Liver Shot when played from player's hand
    UIHooks.subscribe("player_liver_shot_played", function()
        ExecuteInGameThreadAfterFrames(1, function()
            local p = Helpers.get_drinker("player")
            local st = p and Helpers.safe_get(p, "DrinkerStatus") or nil
            local alc = st and (tonumber(Helpers.safe_get(st, "AlcoholCurrent")) or 0) or 0
            local reqs = Config.FALLBACK_RANK_REQ[Config.SKILL_IDS.LIVER_SHOT] or { 1, 13, 25, 37 }
            local rank = 1
            if alc >= (reqs[4] or 37) then
                rank = 4
            elseif alc >= (reqs[3] or 25) then
                rank = 3
            elseif alc >= (reqs[2] or 13) then
                rank = 2
            end
            log(string.format("Liver Shot executed at alcohol=%d -> rank=%d", alc, rank))
            pcall(CustomCards.play_badbuzz, rank)
        end)
    end)

    attach_draw_pool_hooks()

    try_hook(
        "StatusCheck_OpenStatus",
        "/Script/Bacchus.BCS_StatusCheckSubsystem:OpenStatusCheck",
        function() end,
        function()
            last_status_open = true
            CustomCards.open_fam_hand("status_check", false)
        end
    )
    try_hook(
        "StatusCheck_OpenHand",
        "/Script/Bacchus.BCS_StatusCheckSubsystem:OpenHandCheck",
        function() end,
        function()
            last_status_open = true
            CustomCards.open_fam_hand("hand_check", false)
        end
    )
    try_hook(
        "StatusCheck_Close",
        "/Script/Bacchus.BCS_StatusCheckSubsystem:CloseStatusCheck",
        function() end,
        function()
            last_status_open = false
            if is_allowed_now() then
                UIHooks.emit("fam_hand_closed", { reason = "status_check_closed" })
            end
        end
    )

    -- Clear cached subsystems on level travel / restart and re-ensure custom card registration
    pcall(function()
        RegisterHook("/Script/Engine.PlayerController:ClientRestart", function()
            clear_caches()
            ExecuteInGameThreadWithDelay(600, function()
                pcall(CustomCards.ensure_adrenaline_registered, "ClientRestart")
                pcall(CustomCards.ensure_liver_shot_registered, "ClientRestart")
            end)
        end)
    end)

    -- Initial registration attempt
    ExecuteInGameThreadWithDelay(300, function()
        pcall(CustomCards.ensure_adrenaline_registered, "init_delay")
        pcall(CustomCards.ensure_liver_shot_registered, "init_delay")
    end)

    -- Pure GameThread fallback edge-detector (NO LoopAsync / NO m_async_lua race!)
    local sync_tick = 0
    LoopInGameThreadWithDelay(250, function()
        sync_tick = sync_tick + 1
        if Config.ADRENALINE_ENABLED or Config.LIVER_SHOT_ENABLED then
            if not (hooked["Drink_GetAdditionalSkillRandom"]
                and hooked["Drink_GetAdditionalSkills"]
                and hooked["DrawCard_Activate"]
                and hooked["DrawCard_End"]
                and hooked["DrawCard_OnDrawed"]) then
                pcall(attach_draw_pool_hooks)
            end
            local need_adren = Config.ADRENALINE_ENABLED and not (adrenaline_asset and Helpers.is_valid(adrenaline_asset))
            local need_liver = Config.LIVER_SHOT_ENABLED and not (liver_shot_asset and Helpers.is_valid(liver_shot_asset))
            if need_adren or need_liver or (sync_tick % 8 == 0) then
                if Config.ADRENALINE_ENABLED then
                    pcall(CustomCards.ensure_adrenaline_registered, "poller")
                    pcall(patch_soul_dareka03_description, "poller")
                end
                if Config.LIVER_SHOT_ENABLED then
                    pcall(CustomCards.ensure_liver_shot_registered, "poller")
                    pcall(patch_soul_gluttony04_description, "poller")
                end
            end
            pcall(poll_trick_list_widgets)
        end
        pcall(poll_status_check)
        return false
    end)

    log("Step 2C CustomCards initialized (StatusCheck hooks + poller + Adrenaline ID=301 + Liver Shot ID=302).")
end

return CustomCards
