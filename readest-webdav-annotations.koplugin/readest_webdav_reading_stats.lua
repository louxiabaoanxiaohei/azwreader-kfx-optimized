local DataStorage = require("datastorage")
local SQ3 = require("lua-ljsqlite3/init")
local json = require("rapidjson")
local sha2 = require("ffi/sha2")
local Dav = require("readest_webdav_annotation_dav")

local Stats = {}

local validPage = [[
    p.start_time > 0 AND p.duration > 0 AND p.page > 0 AND p.total_pages > 0
    AND length(b.md5) = 32 AND lower(b.md5) NOT GLOB '*[^0-9a-f]*'
]]
local monthsQuery = [[
    SELECT DISTINCT strftime('%Y-%m', p.start_time, 'unixepoch') AS month
    FROM page_stat_data p JOIN book b ON b.id = p.id_book
    WHERE ]] .. validPage .. [[
    ORDER BY month
]]
local eventsQuery = [[
    WITH bounds AS (
        SELECT CAST(strftime('%s', ?1 || '-01') AS INTEGER) AS start,
            CAST(strftime('%s', ?1 || '-01', '+1 month') AS INTEGER) AS stop
    )
    SELECT lower(b.md5), b.title, b.authors, p.page, p.start_time, p.duration, p.total_pages
    FROM page_stat_data p JOIN book b ON b.id = p.id_book CROSS JOIN bounds
    WHERE p.start_time >= bounds.start AND p.start_time < bounds.stop AND ]] .. validPage .. [[
    ORDER BY lower(b.md5), p.start_time, p.page, p.duration DESC, b.id
]]

local function readRows(sql, month, consume)
    local ok, conn = pcall(SQ3.open, DataStorage:getSettingsDir() .. "/statistics.sqlite3", "ro")
    if not ok then
        return nil, "Could not open the KOReader reading statistics database."
    end
    local stmt
    local success = pcall(function()
        stmt = conn:prepare(sql)
        if month then stmt:bind(month) end
        local row = stmt:step()
        while row do
            consume(row)
            row = stmt:step()
        end
    end)
    if stmt then stmt:close() end
    conn:close()
    if not success then
        return nil, "Could not read the KOReader reading statistics database."
    end
    return true
end

local function readMonth(month)
    local books, events, seenBooks = {}, {}, {}
    local lastHash, lastStart, lastPage
    local ok, err = readRows(eventsQuery, month, function(row)
        local hash = row[1]:lower()
        local page, startTime = tonumber(row[4]), tonumber(row[5])
        -- Rows for the same physical book can survive under different titles.
        -- The query puts the longest duration for that page visit first.
        if hash == lastHash and startTime == lastStart and page == lastPage then return end
        lastHash, lastStart, lastPage = hash, startTime, page
        if not seenBooks[hash] then
            seenBooks[hash] = true
            books[#books + 1] = { bookHash = hash, title = row[2] or "", authors = row[3] or "" }
        end
        events[#events + 1] = {
            bookHash = hash, page = page, startTime = startTime,
            duration = tonumber(row[6]), totalPages = tonumber(row[7]),
        }
    end)
    if not ok then return nil, nil, err end
    return books, events
end

function Stats.upload(account, root, deviceId, acknowledged)
    local months = {}
    local ok, err = readRows(monthsQuery, nil, function(row)
        local month = row[1]
        if type(month) == "string" and month:match("^%d%d%d%d%-%d%d$") then
            months[#months + 1] = month
        end
    end)
    if not ok then return nil, err end
    local result = { months = 0, records = 0, hasHistory = #months > 0 }
    for _, month in ipairs(months) do
        local books, events, readError = readMonth(month)
        if not books then return nil, readError end
        if #events > 0 then
            local body = json.encode({
                version = 1, deviceId = deviceId, month = month,
                books = json.array(books), events = json.array(events),
            }, { sort_keys = true })
            if not body then return nil, "Could not encode reading statistics." end
            local digest = sha2.sha256(body)
            if acknowledged[month] ~= digest then
                local sent, uploadError = Dav.publishReadingStats(account, root, deviceId, month, body)
                if not sent then return nil, uploadError end
                acknowledged[month] = digest
                result.months = result.months + 1
                result.records = result.records + #events
            end
        end
    end
    return result
end

return Stats
