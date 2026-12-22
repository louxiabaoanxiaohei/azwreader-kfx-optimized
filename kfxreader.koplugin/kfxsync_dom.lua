-- Resolve existing KFX HTML coordinates without regenerating or modifying
-- the document. Only the selected section is retained in memory.
local M = {}
local CHUNK = 64 * 1024

local function unescape(text)
    local values = { amp = "&", lt = "<", gt = ">", quot = '"', ["#39"] = "'" }
    return (text:gsub("&([%w#]+);", function(key) return values[key] or ("&" .. key .. ";") end))
end

local function char_count(text)
    return #(text:gsub("[\128-\191]", ""))
end

local function char_slice(text, first, last)
    local index, start_at, stop_at = 0, 1, #text + 1
    for position in text:gmatch("()[^\128-\191]") do
        if index == first then start_at = position end
        if index == last then stop_at = position; break end
        index = index + 1
    end
    return text:sub(start_at, stop_at - 1)
end

local function step_name(name, index)
    return index == 1 and name or name .. "[" .. index .. "]"
end

local function split_xpointer(xp)
    if type(xp) ~= "string" then return nil end
    local path, offset = xp:match("^(/.*)%.(%d+)$")
    if not path and xp:sub(1, 1) == "/" then path, offset = xp, 0 end
    if not path then return nil end
    local steps = {}
    for step in path:gmatch("[^/]+") do
        steps[#steps + 1] = (step:gsub("%[1%]$", ""))
    end
    if steps[1] ~= "html" or steps[2] ~= "body" then return nil end
    local section = steps[3]
    if not section then return nil end
    local index = section == "section" and 1 or tonumber(section:match("^section%[(%d+)%]$"))
    if not index then return nil end
    return "/" .. table.concat(steps, "/"), tonumber(offset), index
end

local function read_section(path, wanted_index, wanted_name)
    local file = io.open(path, "rb")
    if not file then return nil, "existing HTML cache is unavailable" end
    local buffer, eof = "", false
    -- Consume one marker, retaining only the trailing fragment needed for a
    -- split marker when skipping unrelated sections.
    local function through(marker, retain)
        local pieces = retain and {} or nil
        while true do
            local first, last = buffer:find(marker, 1, true)
            if first then
                local prefix = buffer:sub(1, first - 1)
                buffer = buffer:sub(last + 1)
                if not pieces then return true end
                pieces[#pieces + 1] = prefix
                return table.concat(pieces)
            end
            if eof then return nil end
            local keep = #marker - 1
            if #buffer > keep then
                local cut = #buffer - keep
                if pieces then pieces[#pieces + 1] = buffer:sub(1, cut) end
                buffer = buffer:sub(cut + 1)
            end
            local part = file:read(CHUNK)
            if part then buffer = buffer .. part else eof = true end
        end
    end
    local function read()
        local index = 0
        while through("<section ", false) do
            index = index + 1
            local header = through(">", true)
            if not header then break end
            local name = header:match('data%-kfx%-section="([^"]*)"')
            if name then name = unescape(name) end
            local wanted = wanted_index and index == wanted_index or wanted_name and name == wanted_name
            local body = through("</section>", wanted)
            if not body then break end
            if wanted then
                if not name then error("KFX section is missing its identity") end
                return { name = name, index = index, html = "<section " .. header .. ">" .. body .. "</section>" }
            end
        end
        error("KFX section is not in the existing HTML cache")
    end
    local ok, result = pcall(read)
    file:close()
    if not ok then return nil, tostring(result) end
    return result
end

local VOID = { img = true, br = true, hr = true, wbr = true }

local function index_section(section)
    local roots = { { tag = "body", path = "/html/body", counts = { section = section.index - 1 }, text_count = 0 } }
    local anchors, nodes, ordered = {}, {}, {}
    local function text(raw)
        if raw == "" then return end
        local parent = roots[#roots]
        parent.text_count = parent.text_count + 1
        local anchor = parent.anchor
        local value = unescape(raw)
        local node = {
            path = parent.path .. "/" .. step_name("text()", parent.text_count),
            anchor = anchor, offset = anchor and anchor.length or 0, length = char_count(value), text = value,
        }
        ordered[#ordered + 1] = node
        if not anchor then return end
        anchor.length = anchor.length + node.length
        anchor.texts[#anchor.texts + 1] = node
        nodes[node.path] = node
    end
    local function tag(raw)
        local closing = raw:match("^/(%w+)")
        if closing then
            if #roots == 1 or roots[#roots].tag ~= closing then error("unbalanced KFX HTML") end
            roots[#roots] = nil
            return
        end
        local name = raw:match("^(%w+)")
        if not name then error("unexpected KFX HTML tag") end
        local parent = roots[#roots]
        local number = (parent.counts[name] or 0) + 1
        parent.counts[name] = number
        local path = parent.path .. "/" .. step_name(name, number)
        local id = raw:match('%s+id="([^"]+)"')
        local eid = id and tonumber(id:match("^kfx%-eid%-(%d+)$"))
        local pos_eid, pos_offset
        if id then pos_eid, pos_offset = id:match("^kfx%-pos%-(%d+)%-(%d+)$") end
        local anchor = parent.anchor
        if eid then
            anchor = { eid = eid, path = path, length = 0, texts = {} }
            local prior = anchors[eid]
            if prior ~= nil then
                if prior then prior.ambiguous = true end
                anchor.ambiguous = true
                anchors[eid] = false
            else
                anchors[eid] = anchor
            end
        end
        if anchor then
            local offset = pos_eid and tonumber(pos_eid) == anchor.eid and tonumber(pos_offset) or anchor.length
            nodes[path] = { path = path, anchor = anchor, offset = offset, length = 0, element = true }
        end
        if not VOID[name] and not raw:match("/%s*$") then
            roots[#roots + 1] = { tag = name, path = path, counts = {}, text_count = 0, anchor = anchor }
        end
    end
    local pos = 1
    while true do
        local first, last, raw = section.html:find("<([^>]+)>", pos)
        if not first then text(section.html:sub(pos)); break end
        text(section.html:sub(pos, first - 1))
        tag(raw)
        pos = last + 1
    end
    if #roots ~= 1 then error("unbalanced KFX HTML section") end
    return { anchors = anchors, nodes = nodes, ordered = ordered, section = section.name, index = section.index }
end

local function get_index(path, index, name, session)
    local cached = session and session.map
    if cached and (index and cached.index == index or name and cached.section == name) then return cached end
    if session then session.map = nil end
    local section, err = read_section(path, index, name)
    if not section then return nil, err end
    local ok, result = pcall(index_section, section)
    if not ok then return nil, tostring(result) end
    if session then session.map = result end
    return result
end

local function normalized(doc, xp)
    local ok, value = pcall(doc.getNormalizedXPointer, doc, xp)
    if not ok or type(value) ~= "string" or not doc:isXPointerInDocument(value) then return nil end
    return value
end

local function same_path(doc, xp, path, offset)
    local result = normalized(doc, xp)
    local p, o = split_xpointer(result)
    if p == path and o == offset then return result end
    -- Some CRE DOM versions require an explicit [1] for the first of
    -- several same-named siblings. Normalize both spellings, and still
    -- require that they resolve to the requested logical path and offset.
    local parts = {}
    for step in path:gmatch("[^/]+") do
        if #parts >= 2 and not step:match("%[%d+%]$") then step = step .. "[1]" end
        parts[#parts + 1] = step
    end
    result = normalized(doc, "/" .. table.concat(parts, "/") .. "." .. offset)
    p, o = split_xpointer(result)
    if p == path and o == offset then return result end
end

local function verify_node(doc, node, offset)
    if node.anchor.ambiguous then return nil, "KFX element has more than one reading location" end
    local xp = same_path(doc, node.path .. "." .. offset, node.path, offset)
    if not xp then return nil, "KOReader position does not match the cached element" end
    local id = "#kfx-eid-" .. node.anchor.eid
    if not doc:isXPointerInDocument(id) then return nil, "KFX element anchor is missing in the reader" end
    local anchor_xp = normalized(doc, id)
    if anchor_xp then
        local path = split_xpointer(anchor_xp)
        if path and path ~= node.anchor.path and path:sub(1, #node.anchor.path + 1) ~= node.anchor.path .. "/" then
            return nil, "KFX anchor resolves to a different reading element"
        end
    end
    if node.element then
        if offset ~= 0 then return nil, "non-text position has an unsupported offset" end
        local page = doc:getPageFromXPointer(xp)
        local anchor_page = doc:getPageFromXPointer(id)
        if not page or not anchor_page or page ~= anchor_page then
            return nil, "element position and KFX anchor are on different pages"
        end
        return xp
    end
    if offset > node.length then return nil, "text offset outside the KFX element" end
    -- Verify actual CRE text near the location against cached source text.
    -- Normalized whitespace or a different DOM should fail closed.
    local first = math.max(0, offset - 16)
    local last = math.min(node.length, offset + 16)
    if first == last then return nil, "empty text position" end
    local a = same_path(doc, node.path .. "." .. first, node.path, first)
    local b = same_path(doc, node.path .. "." .. last, node.path, last)
    if not a or not b then return nil, "reader cannot resolve the text bounds" end
    local text = doc:getTextFromXPointers(a, b, false)
    if text ~= char_slice(node.text, first, last) then return nil, "rendered text differs from KFX position map" end
    return xp
end

-- Text matching is a fallback for differences between the cached HTML DOM
-- and CREngine's live DOM. Keep raw KFX offsets, and normalize only matching
-- text. Never substitute a guessed position based on page percentages.
local MIN_CONTEXT = 16
local CONTEXT = 96
local MAX_SECTION_BYTES = 4 * 1024 * 1024
local MAX_PAGE_STEPS = 2400

local function normalized_text(value)
    return (value:gsub("[%s%z]", "")
        :gsub("\194\160", "") -- non-breaking space
        :gsub("\194\173", "") -- soft hyphen
        :gsub("\226\128[\128-\138]", "") -- Unicode spacing
        :gsub("\226\128\139", "") -- zero-width space
        :gsub("\226\128\168", ""):gsub("\226\128\169", "")
        :gsub("\226\128\175", ""):gsub("\227\128\128", "")
        :gsub("\239\187\191", ""))
end

local function text_stream(map)
    local chunks, spans, length = {}, {}, 0
    for _, node in ipairs(map.ordered) do
        local text = normalized_text(node.text)
        if #text > 0 then
            if length + #text > MAX_SECTION_BYTES then
                return nil, "chapter exceeds the text matching memory limit"
            end
            spans[#spans + 1] = { node = node, first = length + 1, last = length + #text }
            chunks[#chunks + 1] = text
            length = length + #text
        end
    end
    return { text = table.concat(chunks), spans = spans }
end

local function unique(haystack, needle)
    if char_count(needle) < MIN_CONTEXT then return nil, "not enough unique surrounding text" end
    local first = haystack:find(needle, 1, true)
    if not first then return nil, "text context absent from this chapter" end
    if haystack:find(needle, first + 1, true) then return nil, "text context occurs more than once" end
    return first
end

local function section_of(xp)
    local _, _, index = split_xpointer(xp)
    return index
end

local function next_in_section(doc, xp, index)
    local next_xp = doc:getNextVisibleChar(xp)
    if type(next_xp) ~= "string" or next_xp == xp or section_of(next_xp) ~= index then return nil end
    return next_xp
end

local function live_text(doc, first, last)
    if first == last then return "" end
    local value = doc:getTextFromXPointers(first, last, false)
    if type(value) ~= "string" then return nil end
    return normalized_text(value)
end

local function forward_context(doc, xp, section, count)
    local last = xp
    for _ = 1, count do
        local next_xp = next_in_section(doc, last, section)
        if not next_xp then break end
        last = next_xp
    end
    return live_text(doc, xp, last)
end

local function raw_offset(node, normalized_offset)
    local offset, consumed = 0, 0
    for character in node.text:gmatch("[^\128-\191][\128-\191]*") do
        local width = #normalized_text(character)
        if width > 0 then
            if consumed == normalized_offset then return offset end
            consumed = consumed + width
        end
        offset = offset + 1
    end
end

local function match_reader_text(map, doc, xp)
    local stream, err = text_stream(map)
    if not stream then return nil, err end
    local query = forward_context(doc, xp, map.index, CONTEXT)
    if not query then return nil, "reader text is unavailable" end
    local first, match_error = unique(stream.text, query)
    if not first then return nil, match_error end
    for _, span in ipairs(stream.spans) do
        if first >= span.first and first <= span.last then
            local node = span.node
            local anchor = node.anchor
            local offset = raw_offset(node, first - span.first)
            if not anchor or anchor.ambiguous or offset == nil then
                return nil, "matched text lacks an unambiguous KFX anchor"
            end
            return { eid = anchor.eid, offset = node.offset + offset, section = map.section, matched_text = true }
        end
    end
    return nil, "matched text could not be converted to a KFX offset"
end

-- Obtain a unique forward context beginning at the original raw KFX offset.
-- The cache is already generated during normal reading. Only this chapter is
-- retained, and text outside a KFX anchor remains in the stream for matching.
local function source_context(map, target, offset)
    local stream, err = text_stream(map)
    if not stream then return nil, err end
    for _, span in ipairs(stream.spans) do
        if span.node == target then
            local first = span.first + #normalized_text(char_slice(target.text, 0, offset))
            local query = char_slice(stream.text:sub(first, first + CONTEXT * 4), 0, CONTEXT)
            local verified, match_error = unique(stream.text, query)
            if verified ~= first then return nil, match_error or "source context has no unique location" end
            return query
        end
    end
    return nil, "native position has no matchable text"
end

-- Resolve the offset in a small live page window without reconstructing CRE
-- node paths. Check cumulative normalized text in chunks, then resolve the
-- exact character boundary and verify the entire forward context.
local function resolve_live_offset(doc, start, section, prefix, query)
    local xp = start
    local expected = #prefix
    if expected == 0 then
        local actual = forward_context(doc, xp, section, CONTEXT + 16)
        return actual and actual:sub(1, #query) == query and xp or nil
    end
    local steps = 0
    while steps < MAX_PAGE_STEPS do
        local candidates = {}
        for _ = 1, 16 do
            local next_xp = next_in_section(doc, xp, section)
            if not next_xp then break end
            candidates[#candidates + 1] = next_xp
            xp = next_xp
            steps = steps + 1
        end
        if #candidates == 0 then return nil end
        local observed = live_text(doc, start, xp)
        if not observed then return nil end
        if #observed >= expected then
            for _, candidate in ipairs(candidates) do
                if live_text(doc, start, candidate) == prefix then
                    local actual = forward_context(doc, candidate, section, CONTEXT + 16)
                    if actual and actual:sub(1, #query) == query then return candidate end
                end
            end
            return nil
        end
        if prefix:sub(1, #observed) ~= observed then return nil end
    end
end

local function match_native_text(map, doc, target, offset)
    local query, err = source_context(map, target, offset)
    if not query then return nil, err end
    local id = "#kfx-eid-" .. target.anchor.eid
    if not doc:isXPointerInDocument(id) then return nil, "KFX anchor unavailable for bounded page search" end
    local anchor_page = doc:getPageFromXPointer(id)
    local page_count = doc:getPageCount()
    if type(anchor_page) ~= "number" or type(page_count) ~= "number" or anchor_page < 1 then
        return nil, "cannot identify the relevant chapter pages"
    end
    -- Search only a few pages near the native element. No whole-book search.
    for page = math.max(1, anchor_page - 1), math.min(page_count, anchor_page + 8) do
        local first = normalized(doc, doc:getPageXPointer(page))
        if first and section_of(first) == map.index then
            local last = page < page_count and normalized(doc, doc:getPageXPointer(page + 1))
            local text
            if last and section_of(last) == map.index then
                text = live_text(doc, first, last)
                local tail = forward_context(doc, last, map.index, CONTEXT + 16)
                if text and tail then text = text .. tail end
            else
                text = forward_context(doc, first, map.index, MAX_PAGE_STEPS)
            end
            if text then
                local found = unique(text, query)
                if found then
                    local xp = resolve_live_offset(doc, first, map.index, text:sub(1, found - 1), query)
                    if xp then return xp, nil, true end
                end
            end
        end
    end
    return nil, "no unambiguous text position found near the native element"
end

function M.fromXPointer(html_path, doc, xp, session)
    local normalized_xp = normalized(doc, xp)
    local path, offset, index = split_xpointer(normalized_xp)
    if not path and not (session and session.strict) then
        normalized_xp = normalized(doc, doc:getPageXPointer(doc:getCurrentPage()))
        path, offset, index = split_xpointer(normalized_xp)
    end
    if not path then return nil, "unsupported KOReader reading position" end
    local map, err = get_index(html_path, index, nil, session)
    if not map then return nil, err end
    local node = map.nodes[path]
    local direct_error = "no exact KFX element at the current reading position"
    if node and offset <= node.length then
        local verified, validation_error = verify_node(doc, node, offset)
        if verified then
            return { eid = node.anchor.eid, offset = node.offset + offset, section = map.section }
        end
        direct_error = validation_error
    end
    local matched, match_error = match_reader_text(map, doc, normalized_xp)
    if matched then return matched end
    return nil, direct_error .. "; text matching: " .. tostring(match_error)
end

function M.toXPointer(html_path, doc, position, session)
    local map, err = get_index(html_path, nil, position.section, session)
    if not map then return nil, err end
    local anchor = map.anchors[position.eid]
    if not anchor then return nil, "native KFX element is missing from the current HTML cache" end
    local offset, target = position.offset
    for _, node in ipairs(anchor.texts) do
        if offset >= node.offset and offset < node.offset + node.length then target = node; break end
    end
    if not target and offset == anchor.length and #anchor.texts > 0 then
        target = anchor.texts[#anchor.texts]
    elseif not target and offset == 0 then
        target = map.nodes[anchor.path]
    end
    if not target then return nil, "native offset is outside the current KFX element" end
    local xp, direct_error = verify_node(doc, target, offset - target.offset)
    if xp then return xp end
    if target.element then return nil, direct_error end
    local matched, match_error, used_text = match_native_text(map, doc, target, offset - target.offset)
    if matched then return matched, nil, used_text end
    return nil, direct_error .. "; text matching: " .. tostring(match_error)
end

-- A highlight's native end is inclusive. Recover the exact source interval
-- independently of the live DOM and compare it with CRE's selected text.
-- Keep only one chapter in the session; arbitrary long selections are bounded
-- by a generous character limit and must never cause whole-book buffering.
local function boundary_node(map, position)
    local anchor = map.anchors[position.eid]
    if not anchor or anchor.ambiguous then return nil end
    for _, node in ipairs(anchor.texts) do
        if position.offset >= node.offset and position.offset < node.offset + node.length then
            return node, position.offset - node.offset
        end
    end
end

function M.rangeText(html_path, first, last, session)
    local start_map, err = get_index(html_path, nil, first.section, session)
    if not start_map then return nil, err end
    local start_node, start_offset = boundary_node(start_map, first)
    if not start_node then return nil, "highlight start has no original text" end
    local start_index = start_map.index
    local end_index = start_index
    if first.section ~= last.section then
        local end_map, end_error = get_index(html_path, nil, last.section, session)
        if not end_map then return nil, end_error end
        end_index = end_map.index
    end
    if end_index < start_index or end_index - start_index > 8 then
        return nil, "highlight range is reversed or exceeds chapter limit"
    end
    local chunks, length = {}, 0
    for index = start_index, end_index do
        local map, map_error = get_index(html_path, index, nil, session)
        if not map then return nil, map_error end
        local first_node, first_offset
        local last_node, last_offset
        if index == start_index then first_node, first_offset = boundary_node(map, first) end
        if index == end_index then last_node, last_offset = boundary_node(map, last) end
        if (index == start_index and not first_node) or (index == end_index and not last_node) then
            return nil, "highlight endpoint has no original text"
        end
        local collecting, finished = index ~= start_index, false
        for _, node in ipairs(map.ordered) do
            if node == first_node then collecting = true end
            if collecting then
                local from = node == first_node and first_offset or 0
                local to = node == last_node and last_offset + 1 or node.length
                if to < from then return nil, "highlight endpoints are reversed" end
                local text = char_slice(node.text, from, to)
                length = length + #text
                if length > 262144 then return nil, "highlight exceeds text limit" end
                chunks[#chunks + 1] = text
                if node == last_node then finished = true; break end
            end
        end
        if index == end_index and not finished then return nil, "highlight end precedes start" end
    end
    return table.concat(chunks)
end

M.normalizedText = normalized_text

return M
