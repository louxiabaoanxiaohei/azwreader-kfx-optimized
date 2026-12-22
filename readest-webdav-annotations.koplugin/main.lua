local ButtonDialog = require("ui/widget/buttondialog")
local DataStorage = require("datastorage")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local sha2 = require("ffi/sha2")
local socket = require("socket")
local util = require("util")
local T = require("ffi/util").template
local _ = require("gettext")

local Dav = require("readest_webdav_annotation_dav")
local Local = require("readest_webdav_annotation_local")
local Protocol = require("readest_webdav_annotation_protocol")

local ReadestWebDAVAnnotations = WidgetContainer:extend{
    name = "readest-webdav-annotations",
    is_doc_only = false,
}
local CONFIG_KEY = "readest_webdav_annotation_location_v1"
local DEVICE_KEY = "readest_webdav_annotation_device_v1"
local STATS_KEY = "readest_webdav_reading_stats_uploads_v1"
local STATS_PENDING = "readest_webdav_stats_pending_v1"
-- The reader and file manager create separate widget instances in one process.
local statsGeneration = 0
local statsScheduled
local statsUploading

local function message(text)
    UIManager:show(InfoMessage:new{ text = text })
end

local function newId()
    local source = assert(io.open("/dev/urandom", "rb"))
    local bytes = source:read(16)
    source:close()
    assert(bytes and #bytes == 16)
    return "ko-" .. bytes:gsub(".", function(byte)
        return ("%02x"):format(byte:byte())
    end)
end

local function nowMs()
    return math.floor(socket.gettime() * 1000)
end

local function accounts()
    local settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/cloudstorage.lua")
    local list = {}
    for _, server in ipairs(settings:readSetting("cs_servers", {})) do
        if server.type == "webdav" and type(server.address) == "string" and type(server.name) == "string" then
            list[#list + 1] = server
        end
    end
    return list
end

local function accountKey(server)
    return sha2.sha256(table.concat({ server.name, server.address, server.username or "" }, "\0"))
end

local function resolveAccount(config)
    if type(config) ~= "table" then
        return
    end
    for _, server in ipairs(accounts()) do
        if accountKey(server) == config.account then
            return server
        end
    end
end

function ReadestWebDAVAnnotations:init()
    self.ui.menu:registerToMainMenu(self)
    self:scheduleStatsUpload()
end

function ReadestWebDAVAnnotations:addToMainMenu(menuItems)
    menuItems.readest_webdav_annotations = {
        text = _("Readest WebDAV annotations"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Sync this book's annotations"),
                enabled_func = function() return Local.supports(self.ui) end,
                callback = function() self:sync() end,
            },
            {
                text = _("Upload reading statistics / 上传阅读时长"),
                callback = function() self:syncStats() end,
            },
            {
                text = _("Choose WebDAV account and folder"),
                callback = function() self:chooseAccount() end,
            },
        },
    }
end

function ReadestWebDAVAnnotations:chooseAccount(afterSave)
    local servers = accounts()
    if #servers == 0 then
        message(_("Add a WebDAV account in KOReader Cloud storage first."))
        return
    end
    local dialog
    local buttons = {}
    for _, account in ipairs(servers) do
        buttons[#buttons + 1] = {{
            text = account.name,
            callback = function()
                UIManager:close(dialog)
                self:chooseRoot(account, afterSave)
            end,
        }}
    end
    buttons[#buttons + 1] = {{
        text = _("Cancel"), callback = function() UIManager:close(dialog) end,
    }}
    dialog = ButtonDialog:new{ title = _("Choose a saved WebDAV account"), buttons = buttons }
    UIManager:show(dialog)
end

function ReadestWebDAVAnnotations:chooseRoot(account, afterSave)
    local config = G_reader_settings:readSetting(CONFIG_KEY)
    local input
    if config and config.account == accountKey(account) then
        input = config.root
    end
    local dialog
    dialog = InputDialog:new{
        title = _("WebDAV folder relative to the server address"),
        input = input or account.url or "",
        input_hint = _("Leave empty for the server root"),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            {
                text = _("Save"), is_enter_default = true,
                callback = function()
                    local root = Dav.cleanRoot(dialog:getInputText())
                    if not root then
                        message(_("Enter a folder path relative to the saved WebDAV address."))
                        return
                    end
                    G_reader_settings:saveSetting(CONFIG_KEY, {
                        account = accountKey(account), root = root,
                    }):flush()
                    UIManager:close(dialog)
                    if afterSave then afterSave() end
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function ReadestWebDAVAnnotations:trackChanges(eventItem)
    if not Local.supports(self.ui) then
        return
    end
    local state = Local.readState(self.ui)
    if state then
        Local.capture(self.ui, state, nowMs(), newId, eventItem)
        Local.save(self.ui, state)
    end
end

function ReadestWebDAVAnnotations:onAnnotationsModified(items)
    self:trackChanges(items[1])
end

function ReadestWebDAVAnnotations:onSaveSettings()
    self:trackChanges()
end

local function getDeviceId()
    local deviceId = G_reader_settings:readSetting(DEVICE_KEY)
    if not Protocol.validId(deviceId) then
        deviceId = newId()
        G_reader_settings:saveSetting(DEVICE_KEY, deviceId):flush()
    end
    return deviceId
end

function ReadestWebDAVAnnotations:runSync(account, root)
    local ui = self.ui
    local bookHash = util.partialMD5(ui.document.file)
    if not Protocol.validHash(bookHash) then
        return _("Could not read the book's partial MD5.")
    end
    local deviceId = getDeviceId()
    local ownFile = "device-" .. deviceId .. ".json"
    local state = Local.readState(ui)
    if state and state.bookHash ~= bookHash then
        return _("The current KFX differs from the one previously synced with these annotations.")
    end
    state = state or { bookHash = bookHash, device = ownFile, known = {}, pending = {} }
    state.device = ownFile
    Local.capture(ui, state, nowMs(), newId)
    Local.save(ui, state)
    if not ui.doc_settings:flush(nil, true) then
        return _("Could not save local annotation metadata.")
    end

    local fetched, fetchError = Dav.fetch(account, root, bookHash, ownFile)
    if not fetched then
        return _(fetchError)
    end
    local winners, upload = Protocol.merge(state, ownFile, fetched.notes)
    local items, nextState, changed, skipped = Local.prepare(ui, state, winners)
    local uploaded, publishError = Dav.publish(account, bookHash, ownFile, fetched, upload)
    if not uploaded then
        return _(publishError)
    end

    ui.annotation.annotations = items
    Local.save(ui, nextState)
    if not ui.doc_settings:flush(nil, true) then
        return _("Could not save the synced annotations on this device.")
    end
    if changed > 0 then
        if ui.view and ui.view.footer then
            ui.view.footer:maybeUpdateFooter()
        end
        UIManager:setDirty(ui.dialog, "ui")
    end
    if skipped > 0 then
        return T(_("Synced annotations. %1 annotation(s) skipped because their locations could not be matched."), skipped), true
    end
    return _("Annotations synced."), true
end

-- Optional completion callback for another plugin's explicitly requested
-- combined sync. Independent menu actions keep the existing behavior.
function ReadestWebDAVAnnotations:sync(on_complete)
    local function finish(success, text)
        if on_complete then on_complete(success, text) else message(text) end
    end
    if self.syncing then
        if on_complete then finish(false, _("Annotation sync is already running.")) end
        return
    end
    if not Local.supports(self.ui) then
        finish(false, _("Open a reflowable KFX book to sync its annotations."))
        return
    end
    local config = G_reader_settings:readSetting(CONFIG_KEY)
    local account = resolveAccount(config)
    local root = account and Dav.cleanRoot(config.root)
    if not root then
        if on_complete then
            finish(false, _("Choose the WebDAV account and folder in Readest WebDAV annotations."))
        else
            self:chooseAccount(function() self:sync() end)
        end
        return
    end
    local document = self.ui.document
    NetworkMgr:runWhenConnected(function()
        if self.syncing or self.ui.document ~= document then
            if self.ui.document == document and on_complete then
                finish(false, _("Annotation sync is already running."))
            end
            return
        end
        self.syncing = true
        local progress = InfoMessage:new{ text = _("Syncing annotations…") }
        UIManager:show(progress)
        UIManager:nextTick(function()
            local ok, result, success
            if self.ui.document == document then
                ok, result, success = pcall(self.runSync, self, account, root)
            end
            self.syncing = nil
            UIManager:close(progress)
            if self.ui.document == document then
                finish(ok and success == true, ok and result or _("Annotation sync failed. Please retry."))
            end
        end)
    end)
end

function ReadestWebDAVAnnotations:syncForNative(on_complete)
    return self:sync(on_complete)
end

function ReadestWebDAVAnnotations:markStatsPending()
    statsGeneration = statsGeneration + 1
    if not G_reader_settings:readSetting(STATS_PENDING) then
        G_reader_settings:saveSetting(STATS_PENDING, true):flush()
    end
end

function ReadestWebDAVAnnotations:scheduleStatsUpload()
    if statsScheduled or statsUploading or not G_reader_settings:readSetting(STATS_PENDING) then return end
    statsScheduled = true
    -- Let KOReader's Statistics module commit its page events before the worker reads.
    UIManager:scheduleIn(1, function()
        statsScheduled = false
        if not statsUploading and NetworkMgr:isConnected() then
            self:uploadStats(false)
        end
    end)
end

function ReadestWebDAVAnnotations:onCloseDocument()
    self:markStatsPending()
    self:scheduleStatsUpload()
end

function ReadestWebDAVAnnotations:onSuspend()
    if self.ui.document then self:markStatsPending() end
end

function ReadestWebDAVAnnotations:onResume()
    self:scheduleStatsUpload()
end

function ReadestWebDAVAnnotations:onNetworkConnected()
    self:scheduleStatsUpload()
end

function ReadestWebDAVAnnotations:uploadStats(interactive)
    if statsUploading then
        if interactive then message(_("Reading statistics upload is already running.")) end
        return
    end
    local config = G_reader_settings:readSetting(CONFIG_KEY)
    local account = resolveAccount(config)
    local root = account and Dav.cleanRoot(config.root)
    if not root then
        if interactive then self:chooseAccount(function() self:syncStats() end) end
        return
    end
    local Stats = require("readest_webdav_reading_stats")
    local Background = require("readest_webdav_stats_background")
    local deviceId = getDeviceId()
    local key = sha2.sha256(table.concat({ accountKey(account), root, deviceId }, "\0"))
    local uploads = G_reader_settings:readSetting(STATS_KEY, {})
    local generation = statsGeneration
    statsUploading = true
    local started = Background.run(function(acknowledged)
        return Stats.upload(account, root, deviceId, acknowledged)
    end, uploads[key] or {}, function(response)
        statsUploading = false
        if response and response.acknowledged then
            uploads[key] = response.acknowledged
            G_reader_settings:saveSetting(STATS_KEY, uploads):flush()
        end
        local result = response and response.result
        if result and statsGeneration == generation then
            G_reader_settings:delSetting(STATS_PENDING):flush()
        elseif statsGeneration ~= generation then
            self:scheduleStatsUpload()
        end
        if not interactive then return end
        if not result then
            message(_(response and response.error or "Reading statistics upload failed. Please retry."))
        elseif not result.hasHistory then
            message(_("No saved reading statistics. Enable KOReader reading statistics and finish a reading session first."))
        elseif result.months == 0 then
            message(_("Reading statistics are up to date."))
        else
            message(T(_("Uploaded %1 reading records across %2 month(s)."), result.records, result.months))
        end
    end)
    if not started then
        statsUploading = false
        if interactive then message(_("Reading statistics upload failed. Please retry.")) end
    elseif interactive then
        message(_("Uploading reading statistics in the background…"))
    end
end

function ReadestWebDAVAnnotations:syncStats()
    self:markStatsPending()
    NetworkMgr:runWhenConnected(function() self:uploadStats(true) end)
end

return ReadestWebDAVAnnotations
