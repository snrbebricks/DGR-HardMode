-- DGR-HardMode configuration
local Config = {
    MOD_NAME = "DGR-HardMode",
    MOD_VERSION = "0.3.0-stage1",

    -- Only apply gameplay difficulty changes on Hard difficulty (EBCS_Difficulty.Hard == 1).
    -- Dev console and diagnostics work regardless of difficulty.
    HARD_MODE_ONLY = true,

    -- Stage 1 MVP: Fam plays 1-2 cards before selecting her glass (vanilla turn order).
    STAGE1_ENABLED = true,
    FAM_MAX_HAND = 4,            -- Player limit (5) - 1 = 4 fixed cap
    FAM_MAX_CARDS_PER_TURN = 2,  -- Stage 1 MVP cap (1-2 cards per turn)
    FAM_STARTING_HAND_COUNT = 2, -- Starting cards when entering Level 2+ match
    FAM_DEFENSIVE_PCT = 0.65,    -- >= 65% alcohol -> Fam prefers water / defensive plays

    -- Per-turn limits (TZ v1.0 §2)
    PER_TURN_LIMITS = {
        [8] = 2, -- Heaven or Hell <= 2 per turn
        [4] = 1, -- Demon's Blessing <= 1 per turn
    },

    -- Strong cards that go on 1-round cooldown after being played (TZ v1.0 §2)
    COOLDOWN_ROUNDS = {
        [4] = 1, -- Demon's Blessing
        [2] = 1, -- Double-Fist
        [5] = 1, -- Bell of Confusion
    },

    -- Canonical SkillItemID mapping from live dump (dgr_live_dump.txt)
    SKILL_IDS = {
        CHECK = 1,
        DOUBLE_FIST = 2,
        COOL_OFF = 3,
        DEMONS_BLESSING = 4,
        BELL_OF_CONFUSION = 5,
        BREAKTHROUGH = 6,
        DOPING = 7,
        HEAVEN_OR_HELL = 8,
        PUKEY_KISS = 9,
        RESET_SHOT = 10,
        DEMONS_LIVER_1 = 101,
        DEMONS_LIVER_2 = 102,
        DEMONS_LIVER_3 = 103,
        DEMONS_LIVER_4 = 104,
        HEAVY_DRUNK_1 = 201,
        HEAVY_DRUNK_2 = 202,
        HEAVY_DRUNK_3 = 203,
        HEAVY_DRUNK_4 = 204,
    },

    SKILL_NAMES = {
        [1] = "Check",
        [2] = "Double-Fist",
        [3] = "Cool Off",
        [4] = "Demon's Blessing",
        [5] = "Bell of Confusion",
        [6] = "Breakthrough",
        [7] = "Doping",
        [8] = "Heaven or Hell",
        [9] = "Pukey Kiss",
        [10] = "Reset Shot",
        [101] = "Demon's Liver Lv.1",
        [102] = "Demon's Liver Lv.2",
        [103] = "Demon's Liver Lv.3",
        [104] = "Demon's Liver MAX",
        [201] = "Heavy Drunk Lv.1",
        [202] = "Heavy Drunk Lv.2",
        [203] = "Heavy Drunk Lv.3",
        [204] = "Heavy Drunk MAX",
    },

    -- Passive BuffDebuff (SkillType=2) alcohol offsets
    PASSIVE_ALCOHOL_OFFSETS = {
        [101] = -1,
        [102] = -2,
        [103] = -3,
        [104] = -4,
        [201] = 1,
        [202] = 2,
        [203] = 3,
        [204] = 4,
    },

    -- Fallback activation thresholds [Lv1, Lv2, Lv3, MAX] if asset not loaded
    FALLBACK_RANK_REQ = {
        [1] = { 1, 13, 25, 37 },
        [2] = { 2, 14, 26, 38 },
        [3] = { 2, 14, 26, 38 },
        [4] = { 10, 22, 34, 46 },
        [5] = { 10, 22, 34, 46 },
        [6] = { 2, 14, 26, 38 },
        [7] = { 1, 13, 25, 37 },
        [8] = { 2, 14, 26, 38 },
    },

    -- Drink asset paths (from live dump [6])
    DRINK_WATER_PATH = "/Game/Bacchus/Gameplay/MainGame/Drink/DA_Drink_0030.DA_Drink_0030",
    DRINK_SPIRITUS_PATH = "/Game/Bacchus/Gameplay/MainGame/Drink/DA_Drink_0040.DA_Drink_0040",

    -- Localization: nil = auto-detect from game culture / Windows locale, or force "ru" / "en"
    -- Note: strictly for future player-facing UI/cards; technical logs are always EN.
    LANGUAGE_OVERRIDE = nil,

    -- Output directory for runtime diagnostic dumps & IPC bridge (repo debug/ folder)
    DUMP_DIR = "C:/Users/SeniorBebricks/source/DGR-HardMode/debug",
    LIVE_DUMP_FILENAME = "dgr_live_dump.txt",

    -- Verbose logging to UE4SS.log
    DEBUG_LOG = true,
}

return Config
