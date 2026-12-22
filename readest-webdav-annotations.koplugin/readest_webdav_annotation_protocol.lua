local Protocol = {}

function Protocol.validId(value)
    return type(value) == "string" and #value <= 128 and value:match("^[A-Za-z0-9_-]+$") ~= nil
end

function Protocol.validHash(value)
    return type(value) == "string" and #value == 32 and value:match("^[0-9a-f]+$") ~= nil
end

function Protocol.isDeviceFile(value)
    return type(value) == "string" and Protocol.validId(value:match("^device%-([A-Za-z0-9_-]+)%.json$"))
end

local function isTimestamp(value)
    return type(value) == "number" and value >= 0 and value <= 9007199254740991 and value % 1 == 0
end

local function isPointer(value)
    return type(value) == "string" and value:sub(1, 1) == "/" and not value:find("%z")
end

local styles = { highlight = true, underline = true, squiggly = true }
local noteFields = { "id", "xpointer0", "xpointer1", "text", "note", "style", "color",
    "createdAt", "updatedAt", "deletedAt" }

function Protocol.decodeSnapshot(snapshot, bookHash)
    if type(snapshot) ~= "table" or snapshot.version ~= 1 or snapshot.bookHash ~= bookHash
            or type(snapshot.notes) ~= "table" then
        return
    end
    local notes = {}
    local count = #snapshot.notes
    for index, raw in pairs(snapshot.notes) do
        if type(index) ~= "number" or index % 1 ~= 0 or index < 1 or index > count
                or type(raw) ~= "table" or not Protocol.validId(raw.id)
                or notes[raw.id] or not isTimestamp(raw.updatedAt) then
            return
        end
        if raw.deletedAt ~= nil then
            if not isTimestamp(raw.deletedAt) or raw.deletedAt == 0 then
                return
            end
            notes[raw.id] = { id = raw.id, updatedAt = raw.updatedAt, deletedAt = raw.deletedAt }
        else
            if not isPointer(raw.xpointer0) or not isPointer(raw.xpointer1)
                    or type(raw.text) ~= "string" or type(raw.note) ~= "string" or not styles[raw.style]
                    or (raw.color ~= nil and type(raw.color) ~= "string") or not isTimestamp(raw.createdAt) then
                return
            end
            local note = {}
            for _, field in ipairs(noteFields) do
                note[field] = raw[field]
            end
            notes[note.id] = note
        end
    end
    -- A decoded array must be dense.
    for index = 1, count do
        if snapshot.notes[index] == nil then
            return
        end
    end
    return notes
end

function Protocol.revision(note)
    return math.max(note.updatedAt, note.deletedAt or 0)
end

local function deviceAfter(a, b)
    for i = 1, math.min(#a, #b) do
        if a:byte(i) ~= b:byte(i) then
            return a:byte(i) > b:byte(i)
        end
    end
    return #a > #b
end

function Protocol.newer(a, aDevice, b, bDevice)
    local aRevision, bRevision = Protocol.revision(a), Protocol.revision(b)
    if aRevision ~= bRevision then
        return aRevision > bRevision
    end
    if (a.deletedAt ~= nil) ~= (b.deletedAt ~= nil) then
        return a.deletedAt ~= nil
    end
    return deviceAfter(aDevice, bDevice)
end

function Protocol.merge(state, ownFile, snapshots)
    local winners, own = {}, {}
    local function consider(note, device, pending)
        local current = winners[note.id]
        if not current or Protocol.newer(note, device, current.note, current.device) then
            winners[note.id] = { note = note, device = device, pending = pending }
        end
    end
    -- Saved accepted versions protect against missing peer files and stale listings.
    for _, known in pairs(state.known) do
        consider(known.note, known.device)
    end
    for device, notes in pairs(snapshots) do
        for id, note in pairs(notes) do
            consider(note, device)
            if device == ownFile then
                own[id] = note
            end
        end
    end
    for _, note in pairs(state.pending) do
        consider(note, ownFile, true)
    end
    for id, winner in pairs(winners) do
        if winner.pending then
            own[id] = winner.note
        elseif winner.device == ownFile
                and (not own[id] or Protocol.newer(winner.note, ownFile, own[id], ownFile)) then
            own[id] = winner.note
        end
    end
    return winners, own
end

function Protocol.sameNote(a, b)
    if not a or not b then
        return a == b
    end
    for _, field in ipairs(noteFields) do
        if a[field] ~= b[field] then
            return false
        end
    end
    return true
end

function Protocol.orderedNotes(notes)
    local versions = {}
    for _, note in pairs(notes) do
        versions[#versions + 1] = note
    end
    table.sort(versions, function(a, b)
        return deviceAfter(b.id, a.id)
    end)
    return versions
end

return Protocol
