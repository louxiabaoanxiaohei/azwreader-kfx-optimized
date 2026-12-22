local DocumentRegistry = require("document/documentregistry")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local LegacyAZWDocument = require("legacyazwdocument")
local AZW3Document = require("azw3document")

local KFXreader = WidgetContainer:extend{
    name = "kfxreader",
    fullname = "KFXreader",
}

function KFXreader:init()
    -- .azw may be legacy MOBI6 rather than KF8. Handle the container ourselves
    -- so EXTH metadata/covers are available even when the payload is encrypted.
    DocumentRegistry:addProvider("azw", "application/vnd.amazon.ebook", LegacyAZWDocument, 120)
    DocumentRegistry:addProvider("azw", "application/x-mobipocket-ebook", LegacyAZWDocument, 120)
    DocumentRegistry:addProvider("azw", "application/vnd.amazon.mobi8-ebook", LegacyAZWDocument, 120)
    DocumentRegistry:addProvider("azw", "application/x-mobi8-ebook", LegacyAZWDocument, 120)

    -- Standalone AZW3/KF8 uses the Calibre-style reconstruction path.
    DocumentRegistry:addProvider("azw3", "application/vnd.amazon.mobi8-ebook", AZW3Document, 120)
    DocumentRegistry:addProvider("kfx", "application/vnd.amazon.kfx", LegacyAZWDocument, 120)
    DocumentRegistry:addProvider("kfx", "application/octet-stream", LegacyAZWDocument, 120)
    DocumentRegistry:addProvider("azw8", "application/vnd.amazon.kfx", LegacyAZWDocument, 120)

    if self.ui and self.ui.document and self.ui.menu then
        local doc = self.ui.document
        if doc.provider == "azwreader" and doc._is_kfx then
            self.ui.menu:registerToMainMenu(self)
        end
        local Dispatcher = require("dispatcher")
        -- Existing gesture and quick-action profiles refer to these action IDs.
        Dispatcher:registerAction("azwreader_native_pull", {
            category = "none", event = "AZWNativeProgressPull",
            title = "从 Kindle 导入进度并同步 Readest 笔记", reader = true,
        })
        Dispatcher:registerAction("azwreader_native_push", {
            category = "none", event = "AZWNativeProgressPush",
            title = "同步 Kindle 和 Readest", reader = true,
        })
    end
end

-- The document is loaded, but CREngine has not laid out its pages yet.
-- Set comic margins once in this book's settings using the normal KOReader
-- margin controller. ZenOS' reserved status-bar regions are respected and
-- users can subsequently adjust their preferred margins for this comic.
function KFXreader:onPreRenderDocument(config)
    local doc = self.ui and self.ui.document
    local info = doc and doc.provider == "azwreader" and doc._is_kfx and doc._azw_info
    if not info or not info.comic_layout then return end
    local typeset, configurable = self.ui.typeset, doc.configurable
    if not config:readSetting("azwreader_comic_layout_v1") and typeset and configurable then
        configurable.h_page_margins = { 0, 0 }
        configurable.t_page_margin = 0
        configurable.b_page_margin = 0
        typeset.unscaled_margins = { 0, 0, 0, 0 }
        typeset:onSetPageMargins(typeset.unscaled_margins)
        if configurable.embedded_css ~= 1 then
            configurable.embedded_css = 1
            doc:setEmbeddedStyleSheet(1)
        end
        config:saveSetting("azwreader_comic_layout_v1", true)
    end
    local rolling = self.ui.rolling
    if rolling and rolling.xpointer then
        local id = require("kfxcomiclayout").markerImageId(rolling.xpointer, info.comic_image_ids)
        if id and doc:isXPointerInDocument("#" .. id) then
            local xp = doc:getNormalizedXPointer("#" .. id)
            if type(xp) == "string" and doc:isXPointerInDocument(xp) then
                rolling.xpointer = xp
                config:saveSetting("last_xpointer", xp)
            end
        end
    end
end

function KFXreader:addToMainMenu(menu_items)
    local function enabled()
        local doc = self.ui.document
        return doc and doc.provider == "azwreader" and doc._is_kfx
            and type(doc.file) == "string" and doc.file:lower():match("%.kfx$") ~= nil
    end
    menu_items.azwreader_native_progress = {
        text = "Kindle 和 Readest 同步",
        sorting_hint = "tools",
        enabled_func = enabled,
        sub_item_table = {
            { text = "从 Kindle 导入进度并同步三方笔记", callback = function() self:onAZWNativeProgressPull() end },
            { text = "同步 Kindle 和 Readest（当前进度与三方笔记）", callback = function() self:onAZWNativeProgressPush() end },
        },
    }
end

function KFXreader:onAZWNativeProgressPull()
    return require("kfxnativeprogress").pull(self.ui)
end

function KFXreader:onAZWNativeProgressPush()
    return require("kfxnativeprogress").push(self.ui)
end

return KFXreader
