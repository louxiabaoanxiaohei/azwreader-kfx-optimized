-- Kindle per-book KRDS rare-state annotation cache. The 5.19.2 device
-- sample uses groups 1 (highlight) and 2 (typed note); preserve all other
-- objects and font/reader state exactly, and keep native endpoints inclusive.
local Codec = require("kfxsync_codec")
local Native = require("kfxsync_sidecar")

local M = {}
local names = { [1] = "annotation.personal.highlight", [2] = "annotation.personal.note" }
local kinds = { highlight = 1, note = 2 }
local template = "0\239\191\1880"

local function int(n) return { tag = 1, value = n } end
local function long(n) return { tag = 2, value = n } end
local function string_value(value)
    return { tag = 3, value = value, empty = false }
end
local function object(name, values)
    return { tag = -2, value = { name = name, values = values } }
end

local function decode_record(node, kind)
    if node.tag ~= -2 or node.value.name ~= names[kind] then return nil end
    local v = node.value.values
    if #v ~= (kind == 1 and 5 or 6) or v[1].tag ~= 3 or v[2].tag ~= 3
            or v[3].tag ~= 2 or v[4].tag ~= 2 or v[5].tag ~= 3
            or (kind == 2 and v[6].tag ~= 3) then return nil end
    local first, last = Native.decodePosition(v[1].value), Native.decodePosition(v[2].value)
    if not first or not last or first.pid > last.pid then return nil end
    return { kind = kind == 1 and "highlight" or "note", first = first, last = last,
        created = v[3].value, modified = v[4].value, note = kind == 2 and v[6].value or nil }
end

local function record_key(record)
    return record.kind .. ":" .. record.first.pid .. ":" .. record.last.pid
end

function M.parse(data)
    local store, err = Codec.parse(data)
    if not store then return nil, err end
    if Codec.encode(store) ~= data then return nil, "native annotations cannot be round-tripped" end
    local caches = Codec.objects(store, "annotation.cache.object")
    if #caches > 1 then return nil, "multiple native annotation caches" end
    local result = { store = store, cache = caches[1], groups = {}, records = {}, unsupported = 0 }
    if not result.cache then return result end
    local v = result.cache.values
    -- Kindle also serializes an empty annotation cache as an object with
    -- no values (rather than a map with an explicit zero count).
    if #v == 0 then return result end
    local count = v[1]
    if not count or count.tag ~= 1 or count.value < 0 or #v ~= 1 + 2 * count.value then
        return nil, "unsupported native annotation map"
    end
    for i = 2, #v, 2 do
        local key, node = v[i], v[i + 1]
        if key.tag ~= 1 or result.groups[key.value] ~= nil then return nil, "ambiguous native annotation group" end
        local group = { node = node, supported = names[key.value] ~= nil }
        result.groups[key.value] = group
        if group.supported then
            if node.tag ~= -2 or node.value.name ~= "saved.avl.interval.tree" then
                return nil, "unsupported native annotation tree"
            end
            local items = node.value.values
            if not items[1] or items[1].tag ~= 1 or items[1].value ~= #items - 1 then
                return nil, "invalid native annotation tree count"
            end
            for j = 2, #items do
                local record = decode_record(items[j], key.value)
                if record then
                    result.records[#result.records + 1] = record
                else
                    result.unsupported = result.unsupported + 1
                    group.supported = false
                end
            end
        end
    end
    return result
end

local function get_group(snapshot, kind)
    if not snapshot.cache then
        local cache = object("annotation.cache.object", { int(0) })
        local index = #snapshot.store.values + 1
        for i, node in ipairs(snapshot.store.values) do
            if node.tag == -2 and node.value.name == "ReaderMetrics" then index = i; break end
        end
        table.insert(snapshot.store.values, index, cache)
        snapshot.store.count.value = #snapshot.store.values
        snapshot.cache = cache.value
    end
    local group = snapshot.groups[kind]
    if group then
        if not group.supported then return nil end
        return group.node.value.values
    end
    local node = object("saved.avl.interval.tree", { int(0) })
    local v = snapshot.cache.values
    if #v == 0 then v[1] = int(0) end
    local index = #v + 1
    for i = 2, #v, 2 do
        if v[i].value > kind then index = i; break end
    end
    table.insert(v, index, int(kind))
    table.insert(v, index + 1, node)
    v[1].value = v[1].value + 1
    snapshot.groups[kind] = { node = node, supported = true }
    return node.value.values
end

local function make_record(record, kind)
    local first, last = Native.encodePosition(record.first), Native.encodePosition(record.last)
    if not first or not last or record.first.pid > record.last.pid then return nil end
    if type(record.created) ~= "number" or type(record.modified) ~= "number" then return nil end
    local values = { string_value(first), string_value(last), long(record.created),
        long(record.modified), string_value(template) }
    if kind == 2 then
        if type(record.note) ~= "string" or record.note == "" or #record.note > 65535 then return nil end
        values[6] = string_value(record.note)
    end
    return object(names[kind], values)
end

function M.rewrite(data, additions)
    local snapshot, err = M.parse(data)
    if not snapshot then return nil, err end
    if #additions == 0 then return data end
    local seen, inserted = {}, 0
    for _, record in ipairs(snapshot.records) do seen[record_key(record)] = true end
    for _, record in ipairs(additions) do
        local kind = kinds[record.kind]
        if not kind then return nil, "unsupported annotation type" end
        local key = record_key(record)
        if seen[key] then return nil, "duplicate native annotation range" end
        local items = get_group(snapshot, kind)
        local node = make_record(record, kind)
        if not items or not node then return nil, "cannot safely encode annotation" end
        -- Keep existing records' relative order and insert in the same
        -- increasing position order used by the native interval tree.
        local index = #items + 1
        for j = 2, #items do
            local existing = decode_record(items[j], kind)
            if not existing then return nil, "unsupported annotation in target tree" end
            if existing.first.pid > record.first.pid then index = j; break end
        end
        table.insert(items, index, node)
        items[1].value = #items - 1
        seen[key] = true
        inserted = inserted + 1
    end
    local encoded = Codec.encode(snapshot.store)
    if type(encoded) ~= "string" then return nil, "could not encode annotations" end
    local checked, check_error = M.parse(encoded)
    if not checked or #checked.records ~= #snapshot.records + inserted or checked.unsupported ~= snapshot.unsupported then
        return nil, check_error or "native annotations readback failed"
    end
    local check_keys = {}
    for _, record in ipairs(checked.records) do check_keys[record_key(record)] = record end
    for _, record in ipairs(additions) do
        local actual = check_keys[record_key(record)]
        if not actual or actual.note ~= record.note or actual.first.eid ~= record.first.eid
                or actual.first.offset ~= record.first.offset or actual.last.eid ~= record.last.eid
                or actual.last.offset ~= record.last.offset then
            return nil, "native annotation endpoint or note readback failed"
        end
    end
    return encoded
end

return M
