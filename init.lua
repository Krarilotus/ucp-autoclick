local itob = utils.itob
local readInteger = core.readInteger
local calculateCodeSize = core.calculateCodeSize
local allocateCode = core.allocateCode
local writeCode = core.writeCode
local getRelativeAddress = core.getRelativeAddress
local allocate = core.allocate

-- Time each click is held down, and then released.
local REPEAT_MS = 100
-- A longer gap between mouse updates (window inactive or stalled) cancels the repeat.
local STALL_MS = 500
-- GameCore: menu view and building panel tab of the market's buy/sell panel.
local BUILDING_VIEW = 0x10
local TRADE_TAB = 0x39
-- Menu items: size, and the hovered flag set by the menu handler each frame.
local ITEM_SIZE = 0x50
local ITEM_HOVERED = 0x32

local function scan(name, pattern)
    local ok, address = pcall(core.AOBScan, pattern)
    if ok then return address end
    log(ERROR, "Autoclicker is off: " .. name .. " not found")
end

local function jumpTo(target)
    return function(address)
        return itob(getRelativeAddress(address, target, -4))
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
        -- Its read of the button bits.
        local buttonRead = scan("button read", "8A 8E FA 01 00 00 0F BE D1 83 E2 10 C1 EA 04")
        local shiftRead = scan("shift state", "6A 28 FF 15 ? ? ? ? 66 85 C0 74 1C 83 3D ? ? ? ? 00 74 0C 81 2D")
        local timerRead = scan("timer", "8B 3D ? ? ? ? FF D7 A3 ? ? ? ? A3 ? ? ? ? 33 C0")
        -- Building panel render, switching on GameCore's active tab.
        local tabRead = scan("panel tab", "A1 ? ? ? ? 83 C0 FF 83 F8 5F C7 05 ? ? ? ? 01 00 00 00 0F 87")
        -- Action handler of the buy/sell panel: 0 buy, 1 sell, 2 and 3 switch goods.
        local tradeAction = scan("trade action", "56 8B 74 24 08 83 FE 02 75 30 A1 ? ? ? ? 69 C0 F4 39 00 00")
        if not (mouseUpdate and buttonRead and shiftRead and timerRead and tabRead and tradeAction) then return end

        -- The panel's first menu item names the action handler; the buy and sell buttons follow it.
        local tradeItems = scan("trade buttons", "00 00 00 01 ? ? ? ? ? ? ? ? ? ? ? ? ? ? ? ? "
            .. string.format("%02X %02X %02X %02X", table.unpack(itob(tradeAction))) .. " 00 00 00 00")
        if not tradeItems then return end

        local shiftAddress = readInteger(shiftRead + 15)
        local timeGetTime = readInteger(timerRead + 2)
        local tabAddress = readInteger(tabRead + 1)
        local viewAddress = tabAddress - 4
        local buyHovered = tradeItems + ITEM_SIZE + ITEM_HOVERED
        local sellHovered = tradeItems + 2 * ITEM_SIZE + ITEM_HOVERED
        local hook_point = mouseUpdate + 4

        local lastRun = allocate(4)
        local deadline = allocate(4)
        local active = allocate(1)
        local synthetic = allocate(1)

        -- While Shift is held over the market's buy or sell button, the synthetic left button
        -- goes down for REPEAT_MS and up for REPEAT_MS. Deadlines advance by REPEAT_MS; after a
        -- stall of a full period they restart from now, without catch-up clicks.
        local repeatCode = {
            0x51,                                         -- push ecx
            0xFF, 0x15, itob(timeGetTime),                -- call [timeGetTime]
            0x8B, 0xD0,                                   -- mov edx, eax
            0x2B, 0x15, itob(lastRun),                    -- sub edx, [lastRun]
            0xA3, itob(lastRun),                          -- mov [lastRun], eax
            0x81, 0xFA, itob(STALL_MS),                   -- cmp edx, STALL_MS
            0x77, 0x2F,                                   -- ja stop
            0x80, 0x3D, itob(shiftAddress), 0x00,         -- cmp byte [shift], 0
            0x74, 0x26,                                   -- je stop
            0x83, 0x3D, itob(viewAddress), BUILDING_VIEW, -- cmp dword [view], BUILDING_VIEW
            0x75, 0x1D,                                   -- jne stop
            0x83, 0x3D, itob(tabAddress), TRADE_TAB,      -- cmp dword [tab], TRADE_TAB
            0x75, 0x14,                                   -- jne stop
            0x66, 0x83, 0x3D, itob(buyHovered), 0x00,     -- cmp word [buyHovered], 0
            0x75, 0x1A,                                   -- jne shop
            0x66, 0x83, 0x3D, itob(sellHovered), 0x00,    -- cmp word [sellHovered], 0
            0x75, 0x10,                                   -- jne shop
            -- stop:
            0xC6, 0x05, itob(active), 0x00,               -- mov byte [active], 0
            0xC6, 0x05, itob(synthetic), 0x00,            -- mov byte [synthetic], 0
            0xEB, 0x4F,                                   -- jmp done
            -- shop:
            0x80, 0x3D, itob(active), 0x00,               -- cmp byte [active], 0
            0x75, 0x13,                                   -- jne running
            0xC6, 0x05, itob(active), 0x01,               -- mov byte [active], 1
            0x05, itob(REPEAT_MS),                        -- add eax, REPEAT_MS
            0xA3, itob(deadline),                         -- mov [deadline], eax
            0xEB, 0x33,                                   -- jmp done
            -- running:
            0x8B, 0xD0,                                   -- mov edx, eax
            0x2B, 0x15, itob(deadline),                   -- sub edx, [deadline]
            0x78, 0x29,                                   -- js done
            0x80, 0x35, itob(synthetic), 0x01,            -- xor byte [synthetic], 1
            0x8B, 0x15, itob(deadline),                   -- mov edx, [deadline]
            0x81, 0xC2, itob(REPEAT_MS),                  -- add edx, REPEAT_MS
            0x89, 0x15, itob(deadline),                   -- mov [deadline], edx
            0x2B, 0xC2,                                   -- sub eax, edx
            0x78, 0x0C,                                   -- js done
            0x03, 0xC2,                                   -- add eax, edx
            0x05, itob(REPEAT_MS),                        -- add eax, REPEAT_MS
            0xA3, itob(deadline),                         -- mov [deadline], eax
            -- done:
            0x59,                                         -- pop ecx
            0x55,                                         -- push ebp (original)
            0x56,                                         -- push esi (original)
            0x57,                                         -- push edi (original)
            0x8B, 0xF1,                                   -- mov esi, ecx (original)
            0xE9, jumpTo(hook_point + 5),
        }
        writeCode(hook_point, { 0xE9, jumpTo(install(repeatCode)) })

        -- The game reads the native button bits combined with the synthetic left button.
        -- The native bits are never written here.
        local readCode = {
            0x8A, 0x8E, 0xFA, 0x01, 0x00, 0x00,           -- mov cl, [esi+1FA] (original)
            0x0A, 0x0D, itob(synthetic),                  -- or cl, [synthetic]
            0xE9, jumpTo(buttonRead + 6),
        }
        writeCode(buttonRead, { 0xE9, jumpTo(install(readCode)), 0x90 })

    end,

    disable = function(self, config)
        return false, "not implemented"
    end,

}
