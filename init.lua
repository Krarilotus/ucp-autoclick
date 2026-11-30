local itob = utils.itob
local readInteger = core.readInteger
local calculateCodeSize = core.calculateCodeSize
local allocateCode = core.allocateCode
local writeCode = core.writeCode
local relTo = core.relTo
local allocate = core.allocate

-- Delay from Shift on a button to its first repeat, and the time between repeats.
local FIRST_MS = 100
local PERIOD_MS = 200
-- A longer gap between mouse updates (window inactive or stalled) cancels the repeat.
local STALL_MS = 500
-- Menu items: size, and the fields of a click as the menu handler sets them.
local ITEM_SIZE = 0x50
local ITEM_ACTION = 0x14
local ITEM_PARAMETER = 0x18
local ITEM_CLICKED = 0x34
local ITEM_CLICK_TIME = 0x3C
local ITEM_PRESS_TIME = 0x40
local ITEM_HOLD_COUNT = 0x44
-- MouseState: left button pressed this frame.
local LEFT_CLICK_START = 0x34

-- Building panels and their buttons as {action parameter, image}, in menu order after the
-- panel's first item. The first `repeats` buttons repeat; the market's goods arrows only
-- identify its panel.
local PANELS = {
    { name = "market", repeats = 2,
      buttons = { { 0, 0x14D }, { 1, 0x14D }, { 2, 0x208 }, { 3, 0x209 } } },
    { name = "barracks", repeats = 7,
      buttons = { { 24, 0x5B }, { 25, 0x5C }, { 22, 0x5D }, { 23, 0x5E }, { 26, 0x5F }, { 27, 0x60 }, { 28, 0x61 } } },
    { name = "mercenary post", repeats = 7,
      buttons = { { 70, 0x22F }, { 71, 0x230 }, { 72, 0x231 }, { 73, 0x232 }, { 74, 0x234 }, { 75, 0x233 }, { 76, 0x235 } } },
    { name = "engineers guild", repeats = 2,
      buttons = { { 30, 0x40000076 }, { 29, 0x40000077 } } },
    { name = "cathedral", repeats = 1,
      buttons = { { 37, 0x4000009A } } },
    { name = "tunnelers guild", repeats = 1,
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

-- Flat code table builder; tables of bytes are inlined, strings are labels.
local function assembler()
    local code = {}
    return code, function(...)
        for _, value in ipairs({ ... }) do
            if type(value) == "table" then
                for _, byte in ipairs(value) do code[#code + 1] = byte end
            else
                code[#code + 1] = value
            end
        end
    end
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
        -- The main loop's gate of that update: focus-lost and active flags, then the mouse state.
        local mouseGate = scan("mouse gate", "39 1D ? ? ? ? 75 17 39 1D ? ? ? ? 74 0F B9 ? ? ? ? E8")
        -- Menu item handler, after its hit test found the cursor on the item (ESI).
        local hoverSite = scan("menu hover", "83 FF 04 66 89 5E 32 75")
        -- Its click: the click state is set, then the item's action is called with its parameter.
        local clickRead = scan("menu click", "89 1D ? ? ? ? 8B 4E 18 8B 56 14 51 FF D2")
        local shiftRead = scan("shift state", "6A 28 FF 15 ? ? ? ? 66 85 C0 74 1C 83 3D ? ? ? ? 00 74 0C 81 2D")
        local timerRead = scan("timer", "8B 3D ? ? ? ? FF D7 A3 ? ? ? ? A3 ? ? ? ? 33 C0")
        if not (mouseUpdate and mouseGate and hoverSite and clickRead and shiftRead and timerRead) then return end

        local items = {}
        for _, panel in ipairs(PANELS) do
            local first = scan(panel.name .. " buttons", panelPattern(panel.buttons))
            if not first then return end
            for i = 1, panel.repeats do
                items[#items + 1] = first + i * ITEM_SIZE
            end
        end

        local focusLost = readInteger(mouseGate + 2)
        local windowActive = readInteger(mouseGate + 10)
        local mouseState = readInteger(mouseGate + 17)
        local clickState = readInteger(clickRead + 2)
        local shiftAddress = readInteger(shiftRead + 15)
        local timeGetTime = readInteger(timerRead + 2)

        local lastRun = allocate(4)
        local now = allocate(4)
        local deadline = allocate(4)
        local lastItem = allocate(4)
        local hovering = allocate(1)

        -- Each mouse update: a long gap, Shift up, or no repeating button hovered in the
        -- previous frame restarts the repeat.
        local frame, emit = assembler()
        emit(0x51)                                         -- push ecx
        emit(0xFF, 0x15, itob(timeGetTime))                -- call [timeGetTime]
        emit(0x8B, 0xD0)                                   -- mov edx, eax
        emit(0x2B, 0x15, itob(lastRun))                    -- sub edx, [lastRun]
        emit(0xA3, itob(lastRun))                          -- mov [lastRun], eax
        emit(0x81, 0xFA, itob(STALL_MS))                   -- cmp edx, STALL_MS
        emit(0x0F, 0x87, rel("restart"))                   -- ja restart
        emit(0x80, 0x3D, itob(shiftAddress), 0x00)         -- cmp byte [shift], 0
        emit(0x0F, 0x84, rel("restart"))                   -- je restart
        emit(0x80, 0x3D, itob(hovering), 0x00)             -- cmp byte [hovering], 0
        emit(0x0F, 0x85, rel("keep"))                      -- jne keep
        emit("restart")
        emit(0xC7, 0x05, itob(lastItem), itob(0))          -- mov dword [lastItem], 0
        emit("keep")
        emit(0xC6, 0x05, itob(hovering), 0x00)             -- mov byte [hovering], 0
        emit(0x59)                                         -- pop ecx
        emit(0x55, 0x56, 0x57, 0x8B, 0xF1)                 -- push ebp; push esi; push edi; mov esi, ecx (original)
        emit(0xE9, rel(mouseUpdate + 9))
        writeCode(mouseUpdate + 4, { 0xE9, rel(install(frame)) })

        -- On the frame's hit test of a repeating button with Shift held, the button's action runs
        -- as a real click runs it: FIRST_MS after Shift went down on it, then every PERIOD_MS.
        -- Deadlines advance by PERIOD_MS; after a stall of a full period they restart from now,
        -- without catch-up. A real click on the button restarts the delay.
        local hover
        hover, emit = assembler()
        emit(0x60)                                         -- pushad
        emit(0x83, 0x3D, itob(focusLost), 0x00)            -- cmp dword [focusLost], 0
        emit(0x0F, 0x85, rel("inactive"))                  -- jne inactive
        emit(0x83, 0x3D, itob(windowActive), 0x00)         -- cmp dword [windowActive], 0
        emit(0x0F, 0x84, rel("inactive"))                  -- je inactive
        emit(0x80, 0x3D, itob(shiftAddress), 0x00)         -- cmp byte [shift], 0
        emit(0x0F, 0x84, rel("out"))                       -- je out
        for _, item in ipairs(items) do
            emit(0x81, 0xFE, itob(item))                   -- cmp esi, item
            emit(0x0F, 0x84, rel("eligible"))              -- je eligible
        end
        emit(0xE9, rel("out"))                             -- jmp out
        emit("eligible")
        emit(0xC6, 0x05, itob(hovering), 0x01)             -- mov byte [hovering], 1
        emit(0xFF, 0x15, itob(timeGetTime))                -- call [timeGetTime]
        emit(0xA3, itob(now))                              -- mov [now], eax
        emit(0x3B, 0x35, itob(lastItem))                   -- cmp esi, [lastItem]
        emit(0x0F, 0x85, rel("start"))                     -- jne start
        emit(0x83, 0x3D, itob(mouseState + LEFT_CLICK_START), 0x00) -- cmp dword [leftClickStart], 0
        emit(0x0F, 0x85, rel("start"))                     -- jne start
        emit(0x8B, 0xD0)                                   -- mov edx, eax
        emit(0x2B, 0x15, itob(deadline))                   -- sub edx, [deadline]
        emit(0x0F, 0x88, rel("out"))                       -- js out
        emit(0x8B, 0x15, itob(deadline))                   -- mov edx, [deadline]
        emit(0x81, 0xC2, itob(PERIOD_MS))                  -- add edx, PERIOD_MS
        emit(0x89, 0x15, itob(deadline))                   -- mov [deadline], edx
        emit(0x2B, 0xC2)                                   -- sub eax, edx
        emit(0x0F, 0x88, rel("click"))                     -- js click
        emit(0x03, 0xC2)                                   -- add eax, edx
        emit(0x05, itob(PERIOD_MS))                        -- add eax, PERIOD_MS
        emit(0xA3, itob(deadline))                         -- mov [deadline], eax
        emit("click")
        emit(0xA1, itob(now))                              -- mov eax, [now]
        emit(0x89, 0x46, ITEM_PRESS_TIME)                  -- mov [esi+40], eax
        emit(0x89, 0x46, ITEM_CLICK_TIME)                  -- mov [esi+3C], eax
        emit(0x66, 0xC7, 0x46, ITEM_CLICKED, 0x01, 0x00)   -- mov word [esi+34], 1
        emit(0xC7, 0x05, itob(clickState), itob(1))        -- mov dword [clickState], 1
        emit(0xFF, 0x76, ITEM_PARAMETER)                   -- push dword [esi+18]
        emit(0xFF, 0x56, ITEM_ACTION)                      -- call dword [esi+14]
        emit(0x83, 0xC4, 0x04)                             -- add esp, 4
        emit(0xC7, 0x46, ITEM_HOLD_COUNT, itob(0))         -- mov dword [esi+44], 0
        emit(0x66, 0xA1, itob(clickState))                 -- mov ax, [clickState]
        emit(0x66, 0x89, 0x46, ITEM_CLICKED)               -- mov [esi+34], ax
        emit(0xE9, rel("out"))                             -- jmp out
        emit("start")
        emit(0x89, 0x35, itob(lastItem))                   -- mov [lastItem], esi
        emit(0x05, itob(FIRST_MS))                         -- add eax, FIRST_MS
        emit(0xA3, itob(deadline))                         -- mov [deadline], eax
        emit(0xE9, rel("out"))                             -- jmp out
        emit("inactive")
        emit(0xC7, 0x05, itob(lastItem), itob(0))          -- mov dword [lastItem], 0
        emit("out")
        emit(0x61)                                         -- popad
        emit(0x66, 0x89, 0x5E, 0x32)                       -- mov [esi+32], bx (original)
        emit(0x83, 0xFF, 0x04)                             -- cmp edi, 4 (original)
        emit(0xE9, rel(hoverSite + 7))
        writeCode(hoverSite, { 0xE9, rel(install(hover)), 0x90, 0x90 })

    end,

    disable = function(self, config)
        return false, "not implemented"
    end,

}
