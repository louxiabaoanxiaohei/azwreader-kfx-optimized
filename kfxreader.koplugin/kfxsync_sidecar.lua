-- Native Kindle last-read position access. The book, its rare-state data
-- and the Kindle catalog database are outside this small, manual operation.
local Codec = require("kfxsync_codec")
local DataStorage = require("datastorage")
local lfs = require("libs/libkoreader-lfs")
local ffi = require("ffi")
local ffiUtil = require("ffi/util")
local md5 = require("ffi/sha2").md5
require("ffi/posix_h")

local M = {}
local MAX_BYTES = 2 * 1024 * 1024
local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function uint(n)
    return type(n) == "number" and n >= 0 and n <= 4294967295 and n == math.floor(n)
end

local function little_endian(n)
    return string.char(n % 256, math.floor(n / 256) % 256,
        math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256)
end

local function u32(bytes, first)
    return bytes[first] + 256 * bytes[first + 1] + 65536 * bytes[first + 2] + 16777216 * bytes[first + 3]
end

local function encode_long(eid, offset)
    local raw = string.char(1) .. little_endian(eid) .. little_endian(offset)
    local chunks = {}
    for i = 1, 9, 3 do
        local a, b, c = raw:byte(i, i + 2)
        local n = a * 65536 + b * 256 + c
        for _, shift in ipairs({ 18, 12, 6, 0 }) do
            local j = math.floor(n / 2 ^ shift) % 64 + 1
            chunks[#chunks + 1] = alphabet:sub(j, j)
        end
    end
    return table.concat(chunks)
end

local function decode_long(encoded)
    if type(encoded) ~= "string" or #encoded ~= 12 then return nil end
    local bytes = {}
    for group = 1, 12, 4 do
        local n = 0
        for i = group, group + 3 do
            local index = alphabet:find(encoded:sub(i, i), 1, true)
            if not index then return nil end
            n = n * 64 + index - 1
        end
        bytes[#bytes + 1] = math.floor(n / 65536)
        bytes[#bytes + 1] = math.floor(n / 256) % 256
        bytes[#bytes + 1] = n % 256
    end
    if bytes[1] ~= 1 then return nil end
    return u32(bytes, 2), u32(bytes, 6)
end

local function decode_position(value)
    if type(value) ~= "string" then return nil end
    local long, pid = value:match("^([^:]+):(%d+)$")
    pid = tonumber(pid)
    local eid, offset = decode_long(long)
    if not eid or not uint(pid) then return nil end
    return { long = long, eid = eid, offset = offset, pid = pid }
end

M.decodePosition = decode_position

function M.encodePosition(position)
    if not position or not uint(position.eid) or not uint(position.offset) or not uint(position.pid) then return nil end
    return encode_long(position.eid, position.offset) .. ":" .. position.pid
end

local function from_store(store)
    local best, score
    for _, name in ipairs({ "lpr", "updated_lpr", "erl" }) do
        for _, object in ipairs(Codec.objects(store, name)) do
            local value, stamp = Codec.position_from_object(object)
            local position = decode_position(value)
            if position then
                local priority = (name == "lpr" and 1e15 or 0) + (stamp or -1)
                if not score or priority > score then
                    score, best = priority, position
                    best.timestamp_ms = stamp
                end
            end
        end
    end
    return best
end

function M.parse(data)
    local store, err = Codec.parse(data)
    if not store then return nil, err end
    local position = from_store(store)
    if not position then return nil, "Kindle has no readable last-page position" end
    return position
end

-- Pure in-memory transformation, also used by tests. Untouched objects must
-- survive a byte-exact round trip before the rewrite is allowed.
function M.rewrite(data, position, timestamp)
    if not uint(position.eid) or not uint(position.offset) or not uint(position.pid) then
        return nil, "invalid native KFX coordinate"
    end
    local store, err = Codec.parse(data)
    if not store then return nil, err end
    if Codec.encode(store) ~= data then return nil, "native data cannot be round-tripped safely" end
    if not from_store(store) then return nil, "native last-read position is unavailable" end
    local long = encode_long(position.eid, position.offset)
    local value = long .. ":" .. position.pid
    local changed = 0
    for _, name in ipairs({ "lpr", "updated_lpr", "erl" }) do
        for _, object in ipairs(Codec.objects(store, name)) do
            local old = Codec.position_from_object(object)
            if decode_position(old) then
                if not Codec.set_object_position(object, value, timestamp) then return nil, "unsupported native position object" end
                changed = changed + 1
            end
        end
    end
    if changed == 0 then return nil, "no writable last-read position" end
    for _, object in ipairs(Codec.objects(store, "fpr")) do
        local old = decode_position(Codec.position_from_object(object))
        if old and old.pid < position.pid then
            if not Codec.set_object_position(object, value, timestamp) then return nil, "unsupported furthest-read position" end
        end
    end
    for _, object in ipairs(Codec.objects(store, "sync_lpr")) do
        local first = object.values and object.values[1]
        if first and first.tag == 0 then first.value = true end
    end
    local encoded = Codec.encode(store)
    if type(encoded) ~= "string" then return nil, "could not encode native reading state" end
    local readback = M.parse(encoded)
    if not readback or readback.long ~= long or readback.pid ~= position.pid then
        return nil, "native position readback failed"
    end
    return encoded
end

local function read_file(path)
    local size = lfs.attributes(path, "size")
    if not size or size <= 0 or size > MAX_BYTES then return nil end
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    return data
end

local function native_path(path)
    return type(path) == "string"
        and path:lower():match("%.kfx$")
        and (path:match("^/mnt/us/documents/.+") or path:match("^/mnt/base%-us/documents/.+"))
        and not path:find("/../", 1, true)
end

function M.read(book_path)
    if not native_path(book_path) then return nil, "only local Kindle-library KFX books support native sync" end
    local dir = book_path:sub(1, -5) .. ".sdr"
    if lfs.attributes(dir, "mode") ~= "directory" then
        return nil, "open this book in the native Kindle reader first to initialize its reading state"
    end
    local best, count = nil, 0
    for name in lfs.dir(dir) do
        if name:match("%.yjf$") then
            local path = dir .. "/" .. name
            if lfs.attributes(path, "mode") == "file" then
                local data = read_file(path)
                local position = data and M.parse(data)
                if position then
                    count = count + 1
                    local modified = lfs.attributes(path, "modification") or 0
                    if not best or modified > best.modified then
                        best = { path = path, data = data, position = position, modified = modified }
                    end
                end
            end
        end
    end
    if not best then return nil, "no readable native Kindle reading state found" end
    best.count = count
    return best
end

-- Pair the rare-state sidecar with the already verified frequent-state
-- filename. Do not guess a target from an unrelated book or account.
function M.readRareState(book_path, progress)
    if not native_path(book_path) then return nil, "invalid native book path" end
    if not progress then
        local err
        progress, err = M.read(book_path)
        if not progress then return nil, err end
    end
    if progress.count ~= 1 then return nil, "native reading state is ambiguous" end
    local path = progress.path:sub(1, -2) .. "r"
    local data = read_file(path)
    if not data then return nil, "native .yjr unavailable; open this book in Kindle first" end
    local store, err = Codec.parse(data)
    if not store or Codec.encode(store) ~= data then return nil, err or "rare-state cannot be round-tripped safely" end
    return { path = path, data = data }
end

local function ensure_directory(path)
    if lfs.attributes(path, "mode") ~= "directory" and not lfs.mkdir(path) then
        error("cannot create native progress backup directory")
    end
end

-- Kindle user storage may use mount-wide permissions. Avoid calling chmod
-- when the temporary file already has the required mode. KOReader's POSIX
-- FFI headers do not declare fchmod, so load it only when necessary.
local function preserve_permissions(f, path, permissions)
    if lfs.attributes(path, "permissions") == permissions then return true end
    local mode, bit = 0, 256
    for i = 1, 9 do
        if permissions:sub(i, i) ~= "-" then mode = mode + bit end
        bit = bit / 2
    end
    local ok, result = pcall(function()
        local declared = pcall(function() return ffi.C.fchmod end)
        if not declared then ffi.cdef("int fchmod(int fd, mode_t mode);") end
        return ffi.C.fchmod(ffi.C.fileno(f), mode)
    end)
    return ok and result == 0 and lfs.attributes(path, "permissions") == permissions
end

local function write_file(path, data, permissions)
    if lfs.attributes(path) then return nil, "temporary or backup file already exists" end
    local f, err = io.open(path, "wb")
    if not f then return nil, err end
    local ok, write_error = f:write(data)
    if ok and permissions and not preserve_permissions(f, path, permissions) then
        ok, write_error = nil, "cannot preserve native sidecar permissions"
    end
    if ok then ok, write_error = ffiUtil.fsyncOpenedFile(f, true) end
    local closed, close_error = f:close()
    if not ok or not closed or read_file(path) ~= data then
        os.remove(path)
        return nil, write_error or close_error or "write verification failed"
    end
    return true
end

local function backup_file(book_path, data, extension, origin)
    local timestamp = math.floor(os.time() * 1000)
    local root = (DataStorage.getFullDataDir and DataStorage:getFullDataDir() or DataStorage:getDataDir()) .. "/kfx-native-sync-backups"
    ensure_directory(root)
    local dir = root .. "/" .. md5(book_path)
    ensure_directory(dir)
    local suffix = tostring(timestamp) .. "-" .. tostring(ffi.C.getpid())
    local backup = dir .. "/" .. suffix .. extension
    local sequence = 0
    while lfs.attributes(backup) do
        sequence = sequence + 1
        backup = dir .. "/" .. suffix .. "-" .. sequence .. extension
    end
    local saved, backup_error = write_file(backup, data)
    if not saved then return nil, "could not save native-state backup: " .. tostring(backup_error) end
    if origin then
        local recorded, record_error = write_file(backup .. ".path", origin)
        if not recorded then return nil, "could not record backup origin: " .. tostring(record_error) end
    end
    local backup_synced, sync_error = ffiUtil.fsyncDirectory(backup)
    if not backup_synced then return nil, "could not persist native-state backup: " .. tostring(sync_error) end

    return backup
end

local function commit(book_path, current, encoded, extension)
    if encoded == current.data then return true end
    if type(encoded) ~= "string" or #encoded > MAX_BYTES then return nil, "native data exceeds safe write limit" end
    local backup, backup_error = backup_file(book_path, current.data, extension, current.path)
    if not backup then return nil, backup_error end
    local suffix = tostring(os.time()) .. "-" .. tostring(ffi.C.getpid())
    local permissions = lfs.attributes(current.path, "permissions")
    if type(permissions) ~= "string" or #permissions < 9 then return nil, "cannot read native sidecar permissions" end
    local temporary = current.path .. ".kfxsync-tmp-" .. suffix
    local wrote, write_error = write_file(temporary, encoded, permissions)
    if not wrote then return nil, write_error end
    if read_file(current.path) ~= current.data then
        os.remove(temporary)
        return nil, "native reading state changed before commit"
    end
    local renamed, rename_error = os.rename(temporary, current.path)
    if not renamed then
        os.remove(temporary)
        return nil, rename_error
    end
    local synced, directory_error = ffiUtil.fsyncDirectory(current.path)
    if not synced then return nil, "native state written; directory sync failed: " .. tostring(directory_error) end
    if read_file(current.path) ~= encoded then return nil, "native state readback changed; backup retained" end
    return true, backup
end

function M.write(book_path, previous, position)
    if not native_path(book_path) then return nil, "invalid native book path" end
    -- Re-resolve the same book and reject any change between confirmation and
    -- writing, including another native reader session or conflicting sidecar.
    local current, err = M.read(book_path)
    if not current then return nil, err end
    if current.count ~= 1 or current.path ~= previous.path or current.data ~= previous.data then
        return nil, "native reading state changed or is ambiguous; reopen the sync menu"
    end
    local timestamp = math.floor(os.time() * 1000)
    local encoded, encode_error = M.rewrite(current.data, position, timestamp)
    if not encoded then return nil, encode_error end
    if encoded == current.data then return true end

    return commit(book_path, current, encoded, ".yjf")
end

function M.writeRareState(book_path, previous, encoded)
    local current, err = M.readRareState(book_path)
    if not current then return nil, err end
    if current.path ~= previous.path or current.data ~= previous.data then
        return nil, "native annotations changed; reopen the sync menu"
    end
    local checked, check_error = Codec.parse(encoded)
    if not checked or Codec.encode(checked) ~= encoded then return nil, check_error or "rare-state readback failed" end
    return commit(book_path, current, encoded, ".yjr")
end

function M.backupLocalAnnotations(book_path, data)
    if not native_path(book_path) then return nil, "invalid native book path" end
    return backup_file(book_path, data, ".annotations.lua")
end

return M
