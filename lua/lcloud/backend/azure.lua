--- Backend for Azure Blob Storage.
--
-- Signs requests with Shared Key, appends a SAS token, or sends an
-- Azure AD (Entra ID) token of a service principal. Objects are block
-- blobs; a multipart upload is a sequence of blocks committed with a
-- block list. All requests go through `lcloud.core.http`.
--
-- Settings (`cfg` of `fs:auth("azure", cfg)`), one of:
--
-- * `connectionString`: as shown in the Azure portal, or the one of
--   Azurite; it may hold `AccountKey` or `SharedAccessSignature`
-- * `accountName` and `accountKey`: Shared Key
-- * `accountName` and `sasToken`: a SAS token, with or without a
--   leading `?`
-- * `tenantId`, `clientId`, `clientSecret` and `accountName`: a service
--   principal; needs the role "Storage Blob Data Contributor"
--
-- Optional: `endpoint`, the blob endpoint URL (default
-- `https://<accountName>.blob.core.windows.net`; a path after the host,
-- as with Azurite, is kept; `https://` or, for emulators only,
-- `http://`), and `authority`, the Azure AD host (default
-- `https://login.microsoftonline.com`). Any other field raises an
-- error, and so does an account key that is not Base64.
--
-- `presign` works only with an account key; with a SAS token or a
-- service principal it returns `NotSupported`.
--
-- Without `cfg`, the backend reads `AZURE_STORAGE_CONNECTION_STRING`,
-- or else `AZURE_TENANT_ID`, `AZURE_CLIENT_ID`, `AZURE_CLIENT_SECRET`
-- and `AZURE_STORAGE_ACCOUNT`; when none are set, `new` fails with kind
-- `Auth` and code `NoCredentials`.
--
-- An account with a hierarchical namespace (ADLS Gen2) has real
-- folders. `list` leaves them out, `head` reports one with
-- `directory = true`, and `deleteTree` removes them with everything
-- below (see `doc/ldoc/manual/05-cloud-services.md`).
--
-- Internal module; scripts use it through `lcloud`.
-- @module lcloud.backend.azure

local http = require("lcloud.core.http")
local errors = require("lcloud.core.errors")
local crypto = require("lcloud.core.crypto")
local util = require("lcloud.core.util")
local xml = require("lcloud.core.xml")

local M = {}

--- The REST API version sent as `x-ms-version`.
M.version = "2021-12-02"

local MIB = 1024 * 1024

--- Limits of block blobs (REST version 2019-12-12 and later).
-- `minPart` is lcloud's floor; Azure itself accepts blocks of any size.
-- @table limits
-- @field minPart smallest block lcloud sends, 1 MiB
-- @field maxPart largest block, 4000 MiB
-- @field maxParts most blocks of one blob, 50000
-- @field maxSinglePut largest blob of a single `Put Blob`, 5000 MiB
M.limits = {
   minPart = MIB,
   maxPart = 4000 * MIB,
   maxParts = 50000,
   maxSinglePut = 5000 * MIB,
}

-- renew a token this many seconds before it expires
local TOKEN_MARGIN = 300

-- the longest wait for a pending server-side copy, in seconds
local COPY_LIMIT = 3600

-- Azure error codes and their kinds; the rest goes by the status
local kindOfCode = {
   BlobNotFound = "NotFound",
   ContainerNotFound = "NotFound",
   ResourceNotFound = "NotFound",
   CannotVerifyCopySource = "NotFound",
   AuthenticationFailed = "Auth",
   InvalidAuthenticationInfo = "Auth",
   NoAuthenticationInformation = "Auth",
   ExpiredToken = "Auth",
   AuthorizationFailure = "AccessDenied",
   AuthorizationPermissionMismatch = "AccessDenied",
   AuthorizationResourceTypeMismatch = "AccessDenied",
   AuthorizationServiceMismatch = "AccessDenied",
   AuthorizationProtocolMismatch = "AccessDenied",
   AuthorizationSourceIPMismatch = "AccessDenied",
   InsufficientAccountPermissions = "AccessDenied",
   AccountIsDisabled = "AccessDenied",
   ConditionNotMet = "Conflict",
   BlobAlreadyExists = "Conflict",
   DirectoryIsNotEmpty = "Conflict",
   PathAlreadyExists = "Conflict",
   TargetConditionNotMet = "Conflict",
   SourceConditionNotMet = "Conflict",
   SnapshotsPresent = "Conflict",
   PendingCopyOperation = "Conflict",
   LeaseIdMissing = "Conflict",
   LeaseNotPresentWithBlobOperation = "Conflict",
   LeaseIdMismatchWithBlobOperation = "Conflict",
   ContainerBeingDeleted = "Conflict",
   ContainerDisabled = "Conflict",
   BlobArchived = "Conflict",
   InvalidRange = "Invalid",
   InvalidHeaderValue = "Invalid",
   InvalidQueryParameterValue = "Invalid",
   InvalidBlockId = "Invalid",
   InvalidBlockList = "Invalid",
   InvalidBlobOrBlock = "Invalid",
   InvalidUri = "Invalid",
   InvalidResourceName = "Invalid",
   OutOfRangeInput = "Invalid",
   RequestBodyTooLarge = "Invalid",
   MissingRequiredHeader = "Invalid",
   UnsupportedHeader = "Invalid",
   ServerBusy = "Throttled",
   OperationTimedOut = "Timeout",
   InternalError = "Server",
}

-- the headers of the Shared Key string to sign, in order
local signedHeaders = {
   "content-encoding", "content-language", "content-length",
   "content-md5", "content-type", "date", "if-modified-since",
   "if-match", "if-none-match", "if-unmodified-since", "range",
}

-- -------------------------------------------------------------------
-- signatures and settings

--- Parse a connection string.
-- @string cs `Name=value;Name=value;...`
-- @treturn tab `{Name = value}`
function M.parseConnectionString(cs)
   local t = {}
   for part in cs:gmatch("[^;]+") do
      local k, v = part:match("^%s*([^=]-)%s*=(.*)$")
      if k and k ~= "" then t[k] = v end
   end
   return t
end

--- The Shared Key signature of a request.
-- @string account the account name
-- @string key the account key, Base64
-- @string method the HTTP method
-- @string path the encoded URI path as sent, e.g. `/c/a%20b`
-- @tab query `{name = value}`, values not encoded
-- @tab headers the request headers
-- @treturn string the value of the `Authorization` header
function M.sharedKey(account, key, method, path, query, headers)
   local lower = {}
   for k, v in pairs(headers) do
      if v ~= false then lower[k:lower()] = tostring(v) end
   end
   local lines = { method }
   for _, name in ipairs(signedHeaders) do
      local v = lower[name] or ""
      if name == "content-length" and v == "0" then v = "" end
      lines[#lines + 1] = v
   end
   local ms = {}
   for k in pairs(lower) do
      if k:sub(1, 5) == "x-ms-" then ms[#ms + 1] = k end
   end
   table.sort(ms)
   for _, k in ipairs(ms) do
      lines[#lines + 1] = k .. ":" .. lower[k]
   end
   local resource = { "/" .. account .. path }
   local names = {}
   for k in pairs(query or {}) do names[#names + 1] = k end
   table.sort(names, function(a, b) return a:lower() < b:lower() end)
   for _, k in ipairs(names) do
      resource[#resource + 1] = k:lower() .. ":" .. tostring(query[k])
   end
   lines[#lines + 1] = table.concat(resource, "\n")
   local sig = crypto.base64(crypto.hmac(crypto.unbase64(key),
                                         table.concat(lines, "\n")))
   return "SharedKey " .. account .. ":" .. sig
end

--- A service SAS for one blob.
-- @string account the account name
-- @string key the account key, Base64
-- @string container
-- @string blob the blob name, not encoded
-- @string perm permissions, e.g. `"r"` or `"cw"`
-- @string expiry ISO 8601 time, e.g. `2025-12-05T12:00:00Z`
-- @string[opt] version the signed version; default `M.version`
-- @string[opt] protocol the signed protocol, e.g. `"https"`; without
-- it, the SAS allows HTTP and HTTPS
-- @treturn string the query string, without `?`
function M.blobSas(account, key, container, blob, perm, expiry, version,
                   protocol)
   version = version or M.version
   local resource = "/blob/" .. account .. "/" .. container .. "/" .. blob
   local toSign = table.concat({
         perm, "", expiry, resource, "", "", protocol or "", version, "b",
         "", "", "", "", "", "", "" }, "\n")
   local sig = crypto.base64(crypto.hmac(crypto.unbase64(key), toSign))
   return util.queryString({ sp = perm, se = expiry, sv = version,
                             sr = "b", spr = protocol, sig = sig })
end

-- the settings from the environment
local function fromEnvironment()
   local cs = util.var("AZURE_STORAGE_CONNECTION_STRING")
   if cs then return { connectionString = cs } end
   local cfg = {
      tenantId = util.var("AZURE_TENANT_ID"),
      clientId = util.var("AZURE_CLIENT_ID"),
      clientSecret = util.var("AZURE_CLIENT_SECRET"),
      accountName = util.var("AZURE_STORAGE_ACCOUNT"),
   }
   if cfg.tenantId and cfg.clientId and cfg.clientSecret
      and cfg.accountName then
      return cfg
   end
   return errors.fail("azure: no credentials; set"
                         .. " AZURE_STORAGE_CONNECTION_STRING, or"
                         .. " AZURE_TENANT_ID, AZURE_CLIENT_ID,"
                         .. " AZURE_CLIENT_SECRET and"
                         .. " AZURE_STORAGE_ACCOUNT",
                      { provider = "azure", kind = "Auth",
                        code = "NoCredentials" })
end

-- the fields of cfg
local knownFields = {
   connectionString = true, accountName = true, accountKey = true,
   sasToken = true, tenantId = true, clientId = true,
   clientSecret = true, endpoint = true, authority = true,
}

local function checkString(cfg, name)
   local v = cfg[name]
   if v ~= nil and (type(v) ~= "string" or v == "") then
      error("azure: cfg." .. name .. " must be a non-empty string", 3)
   end
   return v
end

-- -------------------------------------------------------------------
-- backend

local Backend = {}
Backend.__index = Backend

--- Make a backend object.
-- @tab[opt] cfg the settings, see the module description; without it,
-- the environment
-- @tab[opt] opts `proxy`, `caInfo`, `timeout` and `retries` for `core.http`
-- @treturn ?tab the backend object; without `cfg` and without
-- credentials in the environment `nil, msg, info` with kind `Auth`
-- and code `NoCredentials`
function M.new(cfg, opts)
   if cfg ~= nil and type(cfg) ~= "table" then
      error("azure: cfg must be a table", 2)
   end
   if cfg == nil then
      local msg, info
      cfg, msg, info = fromEnvironment()
      if not cfg then return nil, msg, info end
   end
   opts = opts or {}
   for k in pairs(cfg) do
      if not knownFields[k] then
         error("azure: unknown field cfg." .. tostring(k), 2)
      end
   end
   for f in pairs(knownFields) do checkString(cfg, f) end

   local b = setmetatable({}, Backend)
   b.provider = "azure"
   b.limits = util.copy(M.limits)
   b.masker = errors.newMasker()
   b.http = http.new({ provider = "azure", proxy = opts.proxy,
                       caInfo = opts.caInfo, timeout = opts.timeout,
                       retries = opts.retries })

   local account, endpoint = cfg.accountName, cfg.endpoint
   if cfg.connectionString then
      local cs = M.parseConnectionString(cfg.connectionString)
      account = cs.AccountName or account
      endpoint = cs.BlobEndpoint or endpoint
      b.key = cs.AccountKey
      b.sas = cs.SharedAccessSignature
      if not endpoint and account then
         endpoint = (cs.DefaultEndpointsProtocol or "https") .. "://"
            .. account .. ".blob."
            .. (cs.EndpointSuffix or "core.windows.net")
      end
      if not (b.key or b.sas) then
         error("azure: connection string without AccountKey or"
                  .. " SharedAccessSignature", 2)
      end
   elseif cfg.accountKey then
      b.key = cfg.accountKey
   elseif cfg.sasToken then
      b.sas = cfg.sasToken
   elseif cfg.tenantId or cfg.clientId or cfg.clientSecret then
      if not (cfg.tenantId and cfg.clientId and cfg.clientSecret) then
         error("azure: a service principal needs tenantId, clientId and"
                  .. " clientSecret", 2)
      end
      b.sp = { tenant = cfg.tenantId, client = cfg.clientId,
               secret = cfg.clientSecret,
               authority = (cfg.authority
                               or "https://login.microsoftonline.com")
                  :gsub("/+$", "") }
   else
      error("azure: cfg needs connectionString, accountKey, sasToken or"
               .. " a service principal", 2)
   end
   if b.sas then b.sas = b.sas:gsub("^%?", "") end
   if b.key then
      -- blanks around the key, e.g. from a "set" line of a batch file,
      -- are dropped; spelled out, since %s depends on the locale
      b.key = b.key:match("^[ \t\r\n]*(.-)[ \t\r\n]*$")
      -- strict: OpenSSL alone stops quietly at a bad tail ("abcd!")
      local raw = #b.key % 4 == 0
         and b.key:match("^[A-Za-z0-9+/]+=?=?$")
         and crypto.unbase64(b.key)
      if not raw or raw == "" then
         error("azure: the account key is not Base64", 2)
      end
   end

   if not endpoint then
      if not account then error("azure: cfg needs accountName", 2) end
      endpoint = "https://" .. account .. ".blob.core.windows.net"
   end
   local scheme, host, base = endpoint:match("^(%a+)://([^/]+)(.-)/*$")
   scheme = scheme and scheme:lower()
   -- http only for emulators such as Azurite: credentials and tokens
   -- then travel in clear text
   if scheme ~= "http" and scheme ~= "https" then
      error("azure: bad endpoint '" .. endpoint
               .. "'; it must start with http:// or https://", 2)
   end
   b.root = scheme .. "://" .. host
   b.base = base
   -- without a name, the account is the first part of the path (path
   -- style, as with Azurite) or of the host
   b.account = account or base:match("^/([^/]+)") or host:match("^[^.]+")

   b.masker:add(b.key)
   b.masker:add(b.sas)
   if b.sas then b.masker:add(b.sas:match("sig=([^&]+)")) end
   if b.sp then b.masker:add(b.sp.secret) end
   return b
end

-- a failure with the info fields of this backend
function Backend:fail(msg, t)
   t.provider = "azure"
   return errors.fail(self.masker:mask(msg), t)
end

-- a failure from a response with an error status
function Backend:failure(status, headers, body)
   local code, msg = xml.errorOf(body)
   code = code or headers["x-ms-error-code"]
   msg = msg and msg:match("^[^\r\n]*") or ("HTTP " .. status)
   local kind = code and kindOfCode[code] or errors.kindOfStatus(status)
   return self:fail((code and (code .. ": ") or "") .. msg, {
                       kind = kind, code = code, status = status,
                       requestId = headers["x-ms-request-id"] })
end

-- the encoded path and the full URL of a container or blob
function Backend:url(container, key, query)
   local path = self.base .. "/" .. util.uriEncode(container)
   if key then path = path .. "/" .. util.uriEncode(key, true) end
   local qs = util.queryString(query)
   if self.sas then
      qs = qs ~= "" and (qs .. "&" .. self.sas) or self.sas
   end
   return self.root .. path .. (qs ~= "" and ("?" .. qs) or ""), path
end

-- a JSON field of a token response, with lua-cjson when it is there
local okJson, cjson = pcall(require, "cjson.safe")
if not okJson then cjson = nil end

local function jsonFields(s)
   if cjson then
      local t = cjson.decode(s)
      if type(t) == "table" then return t end
   end
   local t = {}
   for k, v in s:gmatch('"([%w_]+)"%s*:%s*"([^"]*)"') do t[k] = v end
   for k, v in s:gmatch('"([%w_]+)"%s*:%s*(%d+)') do t[k] = v end
   return t
end

-- the Azure AD token of the service principal, renewed when needed
function Backend:bearer()
   local sp = self.sp
   if sp.token and os.time() < sp.expires - TOKEN_MARGIN then
      return sp.token
   end
   local body = util.queryString({
         grant_type = "client_credentials",
         client_id = sp.client,
         client_secret = sp.secret,
         scope = "https://storage.azure.com/.default",
   })
   local status, headers, resp = self.http:request({
         method = "POST",
         url = sp.authority .. "/" .. util.uriEncode(sp.tenant)
            .. "/oauth2/v2.0/token",
         headers = {
            ["Content-Type"] = "application/x-www-form-urlencoded" },
         body = body,
         idempotent = true,
   })
   if not status then
      return self:fail("token request: " .. headers, resp)
   end
   local t = jsonFields(resp or "")
   if status == 200 and type(t.access_token) ~= "string" then
      -- e.g. the HTML page of a wrong authority or of a proxy; trying
      -- again gives the same page
      return self:fail("token request: no access_token in the response"
                          .. " (Content-Type: "
                          .. tostring(headers["content-type"] or "none")
                          .. "); check authority and proxy", {
                          kind = "Server", code = "BadResponse",
                          status = status, retryable = false,
                          requestId = headers["x-ms-request-id"] })
   end
   if status ~= 200 then
      local kind = errors.kindOfStatus(status)
      if status == 400 or status == 401 then kind = "Auth" end
      return self:fail("token request: HTTP " .. status .. " "
                          .. tostring(t.error_description or t.error
                                         or ""), {
                          kind = kind, status = status,
                          code = type(t.error) == "string" and t.error
                             or nil,
                          requestId = headers["x-ms-request-id"] })
   end
   sp.token = t.access_token
   sp.expires = os.time() + (tonumber(t.expires_in) or 3600)
   self.masker:add(sp.token)
   return sp.token
end

-- Send a request to a container or blob. `r` has `method`,
-- `container`, `key`, `query`, `headers`, `body`, `source`, `sink`,
-- `progress` and `idempotent`. Returns the status and headers of a
-- 2xx response and the body, or a failure.
function Backend:call(r)
   local url, path = self:url(r.container, r.key, r.query)
   local headers = {
      ["x-ms-date"] = util.httpDate(),
      ["x-ms-version"] = M.version,
   }
   for k, v in pairs(r.headers or {}) do headers[k] = v end
   local size = r.body and #r.body or r.source and r.source.size
   if size and size > 0 then headers["Content-Length"] = tostring(size) end
   if self.sp then
      local token, msg, info = self:bearer()
      if not token then return nil, msg, info end
      headers["Authorization"] = "Bearer " .. token
   elseif self.key and not self.sas then
      headers["Authorization"] = M.sharedKey(self.account, self.key,
                                             r.method, path, r.query,
                                             headers)
   end
   local idempotent = r.idempotent
   if idempotent == nil then
      idempotent = r.method == "GET" or r.method == "HEAD"
         or r.method == "DELETE" or r.body ~= nil
         or (r.source ~= nil and type(r.source.rewind) == "function")
   end
   local status, h, body = self.http:request({
         method = r.method, url = url, headers = headers, body = r.body,
         source = r.source, sink = r.sink, progress = r.progress,
         onHeaders = r.onHeaders, idempotent = idempotent,
   })
   if not status then
      body.provider = "azure"
      return nil, self.masker:mask(h), body
   end
   if status < 200 or status >= 300 then
      return self:failure(status, h, body)
   end
   return status, h, body
end

local function unquote(etag)
   if not etag then return nil end
   return (etag:gsub('^W/', ''):gsub('^"(.*)"$', "%1"))
end

local function checkName(container, key)
   if type(container) ~= "string" or container == "" then
      error("azure: container must be a non-empty string", 3)
   end
   if key ~= nil and (type(key) ~= "string" or key == "") then
      error("azure: key must be a non-empty string", 3)
   end
end

-- the headers of content type and metadata
local function putHeaders(o, prefix, headers)
   headers = headers or {}
   headers[prefix] = o.contentType or "application/octet-stream"
   for k, v in pairs(o.metadata or {}) do
      headers["x-ms-meta-" .. tostring(k):lower()] = tostring(v)
   end
   return headers
end

--- The backend object, made by `new`.
--
-- It has the methods of the backend interface
-- (`doc/ldoc/manual/07-design.md`) and the table `limits`. Each
-- method returns its result, or `nil, errmsg, info` on a failure of
-- the service; wrong arguments raise an error.
-- @type Backend

--- Attributes of a blob.
-- @string container
-- @string key the blob name
-- @treturn ?tab `{size, modification, etag, contentType, metadata}`,
-- plus `directory = true` for a real folder of a hierarchical namespace
-- @treturn ?string message
-- @treturn ?tab info
function Backend:head(container, key)
   checkName(container, key)
   local status, h, info = self:call({ method = "HEAD",
                                       container = container, key = key })
   if not status then return nil, h, info end
   local metadata = {}
   for k, v in pairs(h) do
      local name = k:match("^x%-ms%-meta%-(.+)$")
      if name then metadata[name] = v end
   end
   local folder = metadata.hdi_isfolder
   return {
      size = tonumber(h["content-length"]),
      modification = util.parseHttpDate(h["last-modified"]),
      etag = unquote(h["etag"]),
      contentType = h["content-type"],
      metadata = metadata,
      directory = folder ~= nil and folder:lower() == "true" or nil,
   }
end

--- Read a blob or a part of it.
-- A range must come back as asked (206 from its first byte), or as
-- the whole object (200) for `{0}`; else the read fails with kind
-- `Server` and code `BadResponse` before any byte reaches the sink.
-- @string container
-- @string key the blob name
-- @tab[opt] o `sink`, `range = {first, last}` (bytes from 0, `last`
-- included and optional), `progress`; `ifVersion`, a `version` from
-- `onMeta`: the blob only if it is still that one, else kind
-- `Conflict` with status 412 (sent as `If-Match`); `onMeta`,
-- `function(meta)` called before the first byte with `{version,
-- size, first}` (see `util.getMeta`), whose `nil, msg, info` stops the
-- transfer
-- @treturn ?string|bool the content without `sink`, else `true`
-- @treturn ?string message
-- @treturn ?tab info
function Backend:get(container, key, o)
   checkName(container, key)
   o = o or {}
   local headers = {}
   local first, last
   if o.range then
      first, last = o.range[1], o.range[2]
      if math.type(first) ~= "integer" or first < 0
         or (last ~= nil and (math.type(last) ~= "integer"
                              or last < first)) then
         error("azure: bad range", 2)
      end
      headers["x-ms-range"] = "bytes=" .. first .. "-" .. (last or "")
   end
   if o.ifVersion ~= nil then
      if type(o.ifVersion) ~= "string" or o.ifVersion == "" then
         error("azure: ifVersion must be a non-empty string", 2)
      end
      headers["If-Match"] = '"' .. o.ifVersion .. '"'
   end
   if o.onMeta ~= nil and type(o.onMeta) ~= "function" then
      error("azure: onMeta must be a function", 2)
   end
   local function onHeaders(st, h)
      local meta = util.getMeta(st, h)
      -- the whole object is what bytes=0- asks for (RFC 9110 lets a
      -- server ignore Range)
      local whole = st == 200 and first == 0 and last == nil
      if first and not whole and (st ~= 206 or meta.first ~= first) then
         local got = st == 206 and ("bytes from " .. tostring(meta.first))
            or ("status " .. st)
         return self:fail("azure: asked for bytes from " .. first
                             .. ", got " .. got,
                          { kind = "Server", code = "BadResponse",
                            status = st, retryable = false,
                            requestId = h["x-ms-request-id"] })
      end
      if o.onMeta then return o.onMeta(meta) end
      return true
   end
   local status, h, body = self:call({
         method = "GET", container = container, key = key,
         headers = headers, sink = o.sink, progress = o.progress,
         onHeaders = onHeaders })
   if not status then return nil, h, body end
   if o.sink then return true end
   return body or ""
end

--- Write a blob in one request.
-- @string container
-- @string key the blob name
-- @param src a string or a source
-- @tab[opt] o `contentType` (default `application/octet-stream`),
-- `metadata` (`{name = value}`, sent as `x-ms-meta-*`), `progress`
-- @treturn ?tab `{etag}`
-- @treturn ?string message
-- @treturn ?tab info
function Backend:put(container, key, src, o)
   checkName(container, key)
   o = o or {}
   local r = { method = "PUT", container = container, key = key,
               headers = putHeaders(o, "Content-Type",
                                    { ["x-ms-blob-type"] = "BlockBlob" }),
               progress = o.progress }
   if type(src) == "string" then
      r.body = src
   elseif type(src) == "table" then
      r.source = src
   else
      error("azure: put needs a string or a source", 2)
   end
   local status, h, info = self:call(r)
   if not status then return nil, h, info end
   return { etag = unquote(h["etag"]) }
end

--- Delete a blob with its snapshots.
-- @string container
-- @string key the blob name
-- @treturn ?bool `true`, also when the blob was missing (but not when
-- the container is)
-- @treturn ?string message
-- @treturn ?tab info
function Backend:delete(container, key)
   checkName(container, key)
   local status, msg, info = self:call({
         method = "DELETE", container = container, key = key,
         headers = { ["x-ms-delete-snapshots"] = "include" } })
   if not status and not (info.kind == "NotFound"
                          and info.code ~= "ContainerNotFound") then
      return nil, msg, info
   end
   return true
end

-- One page of a listing, real folders included: `{items, prefixes,
-- next}` where a folder item has `folder = true`.
function Backend:listPage(container, prefix, o)
   local query = { restype = "container", comp = "list",
                   include = "metadata" }
   if prefix and prefix ~= "" then query.prefix = prefix end
   if o.delimiter then query.delimiter = o.delimiter end
   if o.maxKeys then query.maxresults = tostring(o.maxKeys) end
   if o.token then query.marker = o.token end
   local status, h, body = self:call({ method = "GET",
                                       container = container,
                                       query = query })
   if not status then return nil, h, body end
   local doc = xml.parse(body or "")
   local res = doc and xml.find(doc, "EnumerationResults")
   if not res then
      return self:fail("list: unexpected response", {
                          kind = "Server", code = "BadResponse",
                          status = status,
                          requestId = h["x-ms-request-id"] })
   end
   local out = { items = {}, prefixes = {} }
   local blobs = xml.find(res, "Blobs")
   for _, n in ipairs(xml.all(blobs, "Blob")) do
      local folder = xml.text(n, "Metadata/hdi_isfolder")
      out.items[#out.items + 1] = {
         key = xml.text(n, "Name"),
         size = tonumber(xml.text(n, "Properties/Content-Length")) or 0,
         modification = util.parseHttpDate(
            xml.text(n, "Properties/Last-Modified")),
         etag = unquote(xml.text(n, "Properties/Etag")),
         folder = folder ~= nil and folder:lower() == "true" or nil,
      }
   end
   for _, n in ipairs(xml.all(blobs, "BlobPrefix")) do
      out.prefixes[#out.prefixes + 1] = xml.text(n, "Name")
   end
   local nextMarker = xml.text(res, "NextMarker")
   if nextMarker and nextMarker ~= "" then out.next = nextMarker end
   return out
end

--- List blobs.
-- Real folders of a hierarchical namespace (metadata `hdi_isfolder`)
-- are left out, so a page may be empty while `next` is set.
-- @string container
-- @string[opt] prefix
-- @tab[opt] o `delimiter`, `maxKeys` (Azure returns at most 5000),
-- `token` (the `next` of the page before)
-- @treturn ?tab `{items, prefixes, next}`; `items[i]` is `{key, size,
-- modification, etag}`, `prefixes[i]` a string, `next` the token of
-- the next page or `nil`
-- @treturn ?string message
-- @treturn ?tab info
function Backend:list(container, prefix, o)
   checkName(container)
   o = o or {}
   if o.maxKeys ~= nil and (math.type(o.maxKeys) ~= "integer"
                            or o.maxKeys < 1) then
      error("azure: maxKeys must be a positive integer", 2)
   end
   local page, msg, info = self:listPage(container, prefix, o)
   if not page then return nil, msg, info end
   local items = {}
   for _, item in ipairs(page.items) do
      if not item.folder then items[#items + 1] = item end
   end
   page.items = items
   return page
end

--- Delete everything below a prefix, real folders included.
-- Entries go in descending name order, so children go before their
-- parents. A real folder named by the prefix itself (without the
-- trailing `/`) goes last.
-- @string container
-- @string prefix ends in `/`, or `""` for the whole container
-- @treturn ?bool `true`
-- @treturn ?string message
-- @treturn ?tab info
function Backend:deleteTree(container, prefix)
   checkName(container)
   if type(prefix) ~= "string"
      or (prefix ~= "" and prefix:sub(-1) ~= "/") then
      error("azure: deleteTree needs a prefix ending in '/'", 2)
   end
   local entries, token = {}, nil
   repeat
      local page, msg, info = self:listPage(container, prefix,
                                            { token = token })
      if not page then return nil, msg, info end
      for _, item in ipairs(page.items) do
         entries[#entries + 1] = item
      end
      token = page.next
   until not token
   table.sort(entries, function(x, y) return x.key > y.key end)
   for _, item in ipairs(entries) do
      local ok, msg, info
      if item.folder then
         ok, msg, info = self:deleteFolder(container, item.key)
      else
         ok, msg, info = self:delete(container, item.key)
      end
      if not ok then return nil, msg, info end
   end
   if prefix ~= "" then
      local name = prefix:sub(1, -2)
      local st = self:head(container, name)
      if st and st.directory then
         local ok, msg, info = self:deleteFolder(container, name)
         if not ok then return nil, msg, info end
      end
   end
   return true
end

-- delete an empty real folder; a missing one is fine
function Backend:deleteFolder(container, key)
   local status, msg, info = self:call({
         method = "DELETE", container = container, key = key })
   if status or info.kind == "NotFound" then return true end
   return nil, msg, info
end

--- Copy a blob within the account, on the server.
-- Waits while the copy is pending.
-- @string sb source container
-- @string sk source blob
-- @string db target container
-- @string dk target blob
-- @treturn ?bool `true`; a copy still pending after an hour fails with
-- kind `Timeout` and code `CopyPending`
-- @treturn ?string message
-- @treturn ?tab info
function Backend:copy(sb, sk, db, dk)
   checkName(sb, sk)
   checkName(db, dk)
   local source = self:url(sb, sk)
   local status, h, info = self:call({
         method = "PUT", container = db, key = dk,
         headers = { ["x-ms-copy-source"] = source }, idempotent = true })
   if not status then return nil, h, info end
   local state = h["x-ms-copy-status"]
   local wait, waited = 0.2, 0
   while state == "pending" do
      if waited >= COPY_LIMIT then
         return self:fail("copy still pending", {
                             kind = "Timeout", code = "CopyPending" })
      end
      util.sleep(wait)
      waited = waited + wait
      wait = math.min(wait * 2, 5)
      status, h, info = self:call({ method = "HEAD", container = db,
                                    key = dk })
      if not status then return nil, h, info end
      state = h["x-ms-copy-status"]
   end
   if state and state ~= "success" then
      -- CopyFailed or CopyAborted
      local code = "Copy" .. state:sub(1, 1):upper() .. state:sub(2)
      return self:fail("copy " .. state .. ": "
                          .. tostring(h["x-ms-copy-status-description"]),
                       { kind = "Server", code = code,
                         requestId = h["x-ms-request-id"],
                         retryable = false })
   end
   return true
end

--- Start a multipart upload; no request is sent.
-- @string container
-- @string key the blob name
-- @tab[opt] o `contentType`, `metadata`
-- @treturn tab the upload handle; it never fails
function Backend:mpCreate(container, key, o) -- luacheck: ignore self
   checkName(container, key)
   o = o or {}
   return { container = container, key = key, parts = {},
            id = crypto.hex(crypto.random(4)),
            headers = putHeaders(o, "x-ms-blob-content-type") }
end

-- block ids have the same length within a blob
local function blockId(h, n)
   return crypto.base64(h.id .. string.format("%06d", n))
end

--- Upload one block.
-- @tab h the handle of `mpCreate`
-- @int n the part number, from 1
-- @param src the data: a string or a source of fixed size
-- @func[opt] progress `function(done, total)`; `false` aborts
-- @treturn ?bool `true`
-- @treturn ?string message
-- @treturn ?tab info
function Backend:mpPart(h, n, src, progress)
   if type(h) ~= "table" or not h.parts then
      error("azure: mpPart needs an upload handle", 2)
   end
   if math.type(n) ~= "integer" or n < 1 or n > M.limits.maxParts then
      error("azure: bad part number " .. tostring(n), 2)
   end
   local r = { method = "PUT", container = h.container, key = h.key,
               query = { comp = "block", blockid = blockId(h, n) },
               progress = progress }
   if type(src) == "string" then
      r.body = src
   elseif type(src) == "table" then
      r.source = src
   else
      error("azure: mpPart needs a string or a source", 2)
   end
   local status, msg, info = self:call(r)
   if not status then return nil, msg, info end
   h.parts[n] = true
   h.sent = true
   return true
end

-- the block list document of the parts, in order
local function blockList(h)
   local numbers = {}
   for n in pairs(h.parts) do numbers[#numbers + 1] = n end
   table.sort(numbers)
   local kids = {}
   for _, n in ipairs(numbers) do
      kids[#kids + 1] = xml.node("Latest", blockId(h, n))
   end
   return xml.write(xml.node("BlockList", kids), true)
end

--- Commit the blocks as the blob.
-- @tab h the handle of `mpCreate`
-- @treturn ?tab `{etag}`
-- @treturn ?string message
-- @treturn ?tab info
function Backend:mpComplete(h)
   if type(h) ~= "table" or not h.parts then
      error("azure: mpComplete needs an upload handle", 2)
   end
   local headers = { ["Content-Type"] = "application/xml" }
   for k, v in pairs(h.headers) do headers[k] = v end
   local status, rh, info = self:call({
         method = "PUT", container = h.container, key = h.key,
         query = { comp = "blocklist" }, headers = headers,
         body = blockList(h) })
   if not status then return nil, rh, info end
   h.parts = {}
   h.done = true
   return { etag = unquote(rh["etag"]) }
end

-- Delete the empty blob that an abort committed, only while it still
-- has the ETag of that commit. As Backend:delete, but conditional: a
-- 412 means someone else wrote the blob since, and it stays. With the
-- condition, a repeat is safe. On a failure, the ETag stays in the
-- handle, so that the next abort tries again.
function Backend:deleteEmpty(h)
   local status, msg, info = self:call({
         method = "DELETE", container = h.container, key = h.key,
         headers = { ["If-Match"] = h.emptyEtag,
                     ["x-ms-delete-snapshots"] = "include" },
         idempotent = true })
   if not status
      and not (info.kind == "NotFound"
               and info.code ~= "ContainerNotFound")
      and info.code ~= "ConditionNotMet" then
      return nil, msg, info
   end
   h.emptyEtag = nil
   h.sent = false
   return true
end

--- Drop a multipart upload.
-- Azure cannot delete single uncommitted blocks. When no blob exists
-- under the key, an empty block list is committed and the blob deleted,
-- which discards the blocks. The delete carries `If-Match` with the
-- ETag of that commit, so a blob that another writer put there in the
-- meantime stays; without an ETag the empty blob stays and the abort
-- fails with code `BadResponse`. When that delete fails, a later
-- abort with the same handle repeats it. The commit marks the empty
-- blob with the metadata `lcloudabort`; when its answer is lost, that
-- mark shows whether the blob is ours. An existing blob stays
-- untouched; Azure discards its uncommitted blocks after a week.
-- @tab h the handle of `mpCreate`
-- @treturn ?bool `true`
-- @treturn ?string message
-- @treturn ?tab info
function Backend:mpAbort(h)
   if type(h) ~= "table" or not h.parts then
      error("azure: mpAbort needs an upload handle", 2)
   end
   h.parts = {}
   -- the empty blob of a failed abort is still there; a second abort
   -- must not take it for a blob of someone else and report success
   if h.abortFailure then
      return nil, h.abortFailure[1], util.copy(h.abortFailure[2])
   end
   -- the delete of the empty blob failed before: try it again instead
   -- of taking that blob for one of someone else
   if h.emptyEtag then return self:deleteEmpty(h) end
   if h.done or not h.sent then return true end
   local st, msg, info = self:head(h.container, h.key)
   if st then return true end
   if info.kind ~= "NotFound" then return nil, msg, info end
   local status, rh
   status, rh, info = self:call({
         method = "PUT", container = h.container, key = h.key,
         query = { comp = "blocklist" },
         headers = { ["Content-Type"] = "application/xml",
                     ["If-None-Match"] = "*",
                     -- marks the empty blob as ours, see below
                     ["x-ms-meta-lcloudabort"] = h.id },
         body = blockList(h) })
   if not status then
      -- the commit may have worked although its answer was lost: then
      -- a repeat of it gets 409, or the failure is that of the
      -- connection; our mark tells our empty blob from another one
      local mine = self:head(h.container, h.key)
      if mine and mine.metadata.lcloudabort == h.id and mine.etag then
         h.emptyEtag = '"' .. mine.etag .. '"'
         return self:deleteEmpty(h)
      end
      if info.kind ~= "Conflict" then return nil, rh, info end
   end
   if status then
      -- only our own empty blob: without its ETag nothing is deleted,
      -- since a delete without a condition could hit another writer
      local etag = rh["etag"]
      if not etag or etag == "" then
         local _, fmsg, finfo = self:fail(
            "abort: the commit of the empty block list returned no"
               .. " ETag; the empty blob '" .. h.key .. "' stays", {
               kind = "Server", code = "BadResponse", status = status,
               requestId = rh["x-ms-request-id"], retryable = false })
         h.abortFailure = { fmsg, finfo }
         return nil, fmsg, util.copy(finfo)
      end
      h.emptyEtag = etag
      return self:deleteEmpty(h)
   end
   h.sent = false
   return true
end

--- A URL that allows one method on a blob without credentials.
-- Only with an account key: a service SAS for this blob and method.
-- With a SAS token or an Azure AD token, `NotSupported`; handing out
-- the SAS token itself would grant all its rights for its whole
-- lifetime. Azure sets no maximum for `expires`.
-- For `PUT`, the client must send `x-ms-blob-type: BlockBlob`.
-- @string container
-- @string key the blob name
-- @tab[opt] o `expires` (seconds, default 3600), `method` (`"GET"` or
-- `"PUT"`)
-- @treturn ?string the URL; no request is sent
-- @treturn ?string message
-- @treturn ?tab info with kind `NotSupported`
function Backend:presign(container, key, o)
   checkName(container, key)
   o = o or {}
   local method = o.method or "GET"
   if method ~= "GET" and method ~= "PUT" then
      error("azure: presign method must be GET or PUT", 2)
   end
   local expires = o.expires or 3600
   if type(expires) ~= "number" or expires <= 0 then
      error("azure: presign expires must be a positive number", 2)
   end
   if not self.key then
      return self:fail("presign needs an account key", {
                          kind = "NotSupported" })
   end
   -- with a SAS token next to the key (a connection string may hold
   -- both), requests carry that token, and a URL for others would hand
   -- it out; refused as with a SAS token alone
   if self.sas then
      return self:fail("presign is not supported when the credentials"
                          .. " include a SAS token", {
                          kind = "NotSupported" })
   end
   -- over an https endpoint, the URL works only over https
   local protocol = self.root:match("^https:") and "https" or nil
   local sas = M.blobSas(self.account, self.key, container, key,
                         method == "GET" and "r" or "cw",
                         util.isoDate(os.time() + math.floor(expires)),
                         nil, protocol)
   return (self:url(container, key)) .. "?" .. sas
end

return M
