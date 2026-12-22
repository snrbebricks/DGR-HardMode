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

function CustomCards.set_logger(fn)
    logger_fn = fn
end

local function log(msg)
    local s = "[CUSTOM-CARD] " .. tostring(msg)
    Helpers.log(s)
    if logger_fn then
        pcall(logger_fn, s)
    end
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
    local ok_add, add_err = FamHand.add_card(debuff_id, 1, true, {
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
    for _, k in ipairs({ "StatusCheck_OpenStatus", "StatusCheck_OpenHand", "StatusCheck_Close" }) do
        lines[#lines + 1] = string.format("  %s = %s", k, tostring(hooked[k] == true))
    end
    lines[#lines + 1] = string.format("  StatusCheck_Poller = active (open=%s)", tostring(last_status_open))
    return lines
end

local function clear_caches()
    cached_sc_sub = nil
    cached_prog_sub = nil
    last_status_open = false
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

function CustomCards.init()
    if initialized then return end
    initialized = true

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

    -- Clear cached subsystems on level travel / restart
    pcall(function()
        RegisterHook("/Script/Engine.PlayerController:ClientRestart", function()
            clear_caches()
        end)
    end)

    -- Pure GameThread fallback edge-detector (NO LoopAsync / NO m_async_lua race!)
    LoopInGameThreadWithDelay(250, function()
        pcall(poll_status_check)
        return false
    end)

    log("Step 2C CustomCards initialized (StatusCheck hooks + poller + play_badbuzz / play_adrenaline skeleton).")
end

return CustomCards
