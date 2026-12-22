-- DGR-HardMode main entry point
-- Rule: All technical logs and console output are strictly EN.
local Config = require("config")
local I18N = require("i18n")
local Helpers = require("helpers")
local DevConsole = require("dev_console")
local FamAI = require("fam_ai")
local PlayerRules = require("player_rules")
local TurnManager = require("turn_manager")
local CustomCards = require("custom_cards")
local HudUI = require("hud_ui")
local HudFamHand = require("hud_fam_hand")

-- Detect player-facing UI language (for future custom cards/UI localization only)
I18N.detect_language()

-- Initialize developer console IPC bridge (DGRConsole.exe)
DevConsole.init()

-- Initialize Stage 1 MVP (Fam plays cards on Hard)
FamAI.init()

-- Initialize Step 2A (symmetric player-side trick restrictions on Hard)
PlayerRules.init()

-- Initialize Step 2B (alternating turns, glass locking, Bell mirror, empty-board Cheer skip)
TurnManager.init()

-- Initialize Step 2C (StatusCheck Fam hand hooks + Bad Buzz / Adrenaline console skeleton)
CustomCards.init()

-- Initialize Stage 3 (v1.0) Native UMG HUD overlay & Fam's Hand modal UI
HudUI.init()
HudFamHand.init()

ExecuteInGameThread(function()
    I18N.detect_language()
    Helpers.log(string.format("[DGR-HardMode] Loaded v%s (UI lang: %s, HardOnly=%s, Stage1=%s, PlayerRules=%s, TurnMgr=%s, CustomCards=%s, HUD=%s).",
        Config.MOD_VERSION, I18N.get_language(), tostring(Config.HARD_MODE_ONLY),
        tostring(Config.STAGE1_ENABLED), tostring(Config.PLAYER_RULES_ENABLED),
        tostring(Config.TURN_MANAGER_ENABLED), tostring(Config.CUSTOM_CARDS_ENABLED), tostring(Config.HUD_ENABLED)))
end)
