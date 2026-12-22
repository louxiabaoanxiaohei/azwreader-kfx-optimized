-- DRM-free Amazon KFX (CONT) extractor for KOReader.
-- Parses the KFX container and Amazon Ion data directly and emits cached HTML.
-- Initial scope: reflowable KFX books (text, images, metadata, TOC and links).

local DataStorage = require("datastorage")
local JSON = require("rapidjson")
local ffi = require("ffi")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local md5 = require("ffi/sha2").md5
local util = require("util")
require("ffi/posix_h")

local M = {}
local CACHE_VERSION = "v014_kfx"
local PNG_SIGNATURE = "\137PNG\13\10\26\10"
local plugin_dir = debug.getinfo(1, "S").source:match("^@(.+)/[^/]+$")
local jxr_decoder = plugin_dir and (plugin_dir .. "/jxrdec-armhf")
local COPY_CHUNK_SIZE = 64 * 1024

local function with_file(path, mode, callback)
    local file = assert(io.open(path, mode))
    local ok, result = pcall(callback, file)
    local closed, close_error = file:close()
    if not ok then error(result, 0) end
    if not closed then error(close_error, 0) end
    return result
end

local function write_atomic(path, writer)
    local temporary = path .. ".tmp-" .. tostring(ffi.C.getpid())
    local ok, err = pcall(function()
        with_file(temporary, "wb", writer)
        assert(os.rename(temporary, path))
    end)
    if not ok then
        os.remove(temporary)
        error(err, 0)
    end
end

local function read_at(file, size, offset, length)
    if offset < 0 or length < 0 or offset + length > size then
        error("KFX record outside container")
    end
    if length == 0 then return "" end
    assert(file:seek("set", offset))
    local data = file:read(length)
    if not data or #data ~= length then error("truncated KFX record") end
    return data
end

local function le16(s, p)
    local a, b = s:byte(p, p + 1)
    if not b then error("truncated little-endian u16") end
    return a + b * 256
end

local function le32(s, p)
    local a, b, c, d = s:byte(p, p + 3)
    if not d then error("truncated little-endian u32") end
    return a + b * 256 + c * 65536 + d * 16777216
end

-- KFX entity offsets/lengths are 64-bit little-endian. Kindle KFX files are
-- restricted here to the 32-bit offsets supported by this extractor.
local function le64_small(s, p)
    local lo = le32(s, p)
    local hi = le32(s, p + 4)
    if hi ~= 0 then error("KFX entity offset/length exceeds Lua addressable range") end
    return lo
end

local function be_uint(s)
    local n = 0
    for i = 1, #s do n = n * 256 + s:byte(i) end
    return n
end

local function html_escape(s)
    s = tostring(s or "")
    return (s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"))
end

local function attr_escape(s)
    return html_escape(s):gsub("'", "&#39;")
end

local function trim(s)
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local SYS_SYMBOLS = {
    [1] = "$ion", [2] = "$ion_1_0", [3] = "$ion_symbol_table",
    [4] = "name", [5] = "version", [6] = "imports", [7] = "symbols",
    [8] = "max_id", [9] = "$ion_shared_symbol_table",
}

local function new_symbols()
    local t = {}
    for k, v in pairs(SYS_SYMBOLS) do t[k] = v end
    -- YJ_symbols uses numeric names that correspond to their Ion symbol IDs.
    -- The per-document symbol table may import a shorter prefix, but resolving
    -- the known shared range here is harmless and lets us parse that table.
    for i = 10, 834 do t[i] = "$" .. tostring(i) end
    return t
end

local function reader(data, pos, limit)
    return { data = data, pos = pos or 1, limit = limit or #data }
end

local function rleft(r) return r.limit - r.pos + 1 end
local function rbyte(r)
    if r.pos > r.limit then error("truncated Ion data") end
    local b = r.data:byte(r.pos)
    r.pos = r.pos + 1
    return b
end
local function rtake(r, n)
    if n < 0 or r.pos + n - 1 > r.limit then error("truncated Ion value") end
    local s = r.data:sub(r.pos, r.pos + n - 1)
    r.pos = r.pos + n
    return s
end

local function vluint(r)
    local v = 0
    for _ = 1, 10 do
        local b = rbyte(r)
        v = v * 128 + (b % 128)
        if b >= 128 then return v end
    end
    error("invalid Ion VLUInt")
end

local parse_ion_value

local function parse_ion_stream(data, symbols)
    local r = reader(data)
    if data:sub(1, 4) == "\224\001\000\234" then r.pos = 5 end
    local result
    while rleft(r) > 0 do
        if r.data:byte(r.pos) == 0xE0 then
            if rtake(r, 4) ~= "\224\001\000\234" then error("invalid embedded Ion marker") end
        else
            result = parse_ion_value(r, symbols)
        end
    end
    return result
end

parse_ion_value = function(r, symbols)
    local desc = rbyte(r)
    if desc == 0xE0 then error("unexpected Ion version marker") end
    local typ = math.floor(desc / 16)
    local flag = desc % 16

    if typ == 0 then
        if flag == 15 then return nil end
        local n = flag == 14 and vluint(r) or flag
        rtake(r, n)
        return { __nop = true }
    elseif typ == 1 then
        if flag == 15 then return nil end
        if flag == 0 then return false end
        if flag == 1 then return true end
        error("invalid Ion boolean")
    elseif typ == 13 then
        if flag == 1 then flag = 14 end
        local n = flag == 14 and vluint(r) or flag
        local stop = r.pos + n - 1
        if stop > r.limit then error("truncated Ion struct") end
        local sr = reader(r.data, r.pos, stop)
        r.pos = stop + 1
        local out = {}
        while rleft(sr) > 0 do
            local sid = vluint(sr)
            local key = symbols[sid] or ("$" .. tostring(sid))
            local value = parse_ion_value(sr, symbols)
            if not (type(value) == "table" and value.__nop) then out[key] = value end
        end
        return out
    end

    local n = flag == 14 and vluint(r) or flag
    if flag == 15 then return nil end
    if typ == 11 or typ == 12 or typ == 14 then
        -- Containers share the parent payload. Copy only the scalar values that need bytes.
        local stop = r.pos + n - 1
        if stop > r.limit then error("truncated Ion value") end
        local sub = reader(r.data, r.pos, stop)
        r.pos = stop + 1
        if typ == 14 then
            local ann_len = vluint(sub)
            local ann_stop = sub.pos + ann_len - 1
            if ann_stop > sub.limit then error("truncated Ion annotation") end
            local anns = {}
            while sub.pos <= ann_stop do
                local sid = vluint(sub)
                anns[#anns + 1] = symbols[sid] or ("$" .. tostring(sid))
            end
            return { __ann = anns, __val = parse_ion_value(sub, symbols) }
        end
        local out = {}
        while rleft(sub) > 0 do
            local value = parse_ion_value(sub, symbols)
            if not (type(value) == "table" and value.__nop) then out[#out + 1] = value end
        end
        return out
    end
    local data = rtake(r, n)

    if typ == 2 then
        return be_uint(data)
    elseif typ == 3 then
        return -be_uint(data)
    elseif typ == 4 then
        -- KFX layout values encountered by this extractor do not require
        -- floating point decoding; preserve uncommon floats as zero rather
        -- than depending on Lua 5.3 string.unpack on older Kindles.
        return 0
    elseif typ == 5 or typ == 6 then
        return 0
    elseif typ == 7 then
        local sid = be_uint(data)
        return symbols[sid] or ("$" .. tostring(sid))
    elseif typ == 8 then
        return data
    elseif typ == 9 then
        return data
    elseif typ == 10 then
        return { __blob = data }

    end
    error("unsupported Ion type " .. tostring(typ))
end

local function unwrap(v)
    if type(v) == "table" and v.__ann then return v.__val end
    return v
end

local function first_import_max_id(doc_symbols)
    local v = unwrap(doc_symbols)
    local imports = type(v) == "table" and v.imports
    if type(imports) == "table" then
        for _, imp in ipairs(imports) do
            imp = unwrap(imp)
            if type(imp) == "table" and imp.name == "YJ_symbols" and tonumber(imp.max_id) then
                return tonumber(imp.max_id)
            end
        end
    end
end

local function load_document_symbols(file, size, offset, length, symbols)
    if not offset or not length or length <= 0 then return end
    local doc = parse_ion_stream(read_at(file, size, offset, length), symbols)
    local table_data = unwrap(doc)
    if type(table_data) ~= "table" or type(table_data.symbols) ~= "table" then return end

    -- Import max_id includes the nine Ion system SIDs.
    local base = (first_import_max_id(doc) or 834) + 1
    for i, name in ipairs(table_data.symbols) do
        if type(name) == "string" and name ~= "" then symbols[base + i - 1] = name end
    end
end

local PREVIEW_TYPES = {
    ["$490"] = true, -- title metadata
    ["$164"] = true, -- resources
    ["$417"] = true, -- image payloads
}

local READING_TYPES = {
    ["$145"] = true, -- text fragments
    ["$164"] = true, -- resource descriptors
    ["$258"] = true, -- reading order
    ["$259"] = true, -- stories
    ["$260"] = true, -- sections
    ["$266"] = true, -- links and anchors
    ["$389"] = true, -- navigation
    ["$391"] = true, -- navigation containers
    ["$393"] = true, -- navigation entries
    ["$417"] = true, -- image payloads
    ["$490"] = true, -- title metadata
}

local function decode_entity(book, record)
    return parse_ion_stream(read_at(book.file, book.size, record.offset, record.size), book.symbols)
end

local function index_container(file, size, preview, requested_types)
    if size < 18 then error("not a KFX CONT container") end
    local header = read_at(file, size, 0, 18)
    if header:sub(1, 4) ~= "CONT" then error("not a KFX CONT container") end
    local version = le16(header, 5)
    if version ~= 1 and version ~= 2 then error("unsupported KFX container version " .. tostring(version)) end
    local header_len = le32(header, 7)
    if header_len < 18 or header_len > size then error("invalid KFX header length") end

    local symbols = new_symbols()
    local ci = unwrap(parse_ion_stream(read_at(file, size, le32(header, 11), le32(header, 15)), symbols))
    if type(ci) ~= "table" then error("invalid KFX container info") end
    if (tonumber(ci["$410"]) or 0) ~= 0 then error("compressed KFX containers are not supported") end
    if (tonumber(ci["$411"]) or 0) ~= 0 then error("DRM-encrypted KFX is not supported") end

    load_document_symbols(file, size, ci["$415"], ci["$416"], symbols)

    local table_offset, table_length = tonumber(ci["$413"]), tonumber(ci["$414"])
    if not table_offset or not table_length or table_length % 24 ~= 0 then error("invalid KFX entity table") end
    local index = read_at(file, size, table_offset, table_length)
    local book = { file = file, size = size, symbols = symbols, by_type = {}, entity_count = #index / 24 }
    local wanted = requested_types or (preview and PREVIEW_TYPES or READING_TYPES)
    for p = 1, #index, 24 do
        local iid, tid = le32(index, p), le32(index, p + 4)
        local ftype = symbols[tid] or ("$" .. tostring(tid))
        if wanted[ftype] then
            local fid = symbols[iid] or ("$" .. tostring(iid))
            local start = header_len + le64_small(index, p + 8)
            local length = le64_small(index, p + 16)
            if length < 10 or start + length > size then error("invalid KFX ENTY bounds") end
            local entity_header = read_at(file, size, start, 10)
            if entity_header:sub(1, 4) ~= "ENTY" then error("invalid KFX ENTY record") end
            local ehlen = le32(entity_header, 7)
            if le16(entity_header, 5) ~= 1 or ehlen < 10 or ehlen > length then
                error("invalid KFX entity header")
            end

            local record = { offset = start + ehlen, size = length - ehlen }
            if fid == "$348" and ftype ~= "$417" then
                local wrapper = decode_entity(book, record)
                if type(wrapper) == "table" and wrapper.__ann
                    and #wrapper.__ann == 1 and wrapper.__ann[1] == ftype then
                    fid = ftype
                    record.unwrap_alias = true
                end
            end
            local entries = book.by_type[ftype]
            if not entries then
                entries = {}
                book.by_type[ftype] = entries
            end
            entries[fid] = record
        end
    end

    return book
end

local function entity(book, ftype, fid)
    local entries = book.by_type[ftype]
    if not entries then return nil end
    local record
    if fid ~= nil then
        record = entries[tostring(fid)]
    else
        local first_id = next(entries)
        record = first_id and entries[first_id]
    end
    if not record then return nil end

    -- Consecutive paragraphs often point to the same text fragment. Keep just the
    -- last fragment, so the parsed text of prior chapters can be collected.
    if ftype == "$145" and record == book.last_text_record then
        return book.last_text
    end
    local value = decode_entity(book, record)
    if record.unwrap_alias then value = unwrap(value) end
    value = unwrap(value)
    if ftype == "$145" then
        book.last_text_record, book.last_text = record, value
    end
    return value
end

local function metadata_from_book(book)
    local meta = { authors = {} }
    local m = entity(book, "$490", "$490") or entity(book, "$490")
    if type(m) == "table" then
        for _, category0 in ipairs(m["$491"] or {}) do
            local category = unwrap(category0)
            if type(category) == "table" and category["$495"] == "kindle_title_metadata" then
                for _, kv0 in ipairs(category["$258"] or {}) do
                    local kv = unwrap(kv0)
                    if type(kv) == "table" then
                        local key, value = kv["$492"], kv["$307"]
                        if key == "author" and type(value) == "string" and value ~= "" then
                            meta.authors[#meta.authors + 1] = value
                        elseif key == "title" then meta.title = value
                        elseif key == "publisher" then meta.publisher = value
                        elseif key == "language" then meta.language = value
                        elseif key == "description" then meta.description = value
                        elseif key == "ASIN" then meta.asin = value
                        elseif key == "issue_date" then meta.date = value
                        elseif key == "cover_image" then meta.cover_image = value
                        end
                    end
                end
            elseif type(category) == "table" and category["$495"] == "kindle_capability_metadata" then
                for _, kv0 in ipairs(category["$258"] or {}) do
                    local kv = unwrap(kv0)
                    if type(kv) == "table" and kv["$492"] == "yj_fixed_layout" then
                        local value = kv["$307"]
                        meta.fixed_layout = value == true or value == "true" or tonumber(value) == 1
                    end
                end
            end
        end
    end
    if #meta.authors > 0 then meta.author = table.concat(meta.authors, "\n") end
    return meta
end

local function image_ext(data, mime)
    if data:sub(1, 3) == "\255\216\255" then return "jpg" end
    if data:sub(1, 8) == PNG_SIGNATURE then return "png" end
    local jxr_magic = data:sub(1, 4)
    if jxr_magic == "II\188\000" or jxr_magic == "II\188\001" then return "jxr" end
    if data:sub(1, 4) == "GIF8" then return "gif" end
    if data:sub(1, 2) == "BM" then return "bmp" end
    mime = tostring(mime or ""):lower()
    if mime:find("png", 1, true) then return "png" end
    if mime:find("gif", 1, true) then return "gif" end
    return "jpg"
end

local function list_images(book)
    local images = {}
    local raw_media = book.by_type["$417"] or {}
    for rid in pairs(book.by_type["$164"] or {}) do
        local resource = entity(book, "$164", rid)
        local blob = type(resource) == "table" and resource["$165"] and raw_media[tostring(resource["$165"])]
        if blob and blob.size > 0 then
            images[tostring(rid)] = { offset = blob.offset, size = blob.size, mime = resource["$162"] }
        end
    end
    return images
end

local function copy_image(file, image, out)
    assert(file:seek("set", image.offset))
    local remaining = image.size
    while remaining > 0 do
        local length = math.min(remaining, COPY_CHUNK_SIZE)
        local chunk = file:read(length)
        if not chunk or #chunk ~= length then error("truncated KFX image") end
        assert(out:write(chunk))
        remaining = remaining - length
    end
end

local function convert_jxr(file, image, output)
    local temp = output .. ".tmp-" .. tostring(ffi.C.getpid())
    local jxr, bmp, png = temp .. ".jxr", temp .. ".bmp", temp .. ".png"
    local ok, result = pcall(function()
        assert(jxr_decoder and lfs.attributes(jxr_decoder, "mode") == "file", "JPEG XR decoder not found")
        with_file(jxr, "wb", function(out) copy_image(file, image, out) end)
        -- Forcing RGB on a Gray8 JPEG XR makes jxrlib stretch the left third
        -- across the entire bitmap. Let it use the source pixel format.
        local execute = require("ffi/util").execute
        local status = execute(jxr_decoder, "-i", jxr, "-o", bmp)
        if status ~= 0 then
            -- Some source pixel formats have no native BMP representation.
            os.remove(bmp)
            status = execute(jxr_decoder, "-i", jxr, "-o", bmp, "-c", "0")
        end
        if status ~= 0 then error("JPEG XR decoder exit status " .. tostring(status)) end
        local bitmap = assert(require("ui/renderimage"):renderImageFile(bmp), "could not read decoded JPEG XR bitmap")
        local written, write_error = pcall(bitmap.writePNG, bitmap, png)
        bitmap:free()
        if not written then error(write_error, 0) end
        with_file(png, "rb", function(out)
            assert(out:read(8) == PNG_SIGNATURE, "invalid JPEG XR to PNG output")
            assert(out:seek("end", -12))
            assert(out:read(12) == "\0\0\0\0IEND\174\066\096\130", "incomplete PNG")
        end)
        local bytes = assert(lfs.attributes(png, "size"))
        assert(os.rename(png, output))
        return bytes
    end)
    os.remove(jxr)
    os.remove(bmp)
    os.remove(png)
    if not ok then return nil, result end
    return result
end

local function write_image(file, size, cache_dir, id, image, written)
    local header = read_at(file, size, image.offset, math.min(image.size, 8))
    local format = image_ext(header, image.mime)
    local ext = format == "jxr" and "png" or format
    local safe = id:gsub("[^%w_.%-]", "_")
    local name = "kfx_" .. safe .. "." .. ext
    if written[name] then
        name = "kfx_" .. safe .. "_" .. md5(id) .. "." .. ext
    end
    local output = cache_dir .. "/" .. name
    if format == "jxr" then
        local bytes, err = convert_jxr(file, image, output)
        if not bytes then
            logger.warn("AZW/KFX Reader: JPEG XR conversion failed", id, err)
            return nil
        end
        written[name] = bytes
    else
        write_atomic(output, function(out) copy_image(file, image, out) end)
        written[name] = image.size
    end
    return name
end

local function choose_cover(images, metadata)
    local known = metadata.cover_image and tostring(metadata.cover_image)
    if known and images[known] then return known end
    local best_id, best_size
    for id, image in pairs(images) do
        if not best_size or image.size > best_size or (image.size == best_size and id < best_id) then
            best_id, best_size = id, image.size
        end
    end
    return best_id
end

local function reading_order(book)
    local result = {}
    local m = entity(book, "$258", "$258") or entity(book, "$258")
    if type(m) == "table" then
        for _, ro0 in ipairs(m["$169"] or {}) do
            local ro = unwrap(ro0)
            if type(ro) == "table" then
                for _, s in ipairs(ro["$170"] or {}) do
                    if type(s) == "string" then result[#result + 1] = s end
                end
            end
        end
    end
    if #result == 0 then
        for name in pairs(book.by_type["$260"] or {}) do result[#result + 1] = name end
        table.sort(result)
    end
    return result
end

local function position_of(v)
    v = unwrap(v)
    if type(v) ~= "table" then return nil end
    local eid = tonumber(v["$155"] or v["$598"])
    if not eid then return nil end
    return eid, tonumber(v["$143"] or 0) or 0
end

local function anchor_id(eid, offset)
    if (offset or 0) == 0 then return "kfx-eid-" .. tostring(eid) end
    return "kfx-pos-" .. tostring(eid) .. "-" .. tostring(offset)
end

local function resolve_inline_or_fragment(book, v, ftype)
    v = unwrap(v)
    if type(v) == "string" then return entity(book, ftype, v) end
    return v
end

local function toc_from_book(book)
    local toc = {}
    local nav = entity(book, "$389", "$389") or entity(book, "$389")
    if type(nav) ~= "table" then return toc end

    local function add_unit(unit0, depth)
        local unit = resolve_inline_or_fragment(book, unit0, "$393")
        if type(unit) ~= "table" then return end
        local rep = unwrap(unit["$241"])
        local label = type(rep) == "table" and rep["$244"] or nil
        local eid, off = position_of(unit["$246"])
        if type(label) == "string" and trim(label) ~= "" and eid then
            toc[#toc + 1] = {
                title = trim(label), depth = depth, eid = eid, offset = off,
                anchor = "#" .. anchor_id(eid, off),
            }
        end
        for _, child in ipairs(unit["$247"] or {}) do add_unit(child, depth + 1) end
        for _, set0 in ipairs(unit["$248"] or {}) do
            local set = unwrap(set0)
            if type(set) == "table" then
                for _, child in ipairs(set["$247"] or {}) do add_unit(child, depth + 1) end
            end
        end
    end

    for _, booknav0 in ipairs(nav) do
        local booknav = unwrap(booknav0)
        if type(booknav) == "table" then
            for _, container0 in ipairs(booknav["$392"] or {}) do
                local container = resolve_inline_or_fragment(book, container0, "$391")
                if type(container) == "table" and container["$235"] == "$212" then
                    for _, unit in ipairs(container["$247"] or {}) do add_unit(unit, 1) end
                end
            end
        end
    end
    return toc
end

local function collect_positions(book, toc)
    local positions = {}
    local function add(eid, off)
        if not eid then return end
        positions[eid] = positions[eid] or {}
        positions[eid][off or 0] = anchor_id(eid, off or 0)
    end
    for _, item in ipairs(toc) do add(item.eid, item.offset) end
    for id in pairs(book.by_type["$266"] or {}) do
        local a = entity(book, "$266", id)
        if type(a) == "table" and a["$183"] then
            local eid, off = position_of(a["$183"])
            add(eid, off)
        end
    end
    return positions
end

local function utf8_char_starts(s)
    local starts = { 1 }
    local i = 1
    while i <= #s do
        local b = s:byte(i)
        local n = 1
        if b >= 0xF0 then n = 4 elseif b >= 0xE0 then n = 3 elseif b >= 0xC0 then n = 2 end
        i = i + n
        starts[#starts + 1] = i
    end
    return starts
end

local function utf8_slice(s, starts, a, b)
    -- Character interval [a,b), zero-based.
    local p1 = starts[a + 1] or (#s + 1)
    local p2 = starts[b + 1] or (#s + 1)
    return s:sub(p1, p2 - 1)
end

local function link_href(book, ref)
    local a = entity(book, "$266", ref)
    if type(a) ~= "table" then return nil end
    if type(a["$186"]) == "string" and a["$186"] ~= "" then return a["$186"] end
    local eid, off = position_of(a["$183"])
    if eid then return "#" .. anchor_id(eid, off) end
end

local function resolve_text(book, value)
    if type(value) == "string" then return value end
    value = unwrap(value)
    if type(value) ~= "table" then return "" end
    local name, index = value.name, tonumber(value["$403"])
    if not name or index == nil then return "" end
    local block = entity(book, "$145", name)
    if type(block) ~= "table" then return "" end
    local list = block["$146"] or {}
    -- KFX uses zero-based content indexes.
    return type(list[index + 1]) == "string" and list[index + 1] or ""
end

local function render_text(book, text, events, eid, positions)
    text = tostring(text or "")
    if not positions[eid] and (not events or #events == 0) then
        return html_escape(text)
    end
    local starts = utf8_char_starts(text)
    local char_count = #starts - 1
    local boundaries = { [0] = true, [char_count] = true }
    local links = {}
    local posmap = positions[eid] or {}
    for off in pairs(posmap) do
        if off >= 0 and off <= char_count then boundaries[off] = true end
    end
    for _, ev0 in ipairs(events or {}) do
        local ev = unwrap(ev0)
        if type(ev) == "table" and ev["$179"] then
            local a = tonumber(ev["$143"] or 0) or 0
            local z = a + (tonumber(ev["$144"] or 0) or 0)
            if a < 0 then a = 0 end
            if z > char_count then z = char_count end
            if z > a then
                boundaries[a], boundaries[z] = true, true
                links[#links + 1] = { a = a, z = z, href = link_href(book, ev["$179"]) }
            end
        end
    end
    local cuts = {}
    for n in pairs(boundaries) do cuts[#cuts + 1] = n end
    table.sort(cuts)
    local out = {}
    for i = 1, #cuts - 1 do
        local a, z = cuts[i], cuts[i + 1]
        local aid = posmap[a]
        -- Offset zero is represented by the containing content element's id.
        if aid and a ~= 0 then out[#out + 1] = '<a id="' .. attr_escape(aid) .. '"></a>' end
        local seg = html_escape(utf8_slice(text, starts, a, z))
        local href
        for _, l in ipairs(links) do if a >= l.a and z <= l.z then href = l.href break end end
        if href and href ~= "" then
            out[#out + 1] = '<a href="' .. attr_escape(href) .. '">' .. seg .. '</a>'
        else
            out[#out + 1] = seg
        end
    end
    local final_id = posmap[char_count]
    if final_id then out[#out + 1] = '<a id="' .. attr_escape(final_id) .. '"></a>' end
    return table.concat(out)
end

local function renderer(book, resources, toc, positions, out)
    local heading_by_eid = {}
    for _, item in ipairs(toc) do
        if item.offset == 0 and not heading_by_eid[item.eid] then heading_by_eid[item.eid] = item end
    end

    local rendered_images, missing_images = 0, 0
    local section_name
    local render_content
    local function render_list(list)
        local out = {}
        for _, v in ipairs(list or {}) do out[#out + 1] = render_content(v) end
        return table.concat(out)
    end

    local function render_story(name)
        local story = entity(book, "$259", name)
        if type(story) ~= "table" then return "" end
        return render_list(story["$146"])
    end

    render_content = function(content0)
        local content = unwrap(content0)
        if type(content) == "string" then return html_escape(content) end
        if type(content) ~= "table" then return "" end

        local ctype = content["$159"]
        local eid = tonumber(content["$155"] or content["$598"])
        local idattr = ""
        if eid and positions[eid] and positions[eid][0] then
            idattr = ' id="' .. attr_escape(positions[eid][0]) .. '"'
        elseif eid then
            idattr = ' id="kfx-eid-' .. tostring(eid) .. '"'
        end

        if ctype == "$271" then
            local rid = content["$175"]
            local src = rid and resources[tostring(rid)]
            if src then
                rendered_images = rendered_images + 1
                return '<img' .. idattr .. ' src="' .. attr_escape(src) .. '" alt="' .. attr_escape(content["$584"] or "") .. '" />'
            end
            missing_images = missing_images + 1
            if missing_images <= 8 then
                logger.warn("AZW/KFX Reader: missing image reference", section_name, eid, rid)
            end
            return ""
        end

        local inner = ""
        if content["$145"] ~= nil then
            inner = render_text(book, resolve_text(book, content["$145"]), content["$142"], eid, positions)
        elseif type(content["$146"]) == "table" then
            inner = render_list(content["$146"])
        elseif type(content["$176"]) == "string" then
            inner = render_story(content["$176"])
        end

        if inner == "" and type(content["$176"]) == "string" then inner = render_story(content["$176"]) end

        local heading = eid and heading_by_eid[eid]
        if heading and heading.offset == 0 and ctype == "$269" then
            local level = math.max(1, math.min(6, heading.depth or 1))
            return string.format('<h%d%s class="kfx-heading">%s</h%d>', level, idattr, inner, level)
        end

        if ctype == "$269" then return '<p' .. idattr .. '>' .. inner .. '</p>' end
        return '<div' .. idattr .. '>' .. inner .. '</div>'
    end


    local first = true
    for _, name in ipairs(reading_order(book)) do
        local section = entity(book, "$260", name)
        if type(section) == "table" then
            section_name = name
            if not first then
                assert(out:write('\n<div class="kfx-pagebreak"></div>\n'))
            end
            assert(out:write('<section class="kfx-section" data-kfx-section="', attr_escape(name), '">'))
            for _, content in ipairs(section["$141"] or {}) do
                assert(out:write(render_content(content)))
            end
            assert(out:write('</section>'))
            first = false
        end
        book.last_text_record, book.last_text = nil, nil
    end
    return { rendered = rendered_images, missing = missing_images }
end

function M.is_kfx(path)
    local f = io.open(path, "rb")
    if not f then return false end
    local sig = f:read(4)
    f:close()
    return sig == "CONT"
end


local function write_html(path, book, resources, toc, meta, key)
    local positions = collect_positions(book, toc)
    -- Keep the marker elements in the document so existing anchors and node paths
    -- can still be resolved. Only fixed-layout books need a break at each marker.
    local pagination = meta.fixed_layout and "page-break-before:always;height:0" or "display:none"
    local images
    write_atomic(path, function(out)
        assert(out:write(table.concat({
            '<!DOCTYPE html><html xmlns="http://www.w3.org/1999/xhtml"><head>',
            '<meta charset="utf-8" />',
            -- CRE caches book.html by basename and content, including its image base path.
            '<meta name="kfx-cache" content="' .. CACHE_VERSION .. '_' .. key .. '" />',
            meta.title and ('<title>' .. html_escape(meta.title) .. '</title>') or '',
            meta.author and ('<meta name="author" content="' .. attr_escape(meta.author) .. '" />') or '',
            '<style>body{line-height:1.35}p{margin-top:0;margin-bottom:.7em;text-align:justify}img{max-width:100%;height:auto}.kfx-pagebreak{' .. pagination .. '}.kfx-section{display:block}.kfx-heading{page-break-after:avoid}</style>',
            '</head><body>',
        }, "\n"), "\n"))
        images = renderer(book, resources, toc, positions, out)
        assert(out:write("\n</body></html>"))
    end)
    return images
end

local function cached_result(cache_dir, preview)
    local manifest_path = cache_dir .. "/manifest.json"
    local ok, manifest = pcall(with_file, manifest_path, "rb", function(file)
        return JSON.decode(file:read("*a"))
    end)
    if not ok or type(manifest) ~= "table" or type(manifest.metadata) ~= "table"
        or type(manifest.files) ~= "table" then
        return nil
    end
    if not preview and (type(manifest.toc) ~= "table" or not manifest.files["book.html"]) then
        return nil
    end
    local function usable(name, size)
        return type(name) == "string" and (name == "book.html" or name:match("^kfx_[%w_.%-]+$"))
            and type(size) == "number" and size > 0 and lfs.attributes(cache_dir .. "/" .. name, "size") == size
    end
    if manifest.cover and (not usable(manifest.cover, manifest.files[manifest.cover])
        or not manifest.cover:match("^kfx_")) then
        return nil
    end
    if not preview then
        for name, size in pairs(manifest.files) do
            if not usable(name, size) then return nil end
        end
    end
    return {
        html_path = not preview and (cache_dir .. "/book.html") or nil,
        cover_path = manifest.cover and (cache_dir .. "/" .. manifest.cover) or nil,
        metadata = manifest.metadata,
        toc = manifest.toc,
        format = "kfx",
    }
end

local function load_or_extract(path, preview)
    local size = assert(lfs.attributes(path, "size"), "cannot read KFX size")
    local modified = assert(lfs.attributes(path, "modification"), "cannot read KFX timestamp")
    local sample = assert(util.partialMD5(path), "cannot read KFX data")
    local key = md5(table.concat({ path, size, modified, sample }, "\0"))
    local root = DataStorage.getFullDataDir and DataStorage:getFullDataDir() or DataStorage:getDataDir()
    local full_dir = root .. "/cache/azwreader/" .. CACHE_VERSION .. "_" .. key

    local cached = cached_result(full_dir, preview)
    if cached then return cached end
    local cache_dir = preview and (full_dir .. "_cover") or full_dir
    if preview then
        cached = cached_result(cache_dir, true)
        if cached then return cached end
    end
    local made, make_error = util.makePath(cache_dir)
    if not made and lfs.attributes(cache_dir, "mode") ~= "directory" then error(make_error, 0) end

    return with_file(path, "rb", function(file)
        local book = index_container(file, size, preview)
        if not preview then logger.info("AZW/KFX Reader: indexed", path, "entities", book.entity_count) end
        local metadata, images = metadata_from_book(book), list_images(book)
        local cover_id = choose_cover(images, metadata)
        local manifest = { metadata = metadata, files = {} }
        local cache_complete = true
        if preview then
            if cover_id then
                manifest.cover = write_image(file, size, cache_dir, cover_id, images[cover_id], manifest.files)
                cache_complete = manifest.cover ~= nil
            end
        else
            local image_ids, resources = {}, {}
            for id in pairs(images) do image_ids[#image_ids + 1] = id end
            table.sort(image_ids)
            for _, id in ipairs(image_ids) do
                resources[id] = write_image(file, size, cache_dir, id, images[id], manifest.files)
                if not resources[id] then cache_complete = false end
            end
            manifest.cover = resources[cover_id]
            manifest.toc = toc_from_book(book)
            local html_path = cache_dir .. "/book.html"
            local image_refs = write_html(html_path, book, resources, manifest.toc, metadata, key)
            manifest.files["book.html"] = assert(lfs.attributes(html_path, "size"))
            local png_count = 0
            for _, name in pairs(resources) do
                if name:sub(-4) == ".png" then png_count = png_count + 1 end
            end
            logger.info("AZW/KFX Reader: extracted", path, "entities", book.entity_count,
                "toc", #manifest.toc, "resources", #image_ids,
                "image refs", image_refs.rendered, "missing image refs", image_refs.missing,
                "PNG resources", png_count, "fixed layout", metadata.fixed_layout or false)
        end

        -- An incomplete conversion can be read now and will retry on the next open.
        if cache_complete then
            write_atomic(cache_dir .. "/manifest.json", function(out)
                assert(out:write(JSON.encode(manifest)))
            end)
        end
        return {
            html_path = not preview and (cache_dir .. "/book.html") or nil,
            cover_path = manifest.cover and (cache_dir .. "/" .. manifest.cover) or nil,
            metadata = metadata,
            toc = manifest.toc,
            format = "kfx",
        }
    end)
end

function M.inspect(path)
    return load_or_extract(path, true)
end

function M.extract(path)
    local info = load_or_extract(path, false)
    if info.html_path and info.metadata and info.metadata.fixed_layout then
        local ok, variant, image_ids = pcall(function()
            return require("kfxcomiclayout").prepare(info.html_path, write_atomic)
        end)
        if ok and variant then
            info.html_path = variant
            info.comic_layout = true
            info.comic_image_ids = image_ids
            logger.info("AZW/KFX Reader: comic layout", path, "image pages", #image_ids)
        elseif not ok then
            logger.warn("AZW/KFX Reader: comic layout failed", tostring(variant))
        end
    end
    return info
end


-- Native position lookup reads only position-index fragments, and is never
-- called by inspect() or extract(). The original HTML and cache version remain
-- byte-for-byte compatible with existing progress, annotations and covers.
local POSITION_TYPES = { ["$264"] = true, ["$265"] = true, ["$609"] = true }

local function uint(value)
    local n = tonumber(value)
    if not n or n < 0 or n > 4294967295 or n ~= math.floor(n) then return nil end
    return n
end

local function section_chunks(list, start_pid, delta, request)
    if type(list) ~= "table" or #list < 2 then error("missing position chunks") end
    local pid, eid, offset = 0, 0, 0
    local found
    for i, raw in ipairs(list) do
        local entry = unwrap(raw)
        local next_pid, next_eid, next_offset
        if type(entry) == "number" then
            next_pid, next_eid, next_offset = entry, eid + 1, 0
        elseif type(entry) == "table" then
            next_pid = entry[1] or entry["$184"]
            next_eid = entry[2] or entry["$185"]
            next_offset = entry[3] or entry["$143"] or 0
        end
        next_pid, next_eid, next_offset = uint(next_pid), uint(next_eid), uint(next_offset)
        if not next_pid or not next_eid or not next_offset then error("invalid position chunk") end
        if delta then next_pid = next_pid + pid end
        if next_pid < pid then error("non-monotonic position index") end
        if i > 1 and next_pid > pid and eid == request.eid
                and request.offset >= offset and request.offset <= offset + next_pid - pid then
            local translated = start_pid + pid + request.offset - offset
            if not request.pid or translated == request.pid then
                if found and found ~= translated then error("ambiguous position coordinate") end
                found = translated
            end
        end
        pid, eid, offset = next_pid, next_eid, next_offset
    end
    if eid ~= 0 or offset ~= 0 then error("missing position index terminator") end
    return found, pid
end

local function eid_section(book, eid)
    local sections = book.native_sections or entity(book, "$264", "$264") or entity(book, "$264")
    book.native_sections = sections
    local found
    for _, raw in ipairs(sections or {}) do
        local section = unwrap(raw)
        if type(section) == "table" then
            for _, value0 in ipairs(section["$181"] or {}) do
                local value = unwrap(value0)
                local matched
                if type(value) == "table" then
                    local first, count = uint(value[1]), uint(value[2])
                    matched = first and count and eid >= first and eid < first + count
                else
                    matched = uint(value) == eid
                end
                if matched then
                    local name = section["$174"]
                    if found and found ~= name then error("ambiguous position section") end
                    found = name
                end
            end
        end
    end
    return found
end

local function resolve_native_position(book, request)
    local fragment = book.native_position_index or entity(book, "$265", "$265") or entity(book, "$265")
    book.native_position_index = fragment
    if type(fragment) ~= "table" then error("KFX position index is unavailable") end
    local found, section_name, max_pid
    if #fragment > 0 then
        section_name = eid_section(book, request.eid)
        if not section_name or (request.section and request.section ~= section_name) then
            error("position section could not be matched")
        end
        found, max_pid = section_chunks(fragment, 0, false, request)
    else
        local sections = fragment["$181"]
        if type(sections) ~= "table" then error("invalid section position index") end
        local previous_end = 0
        for _, raw in ipairs(sections) do
            local section = unwrap(raw)
            local name = section["$174"]
            local start_pid, length = uint(section["$184"]), uint(section["$144"])
            if type(name) ~= "string" or not start_pid or not length or start_pid ~= previous_end then
                error("invalid section position bounds")
            end
            previous_end = start_pid + length
            local matches = request.section and request.section == name
                or not request.section and request.pid and request.pid >= start_pid and request.pid <= previous_end
            if matches and length > 0 then
                local spim = book.native_section_name == name and book.native_section_index or entity(book, "$609", name)
                book.native_section_name, book.native_section_index = name, spim
                if type(spim) ~= "table" then error("position section index is missing") end
                local candidate, actual_length = section_chunks(spim["$181"], start_pid, true, request)
                if actual_length ~= length then error("position section length mismatch") end
                if candidate then
                    if found and (found ~= candidate or section_name ~= name) then error("ambiguous position section") end
                    found, section_name = candidate, name
                end
            end
        end
        max_pid = previous_end
    end
    if not found or not section_name or not max_pid or max_pid <= 0 or found > max_pid then
        error("exact KFX position could not be matched")
    end
    return { eid = request.eid, offset = request.offset, pid = found,
        section = section_name, percent = 100 * found / max_pid }
end

local function valid_position_request(request)
    return type(request) == "table" and uint(request.eid) and uint(request.offset)
        and (request.pid == nil or uint(request.pid))
        and (request.pid ~= nil or type(request.section) == "string")
end

-- A manual batch (for annotations) opens the container and position fragment
-- index once. Results are validated individually and no index survives the
-- callback. Cover extraction and regular reading do not use this entry point.
function M.withNativePositions(path, callback)
    local ok, result = pcall(function()
        local size = assert(lfs.attributes(path, "size"), "cannot read KFX size")
        return with_file(path, "rb", function(file)
            local book = index_container(file, size, true, POSITION_TYPES)
            return callback(function(request)
                if not valid_position_request(request) then return nil, "invalid position request" end
                local resolved, position = pcall(resolve_native_position, book, request)
                if not resolved then return nil, tostring(position) end
                return position
            end)
        end)
    end)
    if not ok then return nil, tostring(result) end
    return result
end

function M.nativePosition(path, request)
    if not valid_position_request(request) then return nil, "invalid position request" end
    return M.withNativePositions(path, function(resolve)
        local position, err = resolve(request)
        if not position then error(err, 0) end
        return position
    end)
end

return M
