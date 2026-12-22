-- Manual two-way union of verified KFX annotations for the open book.
-- Sync runs only from the existing native-sync action; use ordinary KOReader
-- annotations and the standard modification event so Readest sees the same
-- data as when the user highlights or adds a note.
local Extractor = require("kfxextractor")
local Dom = require("kfxsync_dom")
local Native = require("kfxsync_sidecar")
local Store = require("kfxsync_annotation_store")
local UIManager = require("ui/uimanager")
local Event = require("ui/event")
local util = require("util")
local dump = require("dump")

local M = {}
local SYNC_STATE = "kfx_native_annotations_v1"

local function key(first, last)
    return tostring(first.pid) .. ":" .. tostring(last.pid)
end

local function date_ms(value, fallback)
    if type(value) ~= "string" then return fallback end
    local y, m, d, h, mi, s = value:match("^(%d+)-(%d+)-(%d+) (%d+):(%d+):(%d+)$")
    if not y then return fallback end
    local ok, stamp = pcall(os.time, { year = tonumber(y), month = tonumber(m), day = tonumber(d),
        hour = tonumber(h), min = tonumber(mi), sec = tonumber(s) })
    return ok and stamp and stamp * 1000 or fallback
end

local function date_string(value)
    local stamp = type(value) == "number" and math.floor(value / 1000) or os.time()
    if stamp < 0 then stamp = os.time() end
    return os.date("%Y-%m-%d %H:%M:%S", stamp)
end

local function no_note(value)
    return type(value) ~= "string" or value == ""
end

local function same_text(a, b)
    return type(a) == "string" and type(b) == "string"
        and Dom.normalizedText(a) ~= "" and Dom.normalizedText(a) == Dom.normalizedText(b)
end

-- Native notes normally occupy the last two characters of a highlight. Pair
-- by containment, preferring matching end and then the narrowest range.
-- Ambiguous associations remain in native state; no guessed note is exported.
local function native_entries(records)
    local entries, highlights = {}, {}
    local skipped = 0
    for _, record in ipairs(records) do
        if record.kind == "highlight" then
            local id = key(record.first, record.last)
            if entries[id] then
                entries[id].conflict = true
                skipped = skipped + 1
            else
                local entry = { first = record.first, last = record.last, created = record.created,
                    modified = record.modified, highlight = true }
                entries[id] = entry
                highlights[#highlights + 1] = entry
            end
        end
    end
    for _, note in ipairs(records) do
        if note.kind == "note" and not no_note(note.note) then
            local best, score, ambiguous
            for _, entry in ipairs(highlights) do
                if entry.first.pid <= note.first.pid and entry.last.pid >= note.last.pid then
                    local rank = (entry.last.pid == note.last.pid and 0 or 4294967296)
                        + entry.last.pid - entry.first.pid
                    if not score or rank < score then
                        best, score, ambiguous = entry, rank, false
                    elseif rank == score then
                        ambiguous = true
                    end
                end
            end
            if ambiguous then
                skipped = skipped + 1
                for _, entry in ipairs(highlights) do
                    if entry.first.pid <= note.first.pid and entry.last.pid >= note.last.pid then entry.conflict = true end
                end
            else
                if not best then
                    local id = key(note.first, note.last)
                    best = entries[id]
                    if not best then
                        best = { first = note.first, last = note.last, created = note.created, modified = note.modified }
                        entries[id] = best
                    end
                end
                if best.note and best.note ~= note.note then
                    best.conflict = true
                    skipped = skipped + 1
                else
                    best.note = note.note
                    best.modified = math.max(best.modified or 0, note.modified or 0)
                end
            end
        end
    end
    return entries, skipped
end

local function from_local(doc, item, resolve, session)
    if not item.drawer or item.is_tmp or type(item.pos0) ~= "string" or type(item.pos1) ~= "string" then return nil end
    if doc:compareXPointers(item.pos0, item.pos1) ~= 1 then return nil end
    local selected = doc:getTextFromXPointers(item.pos0, item.pos1, false)
    if not same_text(selected, item.text) then return nil end
    local inclusive_end = doc:getPrevVisibleChar(item.pos1)
    if type(inclusive_end) ~= "string" then return nil end
    local first = Dom.fromXPointer(doc._azw_render_file, doc, item.pos0, session)
    local last = Dom.fromXPointer(doc._azw_render_file, doc, inclusive_end, session)
    if not first or not last then return nil end
    first, last = resolve(first), resolve(last)
    if not first or not last or first.pid > last.pid then return nil end
    local source = Dom.rangeText(doc._azw_render_file, first, last, session)
    if not same_text(source, selected) then return nil end
    local tail = last
    if not no_note(item.note) and first.pid < last.pid then
        local previous = doc:getPrevVisibleChar(inclusive_end)
        if type(previous) == "string" then
            local position = Dom.fromXPointer(doc._azw_render_file, doc, previous, session)
            position = position and resolve(position)
            if position and position.pid == last.pid - 1 and position.pid >= first.pid then tail = position end
        end
    end
    local created = date_ms(item.datetime, os.time() * 1000)
    return { item = item, first = first, last = last, tail = tail, text = selected, note = item.note,
        created = created, modified = date_ms(item.datetime_updated, created) }
end

local function validate_native(doc, entry, resolve, session)
    local first, last = resolve(entry.first), resolve(entry.last)
    if not first or not last or first.pid > last.pid then return nil end
    local source = Dom.rangeText(doc._azw_render_file, first, last, session)
    if not source or Dom.normalizedText(source) == "" then return nil end
    return first, last, source
end

local function to_local(ui, entry, resolve, session)
    local doc = ui.document
    local first, last, source = validate_native(doc, entry, resolve, session)
    if not first then return nil end
    local pos0 = Dom.toXPointer(doc._azw_render_file, doc, first, session)
    local inclusive_end = Dom.toXPointer(doc._azw_render_file, doc, last, session)
    if not pos0 or not inclusive_end then return nil end
    local pos1 = doc:getNextVisibleChar(inclusive_end)
    if type(pos1) ~= "string" or doc:compareXPointers(pos0, pos1) ~= 1 then return nil end
    local selected = doc:getTextFromXPointers(pos0, pos1, false)
    if not same_text(selected, source) then return nil end
    return { page = pos0, pos0 = pos0, pos1 = pos1, text = util.cleanupSelectedText(selected),
        note = entry.note, drawer = "lighten", color = "yellow",
        datetime = date_string(entry.created), datetime_updated = date_string(entry.modified),
        chapter = ui.toc:getTocTitleByPage(pos0) }
end

local function snapshot_items(annotations)
    local snapshot = {}
    for i, item in ipairs(annotations) do
        snapshot[i] = { item = item, pos0 = item.pos0, pos1 = item.pos1, text = item.text,
            note = item.note, drawer = item.drawer, color = item.color, temp = item.is_tmp }
    end
    return snapshot
end

local function unchanged(annotations, snapshot)
    if #annotations ~= #snapshot then return false end
    for i, item in ipairs(annotations) do
        local previous = snapshot[i]
        if previous.item ~= item or previous.pos0 ~= item.pos0 or previous.pos1 ~= item.pos1
                or previous.text ~= item.text or previous.note ~= item.note or previous.drawer ~= item.drawer
                or previous.color ~= item.color or previous.temp ~= item.is_tmp then return false end
    end
    return true
end

local function native_record(kind, entry)
    return { kind = kind, first = kind == "note" and entry.tail or entry.first, last = entry.last,
        note = kind == "note" and entry.note or nil, created = entry.created, modified = entry.modified }
end

function M.prepare(ui, progress)
    if not ui.annotation or type(ui.annotation.annotations) ~= "table" then return nil, "KOReader annotations unavailable" end
    local doc = ui.document
    local rare, err = Native.readRareState(doc.file, progress)
    if not rare then return nil, err end
    local decoded, decode_error = Store.parse(rare.data)
    if not decoded then return nil, decode_error end
    local known = ui.doc_settings:readSetting(SYNC_STATE)
    if type(known) ~= "table" then known = {} end
    local plan = { rare = rare, items = snapshot_items(ui.annotation.annotations),
        added_local = {}, updated_local = {}, added_native = {}, known = {}, known_changed = false,
        skipped = decoded.unsupported, conflict = 0, native_highlights = 0, native_notes = 0 }
    for id, value in pairs(known) do plan.known[id] = value end
    local function remember(id, note)
        local value = note or ""
        if type(plan.known[id]) ~= "table" or plan.known[id].note ~= value then
            plan.known[id] = { note = value }
            plan.known_changed = true
        end
    end
    local mapped, map_error = Extractor.withNativePositions(doc.file, function(resolve)
        local session = { strict = true }
        local local_entries, failed_text = {}, {}
        for _, item in ipairs(ui.annotation.annotations) do
            if item.drawer and not item.is_tmp then
                local ok, entry = pcall(from_local, doc, item, resolve, session)
                if not ok or not entry then
                    plan.skipped = plan.skipped + 1
                    if type(item.text) == "string" then failed_text[Dom.normalizedText(item.text)] = true end
                else
                    local id = key(entry.first, entry.last)
                    if local_entries[id] then local_entries[id].conflict = true else local_entries[id] = entry end
                end
            end
        end
        local remote, skipped = native_entries(decoded.records)
        plan.skipped = plan.skipped + skipped
        local native_keys = {}
        for _, record in ipairs(decoded.records) do native_keys[record.kind .. ":" .. key(record.first, record.last)] = true end
        local function queue_native(record)
            local id = record.kind .. ":" .. key(record.first, record.last)
            if native_keys[id] then return false end
            native_keys[id] = true
            plan.added_native[#plan.added_native + 1] = record
            if record.kind == "highlight" then plan.native_highlights = plan.native_highlights + 1
            else plan.native_notes = plan.native_notes + 1 end
            return true
        end
        local ids = {}
        for id in pairs(local_entries) do ids[id] = true end
        for id in pairs(remote) do ids[id] = true end
        local ordered = {}
        for id in pairs(ids) do ordered[#ordered + 1] = id end
        table.sort(ordered)
        for _, id in ipairs(ordered) do
            local local_entry, native_entry = local_entries[id], remote[id]
            if (local_entry and local_entry.conflict) or (native_entry and native_entry.conflict) then
                plan.conflict = plan.conflict + 1
            elseif local_entry and native_entry then
                local ok, first, last, native_text = pcall(validate_native, doc, native_entry, resolve, session)
                if not ok or not first or not same_text(native_text, local_entry.text) then
                    plan.skipped = plan.skipped + 1
                elseif (local_entry.note or "") == (native_entry.note or "") then
                    remember(id, local_entry.note)
                elseif known[id] and (type(known[id]) ~= "table" or known[id].note ~= "") then
                    -- Previously merged notes may have been edited/deleted
                    -- independently. Preserve both versions in this release.
                    plan.conflict = plan.conflict + 1
                elseif no_note(local_entry.note) then
                    plan.updated_local[#plan.updated_local + 1] = { item = local_entry.item,
                        note = native_entry.note, modified = native_entry.modified }
                    remember(id, native_entry.note)
                elseif no_note(native_entry.note) then
                    if queue_native(native_record("note", local_entry)) then remember(id, local_entry.note)
                    else plan.conflict = plan.conflict + 1 end
                else
                    plan.conflict = plan.conflict + 1
                end
            elseif known[id] then
                -- Avoid resurrecting a previously synchronized highlight
                -- removed on either side. Deletion propagation is separate.
                plan.conflict = plan.conflict + 1
            elseif local_entry then
                local highlight = native_record("highlight", local_entry)
                local note = not no_note(local_entry.note) and native_record("note", local_entry) or nil
                local duplicate_note = note and native_keys[note.kind .. ":" .. key(note.first, note.last)]
                if duplicate_note or not queue_native(highlight) then
                    plan.conflict = plan.conflict + 1
                else
                    if note then queue_native(note) end
                    remember(id, local_entry.note)
                end
            elseif native_entry then
                local ok, imported = pcall(to_local, ui, native_entry, resolve, session)
                if not ok or not imported or failed_text[Dom.normalizedText(imported.text)] then
                    plan.skipped = plan.skipped + 1
                else
                    plan.added_local[#plan.added_local + 1] = imported
                    remember(id, imported.note)
                end
            end
        end
        return plan
    end)
    if not mapped then return nil, map_error end
    local encoded, encode_error = Store.rewrite(rare.data, plan.added_native)
    if not encoded then return nil, encode_error end
    plan.encoded = encoded
    return plan
end

function M.summary(plan)
    local result = string.format("笔记划线：导入 %d 条，补充笔记 %d 条；写入 Kindle %d 条划线、%d 条笔记。",
        #plan.added_local, #plan.updated_local, plan.native_highlights, plan.native_notes)
    if plan.skipped > 0 then result = result .. string.format("\n定位失败或不支持 %d 条。", plan.skipped) end
    if plan.conflict > 0 then result = result .. string.format("\n存在冲突或历史删除 %d 条，保留双方内容。", plan.conflict) end
    return result
end

function M.hasChanges(plan)
    return #plan.added_local > 0 or #plan.updated_local > 0 or #plan.added_native > 0 or plan.known_changed
end

function M.apply(ui, plan)
    if not unchanged(ui.annotation.annotations, plan.items) then return nil, "KOReader 批注已改变，请重新同步" end
    local current, err = Native.readRareState(ui.document.file)
    if not current or current.path ~= plan.rare.path or current.data ~= plan.rare.data then
        return nil, err or "Kindle 批注已改变，请重新同步"
    end
    local local_changed = #plan.added_local > 0 or #plan.updated_local > 0 or plan.known_changed
    if local_changed then
        local data = "return " .. dump(ui.doc_settings.data, nil, true)
        local backup, backup_error = Native.backupLocalAnnotations(ui.document.file, data)
        if not backup then return nil, "KOReader 批注备份失败：" .. tostring(backup_error) end
    end
    if #plan.added_native > 0 then
        local written, write_error = Native.writeRareState(ui.document.file, plan.rare, plan.encoded)
        if not written then return nil, write_error end
    end
    if local_changed then
        local first_item, first_index, highlights, notes = nil, nil, 0, 0
        for _, item in ipairs(plan.added_local) do
            local index = ui.annotation:addItem(item)
            if not first_item then first_item, first_index = item, index end
            if no_note(item.note) then highlights = highlights + 1 else notes = notes + 1 end
        end
        for _, change in ipairs(plan.updated_local) do
            change.item.note = change.note
            change.item.datetime_updated = date_string(change.modified)
            if not first_item then first_item, first_index = change.item, 1 end
            highlights, notes = highlights - 1, notes + 1
        end
        ui.doc_settings:saveSetting("annotations", ui.annotation.annotations)
        if first_item then
            -- Readest captures the whole annotation array on this event, and
            -- ZenOS and Statistics refresh their normal caches/counters.
            ui:handleEvent(Event:new("AnnotationsModified", { first_item, index_modified = first_index,
                nb_highlights_added = highlights, nb_notes_added = notes }))
        end
        ui.doc_settings:saveSetting(SYNC_STATE, plan.known)
        if not ui.doc_settings:flush(nil, true) then return nil, "KOReader 批注保存未确认，备份已保留" end
        if first_item then
            if ui.view and ui.view.footer then ui.view.footer:maybeUpdateFooter() end
            UIManager:setDirty(ui.dialog, "ui")
        end
    end
    return true
end

return M
