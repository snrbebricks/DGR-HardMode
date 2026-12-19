-- DGR-HardMode visual/UI event bus stubs (skeleton phase: console notifications only).
-- Future UI/VFX modules subscribe via UIHooks.subscribe(event_name, handler)
-- without modifying gameplay logic in fam_ai.lua / fam_hand.lua.
-- Rule: All technical/console notifications are strictly EN.

local UIHooks = {}

-- Documented event catalog (Stage 1 active + Stage 2 reserved stubs):
-- Active (Stage 1):
--   fam_hand_updated       { cards, max_hand, round, turn_seq, reason }
--   fam_turn_started       { round, turn_seq, alcohol, alcohol_max, pct, hand_count }
--   fam_card_played        { skill_id, skill_name, rank, rank_label, target, detail }
--   fam_card_skipped       { skill_id, skill_name, rank, rank_label, reason }
--   fam_glass_checked      { glass_key, drink_id, alcohol, mult }
--   fam_glass_transformed  { glass_key, result, drink_id, alcohol, mode, pct }
--   fam_glass_blessed      { glass_key, old_mult, new_mult }
--   fam_glass_removed      { glass_key }
--   fam_cooldown_set       { skill_id, skill_name, unlock_turn }
--   fam_card_drawn         { skill_id, skill_name, rank, rank_label, hand_count, max_hand, uid }
--   fam_turn_ended         { round, turn_seq, played_count, hand_count, max_hand }
-- Active (Step 2A):
--   player_trick_used      { skill_id, skill_name, round, turn_seq, used_this_turn, total_used_this_turn }
--   player_trick_canceled  { skill_id, skill_name, reason, total_used_this_turn }
--   player_cooldown_set    { skill_id, skill_name, unlock_turn }
--   player_card_sealed     { skill_id, skill_name, reason }
--   player_card_unsealed   { skill_id, skill_name }
-- Active (Step 2B):
--   turn_order_changed     { leader, round, turn_seq }
--   glass_locked           { glass_key, owner }
--   cheer_skipped_draw     { round, turn_seq, reason }
-- Active (Step 2C):
--   fam_hand_opened        { reason, cards, count, max_hand, passive_offset }
--   fam_hand_closed        { reason }
--   card_broken            { owner, slot, skill_id, skill_name, rank, rank_label }
--   card_stolen            { from, to, wasted, slot, skill_id, skill_name, rank, rank_label, reason }

local subscribers = {}
local console_sink = nil

function UIHooks.set_console_sink(fn)
    console_sink = fn
end

function UIHooks.subscribe(event_name, handler)
    if type(event_name) ~= "string" or type(handler) ~= "function" then
        return false
    end
    local list = subscribers[event_name]
    if not list then
        list = {}
        subscribers[event_name] = list
    end
    list[#list + 1] = handler
    return true
end

function UIHooks.clear_subscribers()
    subscribers = {}
end

local function emit_console(msg)
    if console_sink then
        pcall(console_sink, msg)
    end
end

-- Stub visual adapter: replace or extend with UMG/overlay widgets in the visual polish phase.
local function default_visual_stub(event_name, payload)
    -- No-op in skeleton phase. All feedback goes to console sink.
    -- Future: trigger card-use animation, Fam hand panel refresh, glass lock icon, toast, SFX.
    local _ = event_name
    local __ = payload
end

function UIHooks.emit(event_name, payload)
    payload = payload or {}

    -- 1. Call visual stub hook (no-op for now)
    default_visual_stub(event_name, payload)

    -- 2. Dispatch to any subscribed visual/audio/telemetry handlers
    local list = subscribers[event_name]
    if list then
        for _, fn in ipairs(list) do
            pcall(fn, payload)
        end
    end
end

-- Convenience wrapper for console notifications paired with a UI event
function UIHooks.notify(event_name, payload, console_line)
    if console_line then
        emit_console(console_line)
    end
    UIHooks.emit(event_name, payload)
end

return UIHooks
