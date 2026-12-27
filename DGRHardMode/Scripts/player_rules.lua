-- DGR-HardMode Step 2A: Symmetric player-side trick restrictions (Hard mode only)
-- Enforces TZ v1.0 §2:
--   - 2-turn cooldown on Double-Fist (2), Demon's Blessing (4), Bell of Confusion (5)
--   - Global cap: MAX_TRICKS_PER_TURN = 3 tricks per turn
--   - Per-turn limits: Heaven or Hell (8) <= 2, Demon's Blessing (4) <= 1
--   - Block Double-Fist (2) and Bell of Confusion (5) when unselected glasses <= 1
-- Uses native SetSkillItemsSealed() and only unseals cards sealed by this mod
-- so vanilla Fam rules (e.g. SealRandomTricks) are never cleared accidentally.
-- Rule: All technical output is strictly EN.
local Config = require("config")
local Helpers = require("helpers")
local UIHooks = require("ui_hooks")

local PlayerRules = {}

PlayerRules.round_number = 0
PlayerRules.turn_seq = 0
PlayerRules.cooldowns = {}          -- [skill_id] = earliest_turn_playable (turn_seq + cd + 1)
PlayerRules.used_this_turn = {}     -- [skill_id] = count
PlayerRules.total_used_this_turn = 0
PlayerRules.sealed_by_mod = {}      -- [card_fullname] = { id = int, reason = string }
PlayerRules.last_trick_snapshot = nil -- snapshot for rollback on CancelCurrentTrickUse / OnTrickUseCanceled
PlayerRules.last_notify_sig = ""
PlayerRules.last_notify_time = -1.0

local logger_fn = nil
local glass_locked_fn = nil
local hooked = {}
local bp_hook_targets = {}
local initialized = false
local native_hooks_registered = false
local all_bp_hooked = false

function PlayerRules.set_logger(fn)
    logger_fn = fn
end

function PlayerRules.set_glass_locked_fn(fn)
    glass_locked_fn = fn
end

local function log(msg)
    local s = "[PLAYER-RULES] " .. tostring(msg)
    Helpers.log(s)
    if logger_fn then
        pcall(logger_fn, s)
    end
end

local function skill_name(skill_id)
    return Config.SKILL_NAMES[skill_id] or ("Skill#" .. tostring(skill_id))
end

local function unwrap_val(v)
    if type(v) == "userdata" then
        local ok, inner = pcall(function() return v:get() end)
        if ok then return inner end
    end
    return v
end

local function is_allowed_now()
    if not Config.PLAYER_RULES_ENABLED then return false, "PLAYER_RULES_ENABLED=false" end
    if Config.HARD_MODE_ONLY and not Helpers.is_hard_mode_active() then
        return false, "not Hard difficulty"
    end
    return true, "ok"
end

local function get_unselected_glass_count(sub)
    if not sub then return nil, 0 end
    local gph = Helpers.safe_get(sub, "GlassPlacementHandler")
    if not Helpers.is_valid(gph) then return nil, 0 end
    local all = Helpers.array_to_table(Helpers.safe_get(gph, "GlassesOnBoard"))
    local total = 0
    local unselected = 0
    for _, g in ipairs(all) do
        if Helpers.is_valid(g) then
            total = total + 1
            local sel = Helpers.safe_get(g, "SelectedBy")
            local locked = glass_locked_fn and glass_locked_fn(g) or false
            if not Helpers.is_valid(sel) and not locked then
                unselected = unselected + 1
            end
        end
    end
    if total == 0 then
        return nil, 0
    end
    return unselected, total
end

local function get_player_hand()
    local prog = Helpers.get_progress_subsystem()
    if not prog then return {} end
    local raw = Helpers.array_to_table(Helpers.safe_get(prog, "CurrentSkillItems"))
    local out = {}
    for _, item in ipairs(raw) do
        if Helpers.is_valid(item) then
            out[#out + 1] = item
        end
    end
    return out
end

local function apply_seal_batch(sub, items, b_sealed)
    if #items == 0 then return true, "none" end
    local ok, err = pcall(function()
        sub:SetSkillItemsSealed(items, b_sealed)
    end)
    if ok then
        return true, "native"
    end

    -- Fallback: mutate bIsSealed directly and nudge skill card actors
    local changed = 0
    for _, it in ipairs(items) do
        local s_ok = pcall(function()
            it.bIsSealed = b_sealed
        end)
        if s_ok then
            changed = changed + 1
        end
    end
    pcall(function()
        local actors = FindAllOf("BCS_SkillItemActor") or {}
        for _, a in ipairs(actors) do
            if Helpers.is_valid(a) then
                pcall(function() a:HandleTrickUseConditionChanged() end)
            end
        end
    end)
    return (changed == #items), string.format("fallback(%d/%d) native_err=%s", changed, #items, tostring(err))
end

function PlayerRules.is_skill_blocked(skill_id, unselected_count)
    local id = tonumber(skill_id)
    if not id then return false, "invalid id" end
    if Config.PASSIVE_ALCOHOL_OFFSETS[id] then return false, "passive" end

    local max_tricks = Config.MAX_TRICKS_PER_TURN
    if max_tricks and PlayerRules.total_used_this_turn >= max_tricks then
        return true, string.format("turn trick cap %d/%d reached", PlayerRules.total_used_this_turn, max_tricks)
    end

    local unlock_turn = PlayerRules.cooldowns[id]
    if unlock_turn and PlayerRules.turn_seq < unlock_turn then
        return true, string.format("cooldown until turn #%d", unlock_turn)
    end

    local limit = Config.PER_TURN_LIMITS[id]
    if limit and (PlayerRules.used_this_turn[id] or 0) >= limit then
        return true, string.format("per-turn limit %d reached", limit)
    end

    local S = Config.SKILL_IDS
    if unselected_count ~= nil and unselected_count <= 1 then
        if id == S.DOUBLE_FIST or id == S.BELL_OF_CONFUSION then
            return true, "blocked at <=1 unselected glass"
        end
    end

    return false, "ok"
end

function PlayerRules.clear_mod_seals(reason)
    local sub = Helpers.get_main_game_subsystem()
    local hand = get_player_hand()
    local to_unseal = {}
    for _, item in ipairs(hand) do
        local key = Helpers.safe_name(item)
        if PlayerRules.sealed_by_mod[key] then
            to_unseal[#to_unseal + 1] = item
        end
    end
    if sub and #to_unseal > 0 then
        local ok, mode = apply_seal_batch(sub, to_unseal, false)
        log(string.format("Cleared %d mod seal(s) [%s] (ok=%s, %s).",
            #to_unseal, tostring(reason or "manual"), tostring(ok), mode))
    end
    PlayerRules.sealed_by_mod = {}
end

function PlayerRules.reset_match(reason)
    PlayerRules.clear_mod_seals(reason or "reset_match")
    PlayerRules.round_number = 0
    PlayerRules.turn_seq = 0
    PlayerRules.cooldowns = {}
    PlayerRules.used_this_turn = {}
    PlayerRules.total_used_this_turn = 0
    PlayerRules.last_trick_snapshot = nil
    PlayerRules.last_notify_sig = ""
    PlayerRules.last_notify_time = -1.0
    log("Match state reset (" .. tostring(reason or "manual") .. ").")
end

function PlayerRules.sync_round_state(sub)
    if not sub then sub = Helpers.get_main_game_subsystem() end
    if not sub then return PlayerRules.round_number end
    local rnd = tonumber(Helpers.safe_get(sub, function(o) return o:GetCurrentRoundNumber() end))
    if not rnd or rnd <= 0 then
        local prog = Helpers.get_progress_subsystem()
        rnd = tonumber(Helpers.safe_get(prog, function(o) return o:GetCurrentRoundIndex() end)) or 1
    end
    if rnd < PlayerRules.round_number then
        PlayerRules.reset_match("new_match_round_dropped")
    end
    if rnd ~= PlayerRules.round_number then
        PlayerRules.round_number = rnd
        PlayerRules.used_this_turn = {}
        PlayerRules.total_used_this_turn = 0
        log(string.format("Round %d started: cleared per-turn counters (cooldowns are turn-based).", rnd))
    end
    return rnd
end

function PlayerRules.on_new_turn()
    local sub = Helpers.get_main_game_subsystem()
    if sub then PlayerRules.sync_round_state(sub) end
    PlayerRules.turn_seq = PlayerRules.turn_seq + 1
    PlayerRules.used_this_turn = {}
    PlayerRules.total_used_this_turn = 0
    PlayerRules.last_trick_snapshot = nil
    local expired = {}
    for id, unlock_turn in pairs(PlayerRules.cooldowns) do
        if PlayerRules.turn_seq >= unlock_turn then
            PlayerRules.cooldowns[id] = nil
            expired[#expired + 1] = skill_name(id)
        end
    end
    local exp_str = (#expired > 0) and (" | expired cooldowns: " .. table.concat(expired, ", ")) or ""
    log(string.format("Turn #%d (Round %d) started: reset player per-turn trick counters%s.",
        PlayerRules.turn_seq, PlayerRules.round_number, exp_str))
    PlayerRules.refresh_seals("ShuffleDrinksOnBoard")
end

function PlayerRules.refresh_seals(reason)
    local sub = Helpers.get_main_game_subsystem()
    if not sub then return false, "MainGameSubsystem unavailable" end

    local allowed, why = is_allowed_now()
    if not allowed then
        if next(PlayerRules.sealed_by_mod) ~= nil then
            PlayerRules.clear_mod_seals(why)
        end
        return false, why
    end

    PlayerRules.sync_round_state(sub)

    local unselected_cnt, total_cnt = get_unselected_glass_count(sub)
    local hand = get_player_hand()
    local alive_keys = {}
    local to_seal = {}
    local to_unseal = {}
    local sealed_meta = {}
    local unsealed_meta = {}

    for _, item in ipairs(hand) do
        local key = Helpers.safe_name(item)
        alive_keys[key] = true
        local id = tonumber(Helpers.safe_get(item, "SkillItemID"))
        local cur_sealed = (Helpers.safe_get(item, "bIsSealed") == true)
        local blocked, block_reason = PlayerRules.is_skill_blocked(id, unselected_cnt)

        if blocked then
            if not cur_sealed then
                to_seal[#to_seal + 1] = item
                sealed_meta[#sealed_meta + 1] = { key = key, id = id, reason = block_reason }
            elseif PlayerRules.sealed_by_mod[key] then
                PlayerRules.sealed_by_mod[key].reason = block_reason
            end
        else
            local mod_entry = PlayerRules.sealed_by_mod[key]
            if mod_entry then
                -- Don't drop a <=1-glass seal during a transient total==0 UI frame
                if unselected_cnt == nil and mod_entry.reason == "blocked at <=1 unselected glass" then
                    -- keep sealed until board count is visible again
                else
                    if cur_sealed then
                        to_unseal[#to_unseal + 1] = item
                        unsealed_meta[#unsealed_meta + 1] = { key = key, id = id }
                    end
                    PlayerRules.sealed_by_mod[key] = nil
                end
            end
        end
    end

    -- Prune keys for cards no longer in player's hand
    for k in pairs(PlayerRules.sealed_by_mod) do
        if not alive_keys[k] then
            PlayerRules.sealed_by_mod[k] = nil
        end
    end

    if #to_seal > 0 then
        local ok, mode = apply_seal_batch(sub, to_seal, true)
        if ok then
            for _, m in ipairs(sealed_meta) do
                PlayerRules.sealed_by_mod[m.key] = { id = m.id, reason = m.reason }
                log(string.format("SEAL %s (ID=%d) [%s] reason=%s (mode=%s, freeGlasses=%s/%d)",
                    skill_name(m.id), m.id, tostring(reason), m.reason, mode,
                    tostring(unselected_cnt), total_cnt))
                UIHooks.emit("player_card_sealed", {
                    skill_id = m.id,
                    skill_name = skill_name(m.id),
                    reason = m.reason,
                })
            end
        else
            log(string.format("ERR: Failed to seal %d card(s) [%s] (%s)", #to_seal, tostring(reason), mode))
        end
    end

    if #to_unseal > 0 then
        local ok, mode = apply_seal_batch(sub, to_unseal, false)
        if ok then
            for _, m in ipairs(unsealed_meta) do
                log(string.format("UNSEAL %s (ID=%d) [%s] (mode=%s, freeGlasses=%s/%d)",
                    skill_name(m.id), m.id, tostring(reason), mode,
                    tostring(unselected_cnt), total_cnt))
                UIHooks.emit("player_card_unsealed", {
                    skill_id = m.id,
                    skill_name = skill_name(m.id),
                })
            end
        else
            log(string.format("ERR: Failed to unseal %d card(s) [%s] (%s)", #to_unseal, tostring(reason), mode))
        end
    end

    return true, string.format("sealed=%d unsealed=%d", #to_seal, #to_unseal)
end

local function on_notify_trick_used(item_param)
    local allowed = is_allowed_now()
    if not allowed then return end

    local sub = Helpers.get_main_game_subsystem()
    if sub then PlayerRules.sync_round_state(sub) end

    local item = unwrap_val(item_param)
    if not Helpers.is_valid(item) then
        log("NotifyTrickUsed fired with invalid SkillItem.")
        return
    end

    local id = tonumber(Helpers.safe_get(item, "SkillItemID"))
    if not id then
        log("NotifyTrickUsed fired with missing SkillItemID: " .. Helpers.safe_name(item))
        return
    end

    local now = os.clock()
    local sig = tostring(PlayerRules.turn_seq) .. ":" .. Helpers.safe_name(item)
    if sig == PlayerRules.last_notify_sig and PlayerRules.last_notify_time >= 0 and (now - PlayerRules.last_notify_time) < 0.15 then
        log(string.format("Ignored duplicate NotifyTrickUsed for %s (%.2fs)", skill_name(id), now - PlayerRules.last_notify_time))
        return
    end
    PlayerRules.last_notify_sig = sig
    PlayerRules.last_notify_time = now

    local sname = skill_name(id)

    -- Save snapshot before mutating state so CancelCurrentTrickUse / OnTrickUseCanceled
    -- can cleanly roll back premature NotifyTrickUsed calls.
    PlayerRules.last_trick_snapshot = {
        id = id,
        skill_name = sname,
        item_key = Helpers.safe_name(item),
        turn_seq = PlayerRules.turn_seq,
        round_number = PlayerRules.round_number,
        prev_card_count = PlayerRules.used_this_turn[id] or 0,
        prev_total = PlayerRules.total_used_this_turn,
        prev_cooldown = PlayerRules.cooldowns[id],
        rolled_back = false,
    }

    local count = (PlayerRules.used_this_turn[id] or 0) + 1
    PlayerRules.used_this_turn[id] = count
    PlayerRules.total_used_this_turn = PlayerRules.total_used_this_turn + 1

    log(string.format("USED %s (ID=%d) | Round=%d Turn#%d | card_used=%d | total=%d/%d",
        sname, id, PlayerRules.round_number, PlayerRules.turn_seq, count,
        PlayerRules.total_used_this_turn, Config.MAX_TRICKS_PER_TURN or 0))

    UIHooks.emit("player_trick_used", {
        skill_id = id,
        skill_name = sname,
        round = PlayerRules.round_number,
        turn_seq = PlayerRules.turn_seq,
        used_this_turn = count,
        total_used_this_turn = PlayerRules.total_used_this_turn,
    })

    if id == Config.SKILL_IDS.ADRENALINE then
        log("ADRENALINE played -> emitting player_adrenaline_played.")
        UIHooks.emit("player_adrenaline_played", {
            skill_id = id,
            round = PlayerRules.round_number,
            turn_seq = PlayerRules.turn_seq,
        })
    elseif id == Config.SKILL_IDS.LIVER_SHOT then
        log("LIVER_SHOT played -> emitting player_liver_shot_played.")
        UIHooks.emit("player_liver_shot_played", {
            skill_id = id,
            round = PlayerRules.round_number,
            turn_seq = PlayerRules.turn_seq,
        })
    end

    local cd = Config.COOLDOWN_TURNS[id]
    if cd and cd > 0 then
        local unlock_turn = PlayerRules.turn_seq + cd + 1
        PlayerRules.cooldowns[id] = unlock_turn
        log(string.format("%s (ID=%d) put on cooldown until turn #%d (%d turn(s)).", sname, id, unlock_turn, cd))
        UIHooks.emit("player_cooldown_set", {
            skill_id = id,
            skill_name = sname,
            unlock_turn = unlock_turn,
        })
    end

    PlayerRules.refresh_seals("NotifyTrickUsed")
    ExecuteInGameThreadWithDelay(200, function()
        PlayerRules.refresh_seals("NotifyTrickUsed+200ms")
    end)
end

function PlayerRules.rollback_last_trick(reason)
    local snap = PlayerRules.last_trick_snapshot
    if not snap or snap.rolled_back then
        log(string.format("Trick canceled [%s] (no pending trick snapshot to roll back).", tostring(reason)))
        PlayerRules.refresh_seals("cancel_noop:" .. tostring(reason))
        return false
    end
    if snap.turn_seq ~= PlayerRules.turn_seq then
        log(string.format("Trick canceled [%s] (snapshot from stale Turn#%d, current Turn#%d).",
            tostring(reason), snap.turn_seq, PlayerRules.turn_seq))
        snap.rolled_back = true
        return false
    end

    snap.rolled_back = true
    if snap.prev_card_count > 0 then
        PlayerRules.used_this_turn[snap.id] = snap.prev_card_count
    else
        PlayerRules.used_this_turn[snap.id] = nil
    end
    PlayerRules.total_used_this_turn = snap.prev_total
    PlayerRules.cooldowns[snap.id] = snap.prev_cooldown

    local cd_str = snap.prev_cooldown and ("T#" .. tostring(snap.prev_cooldown)) or "none"
    log(string.format("ROLLBACK %s (ID=%d) [%s] -> card_used=%d | total=%d/%d | cd=%s",
        snap.skill_name, snap.id, tostring(reason),
        snap.prev_card_count, snap.prev_total, Config.MAX_TRICKS_PER_TURN or 0, cd_str))

    UIHooks.emit("player_trick_canceled", {
        skill_id = snap.id,
        skill_name = snap.skill_name,
        reason = tostring(reason),
        total_used_this_turn = PlayerRules.total_used_this_turn,
    })

    PlayerRules.refresh_seals("rollback:" .. tostring(reason))
    ExecuteInGameThreadWithDelay(150, function()
        PlayerRules.refresh_seals("rollback:" .. tostring(reason) .. "+150ms")
    end)
    return true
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

function PlayerRules.try_attach_bp_hooks()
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

function PlayerRules.get_hook_status()
    local lines = { "--- PlayerRules Hook Status ---" }
    for k, v in pairs(hooked) do
        lines[#lines + 1] = string.format("  %s = %s", k, tostring(v))
    end
    for _, t in ipairs(bp_hook_targets) do
        if not hooked[t.key] then
            lines[#lines + 1] = string.format("  %s = PENDING (not loaded yet)", t.key)
        end
    end
    return lines
end

function PlayerRules.format_summary()
    local sub = Helpers.get_main_game_subsystem()
    local unselected_cnt, total_cnt = get_unselected_glass_count(sub)
    local _, is_hard = Helpers.get_difficulty()
    local lines = {}
    lines[#lines + 1] = string.format(
        "--- Player Rules (Enabled=%s, Hard=%s, Round=%d, TurnSeq=%d, FreeGlasses=%s/%d) ---",
        tostring(Config.PLAYER_RULES_ENABLED), tostring(is_hard),
        PlayerRules.round_number, PlayerRules.turn_seq,
        tostring(unselected_cnt), total_cnt
    )

    local cd_parts = {}
    for id, unlock in pairs(PlayerRules.cooldowns) do
        if PlayerRules.turn_seq < unlock then
            cd_parts[#cd_parts + 1] = string.format("%s(ID=%d)->T#%d", skill_name(id), id, unlock)
        end
    end
    lines[#lines + 1] = "  Cooldowns: " .. ((#cd_parts > 0) and table.concat(cd_parts, ", ") or "none")

    local used_parts = {}
    for id, cnt in pairs(PlayerRules.used_this_turn) do
        local lim = Config.PER_TURN_LIMITS[id]
        local lim_s = lim and ("/" .. tostring(lim)) or ""
        used_parts[#used_parts + 1] = string.format("%s(ID=%d)=%d%s", skill_name(id), id, cnt, lim_s)
    end
    lines[#lines + 1] = string.format("  UsedThisTurn (%d/%d): %s",
        PlayerRules.total_used_this_turn, Config.MAX_TRICKS_PER_TURN or 0,
        (#used_parts > 0) and table.concat(used_parts, ", ") or "none")

    local hand = get_player_hand()
    lines[#lines + 1] = string.format("  PlayerHand (%d):", #hand)
    for i, item in ipairs(hand) do
        local key = Helpers.safe_name(item)
        local id = tonumber(Helpers.safe_get(item, "SkillItemID")) or -1
        local cur_sealed = (Helpers.safe_get(item, "bIsSealed") == true)
        local mod_entry = PlayerRules.sealed_by_mod[key]
        local blocked, why = PlayerRules.is_skill_blocked(id, unselected_cnt)
        local tag = mod_entry and (cur_sealed and ("[MOD_SEAL: " .. mod_entry.reason .. "]") or ("[MOD_SEAL_PENDING_RESEAL: " .. mod_entry.reason .. "]"))
            or (cur_sealed and "[VANILLA_SEAL]" or (blocked and ("[WOULD_SEAL: " .. why .. "]") or "[OK]"))
        lines[#lines + 1] = string.format("    [%d] ID=%d %s | sealed=%s | %s",
            i, id, skill_name(id), tostring(cur_sealed), tag)
    end
    return lines
end

function PlayerRules.init()
    if initialized then return end
    initialized = true

    if not native_hooks_registered then
        native_hooks_registered = true
        try_hook(
            "NotifyTrickUsed",
            "/Script/Bacchus.BCS_MainGameSubsystem:NotifyTrickUsed",
            function(_, skill_item_param)
                on_notify_trick_used(skill_item_param)
            end
        )
        try_hook(
            "CancelCurrentTrickUse",
            "/Script/Bacchus.BCS_MainGameSubsystem:CancelCurrentTrickUse",
            function(_, source_param)
                if not is_allowed_now() then return end
                local src = Helpers.safe_str(unwrap_val(source_param))
                PlayerRules.rollback_last_trick("CancelCurrentTrickUse:" .. src)
            end
        )
        try_hook(
            "CloseTrickCancelWindow",
            "/Script/Bacchus.BCS_MainGameSubsystem:CloseTrickCancelWindow",
            function()
                if is_allowed_now() and PlayerRules.last_trick_snapshot and not PlayerRules.last_trick_snapshot.rolled_back then
                    log(string.format("CloseTrickCancelWindow -> committed %s (ID=%d)",
                        PlayerRules.last_trick_snapshot.skill_name, PlayerRules.last_trick_snapshot.id))
                end
            end
        )
    end

    bp_hook_targets = {
        {
            key = "PR_ShuffleDrinksOnBoard",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_ShuffleDrinksOnBoard.GA_MainGameState_ShuffleDrinksOnBoard_C:K2_ActivateAbility",
            pre = function()
                local allowed = is_allowed_now()
                if not allowed then return end
                PlayerRules.on_new_turn()
            end,
        },
        {
            key = "PR_SelectTrickCard_Activate",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectTrickCard.GA_MainGameState_SelectTrickCard_C:K2_ActivateAbility",
            pre = function()
                PlayerRules.refresh_seals("SelectTrickCard:Activate")
            end,
            post = function()
                ExecuteInGameThreadWithDelay(100, function()
                    PlayerRules.refresh_seals("SelectTrickCard:Activate+100ms")
                end)
            end,
        },
        {
            key = "PR_SelectTrickCard_SetupUI",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectTrickCard.GA_MainGameState_SelectTrickCard_C:Setup Card UI",
            pre = function()
                PlayerRules.refresh_seals("SelectTrickCard:SetupCardUI")
            end,
            post = function()
                PlayerRules.refresh_seals("SelectTrickCard:SetupCardUI_post")
            end,
        },
        {
            key = "PR_SelectTrickCard_RestartV2",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectTrickCard.GA_MainGameState_SelectTrickCard_C:Restart V2",
            pre = function()
                PlayerRules.refresh_seals("SelectTrickCard:RestartV2")
            end,
        },
        {
            key = "PR_SelectTrickCard_EndMovie",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectTrickCard.GA_MainGameState_SelectTrickCard_C:On End Skill Item Movie",
            pre = function() end,
            post = function()
                ExecuteInGameThreadWithDelay(100, function()
                    PlayerRules.refresh_seals("SelectTrickCard:EndMovie+100ms")
                end)
            end,
        },
        {
            key = "PR_SelectTrickCard_Canceled",
            path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectTrickCard.GA_MainGameState_SelectTrickCard_C:OnTrickUseCanceled",
            pre = function()
                if is_allowed_now() then
                    PlayerRules.rollback_last_trick("OnTrickUseCanceled")
                end
            end,
        },
        {
            key = "PR_Director_OnEndMainGame",
            path = "/Game/Bacchus/Gameplay/MainGame/BP_MainGameDirector.BP_MainGameDirector_C:OnEndMainGame",
            pre = function()
                PlayerRules.reset_match("OnEndMainGame")
            end,
        },
    }

    PlayerRules.try_attach_bp_hooks()
    pcall(function()
        RegisterHook("/Script/Engine.PlayerController:ClientRestart", function()
            ExecuteInGameThreadWithDelay(500, function()
                PlayerRules.try_attach_bp_hooks()
            end)
        end)
    end)

    local retry_handle = nil
    retry_handle = LoopInGameThreadWithDelay(1500, function()
        if all_bp_hooked then
            if retry_handle then pcall(CancelDelayedAction, retry_handle) end
            return true
        end
        PlayerRules.try_attach_bp_hooks()
        return false
    end)

    log("Step 2A PlayerRules initialized (Hard mode only, CD=2 turns, max 3 tricks/turn, HoH<=2/turn, Bless<=1/turn, <=1 glass block).")
end

return PlayerRules
