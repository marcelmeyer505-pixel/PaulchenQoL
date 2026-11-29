local _, app = ...
local comfort, readable = app.comfort, app.Readable
local pending, watchingPopups
local callbacks = {}

local function guardLootToast()
    local system, setup = LootAlertSystem, LootWonAlertFrame_SetUp
    if not system or type(setup) ~= "function" or system.setUpFunction ~= setup then return end
    system.setUpFunction = function(...)
        local ok, result = pcall(setup, ...)
        if ok then return result end
        local message = readable(result)
        if type(message) == "string" and message:find("bad argument #1", 1, true)
            and message:find("C_AzeriteEmpoweredItem.IsAzeriteEmpoweredItemByID(", 1, true) then
            -- Returning false releases this toast back to Blizzard's alert pool.
            return false
        end
        error(result, 0)
    end
end

local function confirmLootBind(_, dialog)
    if readable(dialog.which) ~= "LOOT_BIND" then return end
    pending = nil
    if not comfort.Enabled("lootBind") or type(ConfirmLootSlot) ~= "function" or not (C_Timer and C_Timer.After) then return end
    local slot = readable(dialog.data)
    if type(slot) ~= "number" or slot <= 0 or slot % 1 ~= 0 then return end

    local request = {}
    pending = request
    -- The native popup already supplies the requested slot, even without an item link.
    C_Timer.After(0, function()
        if pending ~= request then return end
        pending = nil
        local shift, shiftKnown = comfort.Read(IsShiftKeyDown)
        if not shiftKnown or shift or not comfort.Enabled("lootBind") then return end
        if not comfort.Visible(dialog) or readable(dialog.which) ~= "LOOT_BIND" or readable(dialog.data) ~= slot then return end

        local ok, result = pcall(ConfirmLootSlot, slot)
        if ok and readable(result) ~= false and not pending and comfort.Visible(dialog)
            and readable(dialog.which) == "LOOT_BIND" and readable(dialog.data) == slot then
            dialog:Hide()
        end
    end)
end

local function watchLootPopups()
    if watchingPopups or not (PopupEventManager and PopupEventManager.RegisterCallback) then return end
    PopupEventManager:RegisterCallback("PopupOpened", confirmLootBind, callbacks)
    watchingPopups = true
end

guardLootToast()
watchLootPopups()

local events = CreateFrame("Frame")
for _, event in ipairs({ "LOOT_CLOSED", "PLAYER_LOGIN", "PLAYER_ENTERING_WORLD" }) do
    app.RegisterSupported(events, event)
end

events:SetScript("OnEvent", function(_, event)
    pending = nil
    if event == "PLAYER_LOGIN" then
        guardLootToast()
        watchLootPopups()
    end
end)
