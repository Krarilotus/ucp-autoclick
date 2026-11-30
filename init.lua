local itob = utils.itob
local readInteger = core.readInteger
local calculateCodeSize = core.calculateCodeSize
local allocateCode = core.allocateCode
local writeCode = core.writeCode
local relTo = core.relTo
local allocate = core.allocate

-- Time each click is held down, and then released.
local REPEAT_MS = 100
-- A longer gap between mouse updates (window inactive or stalled) cancels the repeat.
local STALL_MS = 500
-- GameCore menu view of the building panel.
local BUILDING_VIEW = 0x10
-- Menu items: size, and the hovered flag set by the menu handler each frame.
local ITEM_SIZE = 0x50
local ITEM_HOVERED = 0x32

-- Building panel tabs and their buttons as {action parameter, image}, in menu order after
-- the panel's first item. The first `repeats` buttons repeat; the market's goods arrows
-- only identify its panel.
local PANELS = {
    { name = "market", tab = 57, repeats = 2,
      buttons = { { 0, 0x14D }, { 1, 0x14D }, { 2, 0x208 }, { 3, 0x209 } } },
    { name = "barracks", tab = 1, repeats = 7,
      buttons = { { 24, 0x5B }, { 25, 0x5C }, { 22, 0x5D }, { 23, 0x5E }, { 26, 0x5F }, { 27, 0x60 }, { 28, 0x61 } } },
    { name = "mercenary post", tab = 44, repeats = 7,
      buttons = { { 70, 0x22F }, { 71, 0x230 }, { 72, 0x231 }, { 73, 0x232 }, { 74, 0x234 }, { 75, 0x233 }, { 76, 0x235 } } },
    { name = "engineers guild", tab = 23, repeats = 2,
      buttons = { { 30, 0x40000076 }, { 29, 0x40000077 } } },
    { name = "cathedral", tab = 96, repeats = 1,
      buttons = { { 37, 0x4000009A } } },
    { name = "tunnelers guild", tab = 24, repeats = 1,
      buttons = { { 5, 0x40000075 } } },
}

local function scan(name, pattern)
    local ok, address = pcall(core.AOBScan, pattern)
    if ok then return address end
    log(ERROR, "Autoclicker is off: " .. name .. " not found")
end

local function hexInt(value)
    return string.format("%02X %02X %02X %02X", table.unpack(itob(value)))
end

local function wildcards(count)
    return string.rep(" ?", count)
end

-- The panel's first menu item, then each button: type, action parameter and image.
local function panelPattern(buttons)
    local pattern = "00 00 00 01" .. wildcards(ITEM_SIZE - 4)
    for _, button in ipairs(buttons) do
        pattern = pattern .. " 03 00 00 02" .. wildcards(0x14) .. " " .. hexInt(button[1])
            .. wildcards(4) .. " " .. hexInt(button[2]) .. wildcards(ITEM_SIZE - 0x24)
    end
    return pattern
end

local function rel(target)
    return relTo(target, -4)
end

local function install(code)
    local address = allocateCode(calculateCodeSize(code))
    writeCode(address, code)
    return address
end

return {

    enable = function(self, config)
        -- MouseState update, once per frame while the window is active; ECX is the mouse state.
        local mouseUpdate = scan("mouse update", "83 EC 08 53 55 56 57 8B F1 ? ? ? ? ? ? 8B 4E 14 8B 56 40")
        -- Its read of the button bits.
        local buttonRead = scan("button read", "8A 8E FA 01 00 00 0F BE D1 83 E2 10 C1 EA 04")
        local shiftRead = scan("shift state", "6A 28 FF 15 ? ? ? ? 66 85 C0 74 1C 83 3D ? ? ? ? 00 74 0C 81 2D")
        local timerRead = scan("timer", "8B 3D ? ? ? ? FF D7 A3 ? ? ? ? A3 ? ? ? ? 33 C0")
        -- Building panel render, switching on GameCore's active tab.
        local tabRead = scan("panel tab", "A1 ? ? ? ? 83 C0 FF 83 F8 5F C7 05 ? ? ? ? 01 00 00 00 0F 87")
        if not (mouseUpdate and buttonRead and shiftRead and timerRead and tabRead) then return end

        local hovered = {}
        for _, panel in ipairs(PANELS) do
            local items = scan(panel.name .. " buttons", panelPattern(panel.buttons))
            if not items then return end
            hovered[panel] = {}
            for i = 1, panel.repeats do
                hovered[panel][i] = items + i * ITEM_SIZE + ITEM_HOVERED
            end
        end

        local shiftAddress = readInteger(shiftRead + 15)
        local timeGetTime = readInteger(timerRead + 2)
        local tabAddress = readInteger(tabRead + 1)
        local viewAddress = tabAddress - 4
        local hook_point = mouseUpdate + 4

        local lastRun = allocate(4)
        local deadline = allocate(4)
        local active = allocate(1)
        local synthetic = allocate(1)

        local code = {}
        local function emit(...)
            for _, value in ipairs({ ... }) do
                if type(value) == "table" then
                    for _, byte in ipairs(value) do code[#code + 1] = byte end
                else
                    code[#code + 1] = value
                end
            end
        end

        -- While Shift is held over a repeating button in its panel, the synthetic left button
        -- goes down for REPEAT_MS and up for REPEAT_MS. Deadlines advance by REPEAT_MS; after a
        -- stall of a full period they restart from now, without catch-up clicks.
        emit(0x51)                                         -- push ecx
        emit(0xFF, 0x15, itob(timeGetTime))                -- call [timeGetTime]
        emit(0x8B, 0xD0)                                   -- mov edx, eax
        emit(0x2B, 0x15, itob(lastRun))                    -- sub edx, [lastRun]
        emit(0xA3, itob(lastRun))                          -- mov [lastRun], eax
        emit(0x81, 0xFA, itob(STALL_MS))                   -- cmp edx, STALL_MS
        emit(0x0F, 0x87, rel("stop"))                      -- ja stop
        emit(0x80, 0x3D, itob(shiftAddress), 0x00)         -- cmp byte [shift], 0
        emit(0x0F, 0x84, rel("stop"))                      -- je stop
        emit(0x83, 0x3D, itob(viewAddress), BUILDING_VIEW) -- cmp dword [view], BUILDING_VIEW
        emit(0x0F, 0x85, rel("stop"))                      -- jne stop
        emit(0x8B, 0x15, itob(tabAddress))                 -- mov edx, [tab]
        for i, panel in ipairs(PANELS) do
            local nextPanel = "panel" .. i
            emit(0x83, 0xFA, panel.tab)                    -- cmp edx, tab
            emit(0x0F, 0x85, rel(nextPanel))               -- jne next panel
            for _, address in ipairs(hovered[panel]) do
                emit(0x66, 0x83, 0x3D, itob(address), 0x00) -- cmp word [hovered], 0
                emit(0x0F, 0x85, rel("shop"))              -- jne shop
            end
            emit(0xE9, rel("stop"))                        -- jmp stop
            emit(nextPanel)
        end
        emit("stop")
        emit(0xC6, 0x05, itob(active), 0x00)               -- mov byte [active], 0
        emit(0xC6, 0x05, itob(synthetic), 0x00)            -- mov byte [synthetic], 0
        emit(0xE9, rel("done"))                            -- jmp done
        emit("shop")
        emit(0x80, 0x3D, itob(active), 0x00)               -- cmp byte [active], 0
        emit(0x0F, 0x85, rel("running"))                   -- jne running
        emit(0xC6, 0x05, itob(active), 0x01)               -- mov byte [active], 1
        emit(0x05, itob(REPEAT_MS))                        -- add eax, REPEAT_MS
        emit(0xA3, itob(deadline))                         -- mov [deadline], eax
        emit(0xE9, rel("done"))                            -- jmp done
        emit("running")
        emit(0x8B, 0xD0)                                   -- mov edx, eax
        emit(0x2B, 0x15, itob(deadline))                   -- sub edx, [deadline]
        emit(0x0F, 0x88, rel("done"))                      -- js done
        emit(0x80, 0x35, itob(synthetic), 0x01)            -- xor byte [synthetic], 1
        emit(0x8B, 0x15, itob(deadline))                   -- mov edx, [deadline]
        emit(0x81, 0xC2, itob(REPEAT_MS))                  -- add edx, REPEAT_MS
        emit(0x89, 0x15, itob(deadline))                   -- mov [deadline], edx
        emit(0x2B, 0xC2)                                   -- sub eax, edx
        emit(0x0F, 0x88, rel("done"))                      -- js done
        emit(0x03, 0xC2)                                   -- add eax, edx
        emit(0x05, itob(REPEAT_MS))                        -- add eax, REPEAT_MS
        emit(0xA3, itob(deadline))                         -- mov [deadline], eax
        emit("done")
        emit(0x59)                                         -- pop ecx
        emit(0x55, 0x56, 0x57, 0x8B, 0xF1)                 -- push ebp; push esi; push edi; mov esi, ecx (original)
        emit(0xE9, rel(hook_point + 5))
        writeCode(hook_point, { 0xE9, rel(install(code)) })

        -- The game reads the native button bits combined with the synthetic left button.
        -- The native bits are never written here.
        local readCode = {
            0x8A, 0x8E, 0xFA, 0x01, 0x00, 0x00,            -- mov cl, [esi+1FA] (original)
            0x0A, 0x0D, itob(synthetic),                   -- or cl, [synthetic]
            0xE9, rel(buttonRead + 6),
        }
        writeCode(buttonRead, { 0xE9, rel(install(readCode)), 0x90 })

    end,

    disable = function(self, config)
        return false, "not implemented"
    end,

}
