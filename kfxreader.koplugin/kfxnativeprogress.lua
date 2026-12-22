-- Manual, same-device reading-position sync for books opened directly by
-- AZWReader. No work is performed during cover extraction, open or close.
local Extractor = require("kfxextractor")
local Dom = require("kfxsync_dom")
local Native = require("kfxsync_sidecar")
local UIManager = require("ui/uimanager")
local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local logger = require("logger")

local M = {}

local function notify(message)
    UIManager:show(InfoMessage:new{ text = message })
end

local function fail(reason)
    logger.warn("AZWReader native progress sync:", tostring(reason))
    notify("阅读进度同步未完成。\n" .. tostring(reason or "无法验证准确的阅读位置"))
end

function M.supports(ui)
    local doc = ui and ui.document
    return doc and doc.provider == "azwreader" and doc._is_kfx and ui.rolling and ui.doc_settings
        and type(doc.file) == "string" and doc.file:lower():match("%.kfx$")
        and (doc.file:match("^/mnt/us/documents/") or doc.file:match("^/mnt/base%-us/documents/"))
        and type(doc._azw_render_file) == "string"
end

local function guard(ui, action)
    if not M.supports(ui) then
        notify("请先使用 KFXreader 打开 Kindle 原生书库中的 KFX 书籍。")
        return true
    end
    local ok, reason = pcall(action)
    if not ok then fail(reason) end
    return true
end

local function position_from_reader(ui)
    local doc = ui.document
    local xp = ui.rolling:getLastProgress()
    local location, err = Dom.fromXPointer(doc._azw_render_file, doc, xp)
    if not location then return nil, err end
    local pos, pos_error = Extractor.nativePosition(doc.file, location)
    if not pos then return nil, pos_error end
    return pos, nil, xp, location.matched_text
end

local function prepare_progress(ui, state, direction)
    local doc = ui.document
    local native_position, pos_error = Extractor.nativePosition(doc.file, state.position)
    if not native_position then return nil, "转换原系统阅读坐标失败：" .. tostring(pos_error) end
    local local_position, local_error, xp, matched_text = position_from_reader(ui)
    if direction == "push" and state.count ~= 1 then return nil, "存在多个可读的 Kindle 原生进度文件" end
    if direction == "push" and not local_position then return nil, "定位当前 KOReader 阅读位置失败：" .. tostring(local_error) end
    local same = local_position and local_position.pid == native_position.pid
        and local_position.eid == native_position.eid and local_position.offset == native_position.offset
    local plan = { direction = direction, same = same, position = local_position, xp = xp,
        before = ui.rolling:getLastProgress(), state = state, doc = doc }
    if same then
        plan.details = "Kindle 原系统与 KOReader 的阅读位置一致。"
    elseif direction == "pull" then
        local target, xp_error, matched = Dom.toXPointer(doc._azw_render_file, doc, native_position)
        if not target then return nil, "定位 KOReader 页面失败：" .. tostring(xp_error) end
        plan.target = target
        plan.details = string.format("从 Kindle 同步进度 %.2f%%。", native_position.percent)
        if local_position then plan.details = plan.details .. string.format("\nKOReader 当前 %.2f%%。", local_position.percent) end
        if matched then plan.details = plan.details .. "\n已通过正文匹配定位阅读位置。" end
    else
        plan.details = string.format("同步 KOReader 进度 %.2f%% 到 Kindle。\nKindle 原系统当前 %.2f%%。",
            local_position.percent, native_position.percent)
        if matched_text then plan.details = plan.details .. "\n已通过正文匹配定位阅读位置。" end
        if local_position.pid < native_position.pid then plan.details = plan.details .. "\n原系统的当前阅读位置会移至更靠前的位置。" end
    end
    return plan
end

local function apply_progress(ui, plan)
    if plan.same then return true end
    if ui.document ~= plan.doc or ui.rolling:getLastProgress() ~= plan.before then
        return nil, "当前书籍或阅读位置已改变，请重新同步"
    end
    local latest, latest_error = Native.read(plan.doc.file)
    if not latest or latest.path ~= plan.state.path or latest.data ~= plan.state.data then
        return nil, latest_error or "Kindle 原系统阅读进度已改变，请重新同步"
    end
    if plan.direction == "push" then
        return Native.write(plan.doc.file, plan.state, plan.position)
    end
    ui.rolling:onGotoXPointer(plan.target)
    if ui.rolling:getLastProgress() ~= plan.target then return nil, "KOReader 未能确认跳转位置" end
    ui.rolling:onSaveSettings()
    if not ui.doc_settings:flush(nil, true) then return nil, "阅读位置已跳转，但未能确认保存成功" end
    return true
end

local function checked_call(callback, ...)
    local ok, result, err = pcall(callback, ...)
    if not ok then return nil, tostring(result) end
    return result, err
end

local function readest_instance(ui)
    local loaded, loader = pcall(require, "pluginloader")
    if not loaded or not loader.getPluginInstance then return nil end
    local plugin = loader:getPluginInstance("readest-webdav-annotations")
    if plugin and plugin.ui == ui and type(plugin.syncForNative) == "function" then return plugin end
end

local function finish_with_readest(ui, doc, Annotations, readest, messages)
    if not readest then
        messages[#messages + 1] = "Readest 联动入口不可用；Kindle 本地同步结果如上。"
        notify(table.concat(messages, "\n\n"))
        return
    end
    local NetworkMgr = require("ui/network/manager")
    if not NetworkMgr:isConnected() then
        notify(table.concat(messages, "\n\n") .. "\n\n等待 Readest 网络连接……")
    end
    local function completed(success, result)
        if ui.document ~= doc then return end
        messages[#messages + 1] = "Readest：" .. tostring(result)
        if success and Annotations then
            local follow = InfoMessage:new{ text = "正在将 Readest 新批注合并到 Kindle……" }
            UIManager:show(follow)
            UIManager:forceRePaint()
            local plan, error_message = checked_call(Annotations.prepare, ui)
            if plan then
                local applied, apply_error = checked_call(Annotations.apply, ui, plan)
                messages[#messages + 1] = applied and ("Readest → Kindle：" .. Annotations.summary(plan))
                    or ("Readest → Kindle 合并未完成：" .. tostring(apply_error))
                if not applied then logger.warn("AZWReader native annotation sync:", tostring(apply_error)) end
            else
                messages[#messages + 1] = "Readest → Kindle 合并未完成：" .. tostring(error_message)
                logger.warn("AZWReader native annotation sync:", tostring(error_message))
            end
            UIManager:close(follow)
        end
        notify(table.concat(messages, "\n\n"))
    end
    local ok, err = pcall(readest.syncForNative, readest, completed)
    if not ok then
        messages[#messages + 1] = "Readest 同步未完成。"
        logger.warn("AZWReader Readest sync:", tostring(err))
        notify(table.concat(messages, "\n\n"))
    end
end

local function synchronize(ui, direction)
    return guard(ui, function()
        local doc = ui.document
        local current = ui.rolling:getLastProgress()
        local state, err = Native.read(doc.file)
        if not state then fail("读取原系统进度失败：" .. tostring(err)); return end
        local loading = InfoMessage:new{ text = "正在检查当前书籍的阅读进度、笔记和划线……" }
        UIManager:show(loading)
        UIManager:forceRePaint()
        local progress, progress_error = checked_call(prepare_progress, ui, state, direction)
        local Annotations, annotation_error
        local loaded, module = pcall(require, "kfxnativeannotations")
        if loaded then Annotations = module else annotation_error = module end
        local annotations
        if Annotations then annotations, annotation_error = checked_call(Annotations.prepare, ui, state) end
        UIManager:close(loading)
        if not progress then logger.warn("AZWReader native progress sync:", tostring(progress_error)) end
        if not annotations then logger.warn("AZWReader native annotation sync:", tostring(annotation_error)) end
        local progress_details = progress and progress.details or ("阅读进度未能定位：" .. tostring(progress_error))
        local annotation_details = annotations and Annotations.summary(annotations)
            or ("笔记划线暂未能同步：" .. tostring(annotation_error))
        local readest = readest_instance(ui)
        local details = progress_details .. "\n\n" .. annotation_details
        if readest then details = details .. "\n\n同步 Readest 笔记划线，并将云端新批注合并回 Kindle。" end
        local changes = (progress and not progress.same) or (annotations and Annotations.hasChanges(annotations))
        if not changes and not readest then notify(details); return end
        UIManager:show(ConfirmBox:new{
            text = details .. "\n\n确认同步当前书籍？",
            ok_text = "同步",
            ok_callback = function()
                guard(ui, function()
                    if ui.document ~= doc or ui.rolling:getLastProgress() ~= current then
                        fail("当前书籍或阅读位置已改变，请重新同步。"); return
                    end
                    -- Keep both operations independently recoverable: a failure
                    -- to match annotations cannot disable reading-position sync.
                    local messages = {}
                    if progress then
                        local ok, progress_apply_error = checked_call(apply_progress, ui, progress)
                        if not ok then logger.warn("AZWReader native progress sync:", tostring(progress_apply_error)) end
                        messages[#messages + 1] = ok and (progress.same and "阅读进度一致。" or "阅读进度已同步。")
                            or ("阅读进度同步未完成：" .. tostring(progress_apply_error))
                    else
                        messages[#messages + 1] = progress_details
                    end
                    if annotations then
                        local ok, annotation_apply_error = checked_call(Annotations.apply, ui, annotations)
                        if not ok then logger.warn("AZWReader native annotation sync:", tostring(annotation_apply_error)) end
                        messages[#messages + 1] = ok and Annotations.summary(annotations)
                            or ("笔记划线同步未完成：" .. tostring(annotation_apply_error))
                    else
                        messages[#messages + 1] = annotation_details
                    end
                    finish_with_readest(ui, doc, Annotations, readest, messages)
                end)
            end,
        })
    end)
end

function M.pull(ui) return synchronize(ui, "pull") end
function M.push(ui) return synchronize(ui, "push") end

return M
