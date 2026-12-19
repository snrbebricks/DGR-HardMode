-- DGR-HardMode main entry point
-- Rule: All technical logs and console output are strictly EN.
local Config = require("config")
local I18N = require("i18n")
local Helpers = require("helpers")
local DevConsole = require("dev_console")
local FamAI = require("fam_ai")

-- Detect player-facing UI language (for future custom cards/UI localization only)
I18N.detect_language()

-- Initialize developer console IPC bridge (DGRConsole.exe)
DevConsole.init()

-- Initialize Stage 1 MVP (Fam plays 1-2 cards before selecting her glass on Hard)
FamAI.init()

ExecuteInGameThread(function()
    I18N.detect_language()
    Helpers.log(string.format("[DGR-HardMode] Loaded v%s (UI lang: %s, HardOnly=%s, Stage1=%s).",
        Config.MOD_VERSION, I18N.get_language(), tostring(Config.HARD_MODE_ONLY), tostring(Config.STAGE1_ENABLED)))
end)
