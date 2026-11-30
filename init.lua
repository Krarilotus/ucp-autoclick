local itob = utils.itob
local writeByte = core.writeByte
local readInteger = core.readInteger
local calculateCodeSize = core.calculateCodeSize
local allocateCode = core.allocateCode
local writeCode = core.writeCode
local getRelativeAddress = core.getRelativeAddress
local allocate = core.allocate

-- Time each click is held down, and then released.
local REPEAT_MS = 100

local function scan(name, pattern)
    local ok, address = pcall(core.AOBScan, pattern)
    if ok then return address end
    log(ERROR, "Autoclicker is off: " .. name .. " not found")
end

return {

    enable = function(self, config)
        -- MouseState update, once per frame; ECX is the mouse state, its byte 0x1FA holds the button bits.
        local mouseUpdate = scan("mouse update", "83 EC 08 53 55 56 57 8B F1 ? ? ? ? ? ? 8B 4E 14 8B 56 40")
        local shiftRead = scan("shift state", "6A 28 FF 15 ? ? ? ? 66 85 C0 74 1C 83 3D ? ? ? ? 00 74 0C 81 2D")
        local shopWrite = scan("shop state", "83 F8 01 56 8B 74 24 08 C7 05 ? ? ? ? 01 00 00 00 75 05")
        local timerRead = scan("timer", "8B 3D ? ? ? ? FF D7 A3 ? ? ? ? A3 ? ? ? ? 33 C0")
        if not (mouseUpdate and shiftRead and shopWrite and timerRead) then return end

        local shiftAddress = readInteger(shiftRead + 15)
        local shopOpenAddress = readInteger(shopWrite + 10)
        local timeGetTime = readInteger(timerRead + 2)
        local hook_point = mouseUpdate + 4

        local nextToggle = allocate(4)
        local active = allocate(1)
        local down = allocate(1)
        writeByte(active, 0)
        writeByte(down, 0)

        -- While Shift is held in a shop, the left button goes down for REPEAT_MS and up for REPEAT_MS.
        -- When either ends, a button left down by the repeat is released; other button bits are untouched.
        local code = {
            0x51,                                     -- push ecx
            0x80, 0x3D, itob(shiftAddress), 0x00,     -- cmp byte [shift], 0
            0x74, 0x54,                               -- je stop
            0x80, 0x3D, itob(shopOpenAddress), 0x00,  -- cmp byte [shop], 0
            0x74, 0x4B,                               -- je stop
            0xFF, 0x15, itob(timeGetTime),            -- call [timeGetTime]
            0x8B, 0x0C, 0x24,                         -- mov ecx, [esp]
            0x80, 0x3D, itob(active), 0x00,           -- cmp byte [active], 0
            0x75, 0x13,                               -- jne running
            0xC6, 0x05, itob(active), 0x01,           -- mov byte [active], 1
            0x05, itob(REPEAT_MS),                    -- add eax, REPEAT_MS
            0xA3, itob(nextToggle),                   -- mov [nextToggle], eax
            0xEB, 0x4D,                               -- jmp done
            -- running:
            0x8B, 0xD0,                               -- mov edx, eax
            0x2B, 0x15, itob(nextToggle),             -- sub edx, [nextToggle]
            0x78, 0x43,                               -- js done
            0x05, itob(REPEAT_MS),                    -- add eax, REPEAT_MS
            0xA3, itob(nextToggle),                   -- mov [nextToggle], eax
            0x80, 0x35, itob(down), 0x01,             -- xor byte [down], 1
            0x74, 0x29,                               -- jz release
            0x80, 0x89, 0xFA, 0x01, 0x00, 0x00, 0x01, -- or byte [ecx+1FA], 1
            0xEB, 0x27,                               -- jmp done
            -- stop:
            0x80, 0x3D, itob(active), 0x00,           -- cmp byte [active], 0
            0x74, 0x1E,                               -- je done
            0xC6, 0x05, itob(active), 0x00,           -- mov byte [active], 0
            0x80, 0x3D, itob(down), 0x00,             -- cmp byte [down], 0
            0x74, 0x0E,                               -- je done
            0xC6, 0x05, itob(down), 0x00,             -- mov byte [down], 0
            -- release:
            0x80, 0xA1, 0xFA, 0x01, 0x00, 0x00, 0xFE, -- and byte [ecx+1FA], FE
            -- done:
            0x59,                                     -- pop ecx

            -- Original overwritten instructions at hook_point
            0x55,               -- push ebp
            0x56,               -- push esi
            0x57,               -- push edi
            0x8B, 0xF1,         -- mov esi, ecx

            -- Jump back to hook_point + 5 (since we replaced 5 bytes)
            0xE9, function(address)
                return itob(getRelativeAddress(address, hook_point + 5, -4))
            end
        }

        -- Calculate code size and allocate memory for the hook code
        local codeSize = calculateCodeSize(code)
        local codeAddr = allocateCode(codeSize)
        writeCode(codeAddr, code)

        -- Overwrite original code with jump to our hook
        local jmpToHook = {
            0xE9, function(address)
                return itob(getRelativeAddress(address, codeAddr, -4))
            end
        }
        writeCode(hook_point, jmpToHook)

    end,

    disable = function(self, config)
        return false, "not implemented"
    end,

}
