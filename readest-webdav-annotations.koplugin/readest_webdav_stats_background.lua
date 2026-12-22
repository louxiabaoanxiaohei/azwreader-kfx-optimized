local FFI = require("ffi/util")
local UIManager = require("ui/uimanager")
local json = require("rapidjson")

local Background = {}

function Background.run(upload, acknowledged, finish)
    local ok, path = pcall(os.tmpname)
    if not ok or not path then return false end
    -- The worker only reads the statistics database and uses WebDAV.
    -- KOReader settings are written by the parent after collecting the result.
    local pid = FFI.runInSubProcess(function()
        local success, result, err = pcall(upload, acknowledged)
        local file = io.open(path, "wb")
        if file then
            local data = json.encode({
                result = success and result or nil,
                error = success and err or nil,
                acknowledged = acknowledged,
            })
            if data then file:write(data) end
            file:close()
        end
    end)
    if not pid then
        os.remove(path)
        return false
    end
    local function collect()
        if not FFI.isSubProcessDone(pid) then
            UIManager:scheduleIn(1, collect)
            return
        end
        local response
        local file = io.open(path, "rb")
        if file then
            local data = file:read("*a")
            file:close()
            local decoded, value = pcall(json.decode, data)
            if decoded and type(value) == "table" then response = value end
        end
        os.remove(path)
        finish(response)
    end
    UIManager:scheduleIn(1, collect)
    return true
end

return Background
