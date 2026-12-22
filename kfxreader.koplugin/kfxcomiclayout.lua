-- Derive a paged, image-only comic view from the existing KFX HTML cache.
-- The original cache, section order, element IDs, and DOM element structure
-- are preserved, so existing bookmarks and native position mapping stay valid.
local lfs = require("libs/libkoreader-lfs")
local md5 = require("ffi/sha2").md5

local M = {}
local LAYOUT_VERSION = "comic-v1"
local MAX_HTML_BYTES = 8 * 1024 * 1024
local SECTION = '(<section class="kfx%-section" data%-kfx%-section="[^"]+">)(.-)</section>'
local MARKER = '<div class="kfx%-pagebreak"></div>'

-- CREngine already reduces a large image to fit the available page height.
-- Giving each image a centered block with no surrounding box/line strut and
-- giving the next actual section the forced break prevents empty pages.
local COMIC_CSS = [[
body { margin: 0 !important; padding: 0 !important; line-height: 0; }
.kfx-pagebreak { display: none !important; page-break-before: auto !important; page-break-after: auto !important; height: 0; margin: 0; padding: 0; }
section.kfx-section { display: block; margin: 0 !important; padding: 0 !important; border: 0; text-align: center; text-indent: 0; line-height: 0; page-break-inside: avoid; page-break-before: auto; page-break-after: auto; }
section.kfx-comic-page { page-break-before: always !important; }
section.kfx-section div, section.kfx-section p { margin: 0 !important; padding: 0 !important; border: 0; text-align: center; text-indent: 0; line-height: 0; }
section.kfx-section img { display: block !important; margin: 0 auto !important; padding: 0 !important; border: 0; width: 100%; height: auto; max-width: 100%; max-height: 100vh; vertical-align: top; page-break-inside: avoid; page-break-before: auto; page-break-after: auto; }
]]

-- Only use this layout if every section consists of a single image with
-- optional anchor/container markup and without visible text. Mixed and
-- complex fixed-layout books retain their existing rendering.
function M.make(html)
    local body = html:match("<body>(.*)</body>")
    if not body then return nil, "cached HTML body unavailable" end
    local image_ids = {}
    for _, section in body:gmatch(SECTION) do
        local images = 0
        local image_id
        for tag in section:gmatch("<img%s[^>]+>") do
            images = images + 1
            image_id = tag:match('id="(kfx%-eid%-%d+)"')
        end
        if images ~= 1 or section:gsub("<[^>]+>", ""):find("%S") then
            return nil, "not a single-image-per-section comic"
        end
        image_ids[#image_ids + 1] = image_id or false
    end
    if #image_ids == 0 then return nil, "no image pages" end
    local outside, sections = body:gsub(SECTION, "")
    local markers
    outside, markers = outside:gsub(MARKER, "")
    if outside:find("%S") or sections ~= #image_ids or markers ~= sections - 1 then
        return nil, "unexpected content between image sections"
    end

    local index = 0
    local changed = html:gsub('(<section class="kfx%-section)(" data%-kfx%-section="[^"]+">)', function(prefix, suffix)
        index = index + 1
        -- Force the break on the non-empty next section, not the empty marker.
        return prefix .. (index == 1 and " kfx-comic-first" or " kfx-comic-page") .. suffix
    end)
    if index ~= #image_ids then return nil, "image section count changed" end
    local styles
    changed, styles = changed:gsub("<style>.-</style>", function()
        return "<style>" .. COMIC_CSS .. "</style>"
    end, 1)
    if styles ~= 1 then return nil, "cached stylesheet unavailable" end
    return changed, image_ids
end

local function read_file(path)
    local size = lfs.attributes(path, "size")
    if not size or size < 1 or size > MAX_HTML_BYTES then return nil end
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    return data
end

function M.prepare(path, write_atomic)
    local original = read_file(path)
    if not original then return nil, "comic HTML unavailable or too large" end
    local changed, image_ids = M.make(original)
    if not changed then return nil, image_ids end
    local directory = path:match("^(.*)/[^/]+$")
    if not directory then return nil, "comic cache directory unavailable" end
    -- A different filename/content invalidates CREngine's old pagination
    -- cache. Original resource files remain in the same directory.
    local output = directory .. "/" .. LAYOUT_VERSION .. "-" .. md5(changed) .. ".html"
    if read_file(output) ~= changed then
        write_atomic(output, function(f) assert(f:write(changed)) end)
        if read_file(output) ~= changed then return nil, "comic HTML write verification failed" end
    end
    return output, image_ids
end

-- A user may have stopped on one of the old synthetic blank pages. Keep the
-- old hidden marker in the DOM, but if it was the saved reading location,
-- move to the next actual image rather than opening a hidden element.
function M.markerImageId(xpointer, image_ids)
    if type(xpointer) ~= "string" or type(image_ids) ~= "table" then return nil end
    local index = xpointer:match("^/html/body/div%[(%d+)%]%.%d+$")
        or xpointer:match("^/html/body/div%[(%d+)%]$")
    if not index and (xpointer:match("^/html/body/div%.%d+$") or xpointer == "/html/body/div") then
        index = 1
    end
    index = tonumber(index)
    if index and index >= 1 and index < #image_ids then return image_ids[index + 1] or nil end
end

return M
