local Protocol = require("readest_webdav_annotation_protocol")

local Local = {}
local ITEM_ID = "readest_webdav_annotation_id"
local STATE_KEY = "readest_webdav_annotations_v1"

local toWireStyle = { lighten = "highlight", invert = "highlight", underscore = "underline", strikeout = "squiggly" }
local fromWireStyle = { highlight = "lighten", underline = "underscore", squiggly = "strikeout" }
local toWireColor = {
    yellow = "yellow", red = "red", green = "green", blue = "blue", purple = "violet",
    orange = "#ff8800", cyan = "#00bcd4", olive = "#808000", gray = "#9e9e9e",
}
local fromWireColor = {}
for native, wire in pairs(toWireColor) do
    fromWireColor[wire] = native
end

function Local.supports(ui)
    local doc = ui.document
    return ui.rolling and ui.annotation and ui.doc_settings and doc
        and type(doc.file) == "string" and doc.file:lower():match("%.kfx$")
        and type(doc.isXPointerInDocument) == "function"
        and type(doc.getTextFromXPointers) == "function"
end

function Local.readState(ui)
    local state = ui.doc_settings:readSetting(STATE_KEY)
    if type(state) == "table" and type(state.known) == "table" and type(state.pending) == "table" then
        return state
    end
end

function Local.save(ui, state)
    ui.doc_settings:saveSetting(STATE_KEY, state)
    ui.doc_settings:saveSetting("annotations", ui.annotation.annotations)
end

local function parseDate(value, fallback)
    if type(value) ~= "string" then
        return fallback
    end
    local year, month, day, hour, min, sec = value:match("^(%d+)-(%d+)-(%d+) (%d+):(%d+):(%d+)$")
    return year and 1000 * os.time({
        year = tonumber(year), month = tonumber(month), day = tonumber(day),
        hour = tonumber(hour), min = tonumber(min), sec = tonumber(sec),
    }) or fallback
end

local function stamp(state, id, now)
    local pending, known = state.pending[id], state.known[id]
    -- Keep repeated edits by this device ordered even within the same millisecond.
    if pending then
        now = math.max(now, Protocol.revision(pending) + 1)
    end
    if known and known.device == state.device then
        now = math.max(now, Protocol.revision(known.note) + 1)
    end
    return now
end

local function colorForItem(item, prior)
    if prior and (fromWireColor[prior.color] or "yellow") == (item.color or "yellow") then
        return prior.color
    end
    return toWireColor[item.color or "yellow"]
end

local function descriptor(item, id, prior, now)
    local created = prior and prior.createdAt or parseDate(item.datetime, now)
    return {
        id = id, xpointer0 = item.pos0, xpointer1 = item.pos1, text = item.text or "",
        note = item.note or "", style = toWireStyle[item.drawer], color = colorForItem(item, prior),
        createdAt = created, updatedAt = prior and prior.updatedAt or parseDate(item.datetime_updated, created),
    }
end

function Local.capture(ui, state, now, newId, eventItem)
    local seen = {}
    for _, item in ipairs(ui.annotation.annotations) do
        local id = item[ITEM_ID]
        local supported = toWireStyle[item.drawer] and not item.is_tmp
            and type(item.pos0) == "string" and type(item.pos1) == "string"
            and item.pos0:sub(1, 1) == "/" and item.pos1:sub(1, 1) == "/"
        if supported then
            if not Protocol.validId(id) or seen[id] then
                id = newId()
                item[ITEM_ID] = id
            end
            local known = state.known[id]
            local prior = state.pending[id] or (known and known.note)
            local note = descriptor(item, id, prior, now)
            if not Protocol.sameNote(note, prior) then
                if prior then
                    local native = parseDate(item.datetime_updated, 0)
                    if item == eventItem or native <= math.floor(prior.updatedAt / 1000) * 1000 then
                        native = now
                    end
                    note.updatedAt = stamp(state, id, native)
                elseif item == eventItem then
                    note.updatedAt = now
                end
                state.pending[id] = note
            end
        end
        if Protocol.validId(id) then
            seen[id] = true
        end
    end
    local missing = {}
    for id, known in pairs(state.known) do
        if not seen[id] and not known.note.deletedAt and not state.pending[id] then
            missing[id] = true
        end
    end
    for id, note in pairs(state.pending) do
        if not seen[id] and not note.deletedAt then
            missing[id] = true
        end
    end
    for id in pairs(missing) do
        local deletedAt = stamp(state, id, now)
        state.pending[id] = { id = id, updatedAt = deletedAt, deletedAt = deletedAt }
    end
end

local function cleanText(text)
    for _, space in ipairs({ "\194\160", "\226\128\130", "\226\128\131", "\226\128\137", "\226\128\175",
            "\227\128\128" }) do
        text = text:gsub(space, " ")
    end
    -- CREngine inserts paragraph breaks that DOM Range.toString omits.
    return (text:gsub("\194\173", ""):gsub("\226\128\139", ""):gsub("%s+", ""))
end

local function validAnchor(doc, note)
    if not doc:isXPointerInDocument(note.xpointer0) or not doc:isXPointerInDocument(note.xpointer1)
            or doc:compareXPointers(note.xpointer0, note.xpointer1) ~= 1 then
        return false
    end
    local selected = doc:getTextFromXPointers(note.xpointer0, note.xpointer1)
    return type(selected) == "string" and cleanText(selected) ~= "" and cleanText(selected) == cleanText(note.text)
end

local function itemFromNote(ui, note, previous)
    local item = {}
    if previous then
        for key, value in pairs(previous) do
            item[key] = value
        end
    end
    item[ITEM_ID] = note.id
    item.pos0 = note.xpointer0
    item.pos1 = note.xpointer1
    item.page = note.xpointer0
    item.text = note.text
    item.note = note.note ~= "" and note.note or nil
    item.drawer = fromWireStyle[note.style]
    item.color = fromWireColor[note.color] or "yellow"
    item.datetime = os.date("%Y-%m-%d %H:%M:%S", math.floor(note.createdAt / 1000))
    item.datetime_updated = os.date("%Y-%m-%d %H:%M:%S", math.floor(note.updatedAt / 1000))
    item.chapter = ui.toc:getTocTitleByPage(item.page)
    item.pageno = ui.document:getPageFromXPointer(item.page)
    item.pageref = ui.annotation:getPageRef(item.page, item.pageno)
    return item
end

function Local.prepare(ui, state, winners)
    local nextItems, nextKnown, nextPending = {}, {}, {}
    local existing, replacements = {}, {}
    local changed, skipped = 0, 0
    for _, item in ipairs(ui.annotation.annotations) do
        if item[ITEM_ID] then
            existing[item[ITEM_ID]] = item
        end
    end
    for id, winner in pairs(winners) do
        local note, previous = winner.note, existing[id]
        local known = state.known[id]
        local current = state.pending[id] or (known and known.note)
        if not winner.pending and not note.deletedAt
                and (not previous or not Protocol.sameNote(note, current)) then
            if validAnchor(ui.document, note) then
                replacements[id] = itemFromNote(ui, note, previous)
            else
                skipped = skipped + 1
                nextKnown[id] = known
                nextPending[id] = state.pending[id]
            end
        elseif note.deletedAt and previous then
            replacements[id] = false
        end
        if replacements[id] ~= nil then
            changed = changed + 1
        end
        if winner.pending or note.deletedAt or replacements[id]
                or (previous and Protocol.sameNote(note, current)) then
            nextKnown[id] = { note = note, device = winner.device }
        end
    end
    for _, item in ipairs(ui.annotation.annotations) do
        local replacement = replacements[item[ITEM_ID]]
        if replacement == nil then
            nextItems[#nextItems + 1] = item
        elseif replacement then
            nextItems[#nextItems + 1] = replacement
        end
    end
    for id, item in pairs(replacements) do
        if item and not existing[id] then
            nextItems[#nextItems + 1] = item
        end
    end
    if changed > 0 then
        ui.annotation:sortItems(nextItems)
    end
    return nextItems, {
        bookHash = state.bookHash, device = state.device, known = nextKnown, pending = nextPending,
    }, changed, skipped
end

return Local
