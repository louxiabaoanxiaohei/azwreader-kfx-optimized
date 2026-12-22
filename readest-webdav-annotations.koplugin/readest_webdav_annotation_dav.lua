local http = require("socket.http")
local json = require("rapidjson")
local ltn12 = require("ltn12")
local socketutil = require("socketutil")
local util = require("util")
local Protocol = require("readest_webdav_annotation_protocol")

local Dav = {}

local DIR = "Readest-Annotations-v1"
local MAX_BYTES = 16 * 1024 * 1024
local PROPFIND = [[<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>]]

function Dav.cleanRoot(root)
    if type(root) ~= "string" or root:find("[%c\\]") then
        return
    end
    for segment in root:gmatch("[^/]+") do
        if segment == "." or segment == ".." then
            return
        end
    end
    return root:gsub("^/+", ""):gsub("/+$", ""):gsub("/+", "/")
end

local sslConnect

local function connectSecurely()
    if sslConnect then
        return sslConnect
    end
    local ffi = require("ffi")
    ffi.cdef[[
        void *BIO_new_mem_buf(const void *buf, int len);
        int BIO_free(void *bio);
        void *PEM_read_bio_X509(void *bio, void **out, void *callback, void *userdata);
        void X509_free(void *cert);
        int X509_check_host(void *cert, const char *host, size_t len, unsigned int flags, char **matched);
        int X509_check_ip_asc(void *cert, const char *ip, unsigned int flags);
    ]]
    local crypto = ffi.loadlib("crypto", "57")
    local tls = require("ssl.https").tcp{ verify = "peer", cafile = "data/ca-bundle.crt" }
    sslConnect = function()
        local connection = tls()
        local connect = connection.connect
        function connection:connect(host, port)
            local ok, err = connect(self, host, port)
            if not ok then
                return nil, err
            end
            local cert = self.sock:getpeercertificate()
            local pem = cert and cert:pem()
            local bio = pem and crypto.BIO_new_mem_buf(pem, #pem)
            local x509
            if bio ~= nil then
                x509 = crypto.PEM_read_bio_X509(bio, nil, nil, nil)
                crypto.BIO_free(bio)
            end
            local valid = false
            if x509 ~= nil then
                if host:find(":", 1, true) or host:match("^%d+%.%d+%.%d+%.%d+$") then
                    valid = crypto.X509_check_ip_asc(x509, host, 0) == 1
                else
                    valid = crypto.X509_check_host(x509, host, #host, 4, nil) == 1
                end
                crypto.X509_free(x509)
            end
            if not valid then
                self:close()
                return nil, "server certificate name mismatch"
            end
            return 1
        end
        return connection
    end
    return sslConnect
end

local function request(account, method, url, headers, body)
    local bytes, chunks = 0, {}
    if body then
        headers["Content-Length"] = #body
    end
    local create = url:match("^https://") and connectSecurely()
    socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
    local ok, _, status, responseHeaders = pcall(http.request, {
        create = create or nil,
        url = url, method = method, headers = headers, redirect = false,
        user = account.username, password = account.password,
        source = body and ltn12.source.string(body),
        sink = function(chunk)
            if chunk then
                bytes = bytes + #chunk
                if bytes > MAX_BYTES then
                    return nil, "response too large"
                end
                chunks[#chunks + 1] = chunk
            end
            return 1
        end,
    })
    socketutil:reset_timeout()
    if ok and type(status) == "number" then
        return status, table.concat(chunks), responseHeaders or {}
    end
end

local function propfind(account, url, depth)
    return request(account, "PROPFIND", url,
        { ["Depth"] = depth, ["Content-Type"] = "application/xml; charset=utf-8" }, PROPFIND)
end

local function elements(xml, name)
    local entries = xml:gmatch("<([%w_.-]*:?" .. name .. ")%f[%s>][^>]*>(.-)</%1%s*>")
    return function()
        for tag, contents in entries do
            if (tag:match(":(.+)$") or tag) == name then
                return contents
            end
        end
    end
end

local function listFiles(account, url)
    local status, xml = propfind(account, url, "1")
    if status ~= 207 then
        return nil, status
    end
    local items, seen = {}, {}
    local multistatus = elements(xml, "multistatus")()
    if not multistatus then
        return nil, 207
    end
    -- Construct request URLs from safe filenames only. WebDAV hrefs can be absolute URLs.
    for response in elements(multistatus, "response") do
        local href = elements(response, "href")()
        if not href then
            return nil, 207
        end
        local path = util.urlDecode(util.htmlEntitiesToUtf8(href:match("^%s*(.-)%s*$")))
        local filename = path:match("([^/]+)$")
        if Protocol.isDeviceFile(filename) and not seen[filename] then
            items[#items + 1] = filename
            seen[filename] = true
        end
    end
    table.sort(items)
    return items
end

local function ensureDirectory(account, url)
    local status = request(account, "MKCOL", url, {})
    if status == 201 then
        return true
    end
    -- Another device may have created it since the listing attempt.
    if status == 405 or status == 409 then
        return propfind(account, url, "0") == 207
    end
end

local function readableStatus(action, status)
    return status and ("%s (HTTP %s)"):format(action, status) or action
end

local function baseAddress(account, root)
    local host = account.address:match("^https?://([^/?#]+)")
    if not host or host:find("@", 1, true) or account.address:find("[?#%c]") then
        return nil, "Check the saved WebDAV server address."
    end
    local baseUrl = account.address:gsub("/+$", "") .. "/"
    if root ~= "" then
        baseUrl = baseUrl .. util.urlEncode(root, "/") .. "/"
    end
    return baseUrl
end

function Dav.fetch(account, root, bookHash, ownFile)
    local baseUrl, err = baseAddress(account, root)
    if not baseUrl then return nil, err end
    local serviceUrl = baseUrl .. DIR .. "/"
    local bookUrl = serviceUrl .. bookHash .. "/"
    local files, status = listFiles(account, bookUrl)
    if not files and status == 404 then
        if not ensureDirectory(account, serviceUrl) or not ensureDirectory(account, bookUrl) then
            return nil, "Could not create the annotation folder. Check the saved WebDAV start folder."
        end
        files, status = listFiles(account, bookUrl)
    end
    if not files then
        return nil, readableStatus("Could not list the annotation folder.", status)
    end
    local result = { notes = {}, ownUrl = bookUrl .. ownFile }
    for _, file in ipairs(files) do
        local code, body, headers = request(account, "GET", bookUrl .. file, {})
        if code ~= 200 then
            return nil, readableStatus("Could not read an annotation snapshot.", code)
        end
        local ok, decoded = pcall(json.decode, body)
        local notes = ok and Protocol.decodeSnapshot(decoded, bookHash)
        if not notes then
            return nil, "An annotation snapshot is invalid or uses an unsupported version."
        end
        result.notes[file] = notes
        if file == ownFile then
            result.etag = headers.etag
        end
    end
    return result
end

function Dav.publish(account, bookHash, ownFile, fetched, notes)
    local existing = fetched.notes[ownFile]
    local changed = false
    for id, note in pairs(notes) do
        if not existing or not Protocol.sameNote(existing[id], note) then
            changed = true
            break
        end
    end
    if not changed then
        return true
    end
    local body = json.encode({
        version = 1, bookHash = bookHash, notes = json.array(Protocol.orderedNotes(notes)),
    })
    if not body or #body > MAX_BYTES then
        return nil, "Could not encode the annotation snapshot."
    end
    local headers = { ["Content-Type"] = "application/json; charset=utf-8" }
    if not existing then
        headers["If-None-Match"] = "*"
    elseif type(fetched.etag) == "string" then
        -- KOReader's WebDAV implementation uses the strong form for writes.
        headers["If-Match"] = fetched.etag:gsub("^%s*[Ww]/", "")
    end
    local status = request(account, "PUT", fetched.ownUrl, headers, body)
    if status and status >= 200 and status < 300 then
        return true
    end
    return nil, readableStatus("Could not save the annotation snapshot. Please retry.", status)
end

function Dav.publishReadingStats(account, root, deviceId, month, body)
    if not Protocol.validId(deviceId) or not month:match("^%d%d%d%d%-%d%d$") or #body > MAX_BYTES then
        return nil, "Invalid or oversized reading statistics snapshot."
    end
    local baseUrl, err = baseAddress(account, root)
    if not baseUrl then return nil, err end
    local folder = baseUrl .. "Readest-Reading-Stats-v1/"
    local url = folder .. "device-" .. deviceId .. "--" .. month .. ".json"
    local headers = { ["Content-Type"] = "application/json; charset=utf-8" }
    local status = request(account, "PUT", url, headers, body)
    if status == 404 or status == 409 then
        if not ensureDirectory(account, folder) then
            return nil, "Could not create the reading statistics folder. Check the saved WebDAV start folder."
        end
        status = request(account, "PUT", url, headers, body)
    end
    if status and status >= 200 and status < 300 then return true end
    return nil, readableStatus("Could not upload reading statistics. Please retry.", status)
end

return Dav
