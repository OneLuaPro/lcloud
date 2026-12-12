--- A fake Azure Blob Storage in memory for the offline tests of the
-- Azure backend.
--
-- It stands in for `lcloud.core.http` as `spec.support.fakeS3` does:
-- `fake.http` is a module with `new(opts)`, whose clients send every
-- request to the fake instead of the network. The fake checks every
-- Shared Key signature with its own reference signer, every service
-- SAS (signature, expiry, protocol, permissions) and every bearer
-- token, which it issues itself at the token endpoint of a service
-- principal (`POST /<tenant>/oauth2/v2.0/token` on
-- `login.microsoftonline.com`). A backend that signs wrongly fails
-- here.
--
-- It knows the requests the backend needs: Put Blob, Get Blob (also
-- with `x-ms-range`), Get Blob Properties, Delete Blob (also with
-- `If-Match`), List Blobs (with metadata, delimiter and pages), Copy
-- Blob, Put Block and Put Block List (`Latest` only, also with
-- `If-None-Match: *`). It decodes URLs and builds its SAS itself, not
-- with `lcloud.core.util`; in a query, `+` is a blank.
-- The blob endpoint is `https://<account>.blob.core.windows.net` or,
-- in path style as with emulators, any other host with the account
-- as the first part of the path. Every answer carries `Date`,
-- `x-ms-request-id` and `x-ms-version`; errors also carry
-- `x-ms-error-code` and, except for `HEAD`, an XML error document.
-- `fake.skew` moves the clock of the fake.
--
-- With `hns = true`, the account has a hierarchical namespace: writing
-- `a/b/c` makes the real folders `a` and `a/b` (empty blobs with the
-- metadata `hdi_isfolder=true`), listings show them as blobs, and a
-- folder with entries below it cannot be deleted
-- (`409 DirectoryIsNotEmpty`).
--
--     local fake = fakeAzure.new{account = "acc", key = KEY,
--                                containers = {"cont"}}
--     fake.requests       -- every request, in order
--     fake:inject(fn)     -- fn(req, r) answers the next request instead
--     fake:cut(n, fn)     -- the next body breaks after n bytes
--     fake:handle(req)    -- send a request (e.g. a presigned URL)
--
-- @module spec.support.fakeAzure

local crypto = require("lcloud.core.crypto")
local errors = require("lcloud.core.errors")
local util = require("lcloud.core.util")
local xml = require("lcloud.core.xml")

local M = {}

--- The REST version the fake answers with.
M.VERSION = "2021-12-02"

--- The host of the token endpoint.
M.LOGIN = "login.microsoftonline.com"

--- The scope a token request must name.
M.SCOPE = "https://storage.azure.com/.default"

----------------------------------------------------------------------
-- URLs

-- The fake codes URLs itself, not with lcloud.core.util, so that a
-- fault that encoding and decoding share cannot hide here.

-- decode %XX of a path
local function decode(s)
   return (s:gsub("%%(%x%x)", function(h)
                     return string.char(tonumber(h, 16))
   end))
end

-- decode a value of a query or a form, where "+" is a blank
local function decodeForm(s)
   return decode(s:gsub("%+", " "))
end

-- encode everything but the unreserved characters
local function encode(s)
   return (tostring(s):gsub("[^A-Za-z0-9%-%._~]", function(c)
                               return string.format("%%%02X", c:byte())
   end))
end

local function parseQuery(qs)
   local q = {}
   for part in (qs or ""):gmatch("[^&]+") do
      local k, v = part:match("^([^=]*)=?(.*)$")
      q[decodeForm(k)] = decodeForm(v)
   end
   return q
end

--- Split a URL.
-- @string url
-- @treturn string scheme
-- @treturn string host, with the port
-- @treturn string path, encoded as sent
-- @treturn tab the query, decoded (`+` is a blank)
-- @treturn string the query string as sent
function M.splitUrl(url)
   local scheme, host, path, qs =
      url:match("^(%a+)://([^/?]+)([^?]*)%??(.*)$")
   if not scheme then return nil end
   return scheme, host, path, parseQuery(qs), qs
end

----------------------------------------------------------------------
-- reference signatures, independent of the backend

local STS_HEADERS = {
   "content-encoding", "content-language", "content-length", "content-md5",
   "content-type", "date", "if-modified-since", "if-match",
   "if-none-match", "if-unmodified-since", "range",
}

--- The Shared Key signature of a request.
-- @string account
-- @string key the account key, Base64
-- @string method
-- @string url the URL as sent
-- @tab headers the request headers
-- @int[opt] size the length of the body when no `Content-Length`
-- header was given (curl sends it then)
-- @treturn string the signature, Base64
function M.sharedKey(account, key, method, url, headers, size)
   local _, _, path, query = M.splitUrl(url)
   local lower = {}
   for k, v in pairs(headers) do
      if v ~= false then lower[k:lower()] = tostring(v) end
   end
   if not lower["content-length"] and size then
      lower["content-length"] = tostring(size)
   end
   local lines = { method }
   for _, name in ipairs(STS_HEADERS) do
      local v = lower[name] or ""
      if name == "content-length" and v == "0" then v = "" end
      lines[#lines + 1] = v
   end
   local ms = {}
   for k in pairs(lower) do
      if k:sub(1, 5) == "x-ms-" then ms[#ms + 1] = k end
   end
   table.sort(ms)
   local canon = {}
   for _, k in ipairs(ms) do
      canon[#canon + 1] = k .. ":" .. lower[k] .. "\n"
   end
   local resource = "/" .. account .. path
   local qk = {}
   for k in pairs(query) do qk[#qk + 1] = k:lower() end
   table.sort(qk)
   local lq = {}
   for k, v in pairs(query) do lq[k:lower()] = v end
   for _, k in ipairs(qk) do
      resource = resource .. "\n" .. k .. ":" .. lq[k]
   end
   local toSign = table.concat(lines, "\n") .. "\n" .. table.concat(canon)
      .. resource
   return crypto.base64(crypto.hmac(crypto.unbase64(key), toSign))
end

--- The signature of a service SAS (versions 2020-12-06 and later).
-- @string key the account key, Base64
-- @tab q the decoded fields of the SAS (`sp`, `se`, `sr`, ...)
-- @string resource e.g. `/blob/acc/cont` or `/blob/acc/cont/a.txt`
-- @treturn string the signature, Base64
function M.serviceSasSig(key, q, resource)
   local toSign = table.concat({
         q.sp or "", q.st or "", q.se or "", resource, q.si or "",
         q.sip or "", q.spr or "", q.sv or "", q.sr or "", q.sst or "",
         q.ses or "", q.rscc or "", q.rscd or "", q.rsce or "",
         q.rscl or "", q.rsct or "" }, "\n")
   return crypto.base64(crypto.hmac(crypto.unbase64(key), toSign))
end

--- A service SAS for a container, as a query string.
-- @string account
-- @string key the account key, Base64
-- @string container
-- @string perm e.g. `"racwdl"`
-- @int seconds from now until it expires
-- @treturn string
function M.containerSas(account, key, container, perm, seconds)
   local q = { sp = perm, sv = M.VERSION, sr = "c",
               se = util.isoDate(os.time() + seconds) }
   q.sig = M.serviceSasSig(key, q,
                           "/blob/" .. account .. "/" .. container)
   local parts = {}
   for _, k in ipairs({ "se", "sig", "sp", "sr", "sv" }) do
      parts[#parts + 1] = k .. "=" .. encode(q[k])
   end
   return table.concat(parts, "&")
end

----------------------------------------------------------------------
-- the fake

local Fake = {}
Fake.__index = Fake

--- Make a fake service.
-- @tab cfg `account` (default `acc`), `key` (the account key, Base64),
-- `containers` (list of names), `tenantId`, `clientId` and
-- `clientSecret` (a service principal that may get tokens),
-- `tokenLifetime` (seconds, default 3599), `hns` (a hierarchical
-- namespace)
-- @return the fake
function M.new(cfg)
   local f = setmetatable({}, Fake)
   f.account = cfg.account or "acc"
   f.key = cfg.key
   f.tenantId = cfg.tenantId
   f.clientId = cfg.clientId
   f.clientSecret = cfg.clientSecret
   f.tokenLifetime = cfg.tokenLifetime or 3599
   f.hns = cfg.hns
   f.containers = {}
   for _, c in ipairs(cfg.containers or {}) do
      f.containers[c] = { blobs = {}, blocks = {} }
   end
   -- issued tokens and when they expire
   f.tokens = {}
   f.tokenRequests = 0
   f.requests = {}
   f.injected = {}
   f.clients = {}
   f.counter = 0
   f.etags = 0
   f.chunk = 16 * 1024
   -- seconds added to the clock of the fake, to test expiry
   f.skew = 0

   -- the stand-in for lcloud.core.http: real clients, whose single
   -- attempts go to handle
   f.http = require("spec.support.fakeclient")(f)
   return f
end

--- Answer the next request with `fn(req, r)` instead of the service.
-- `r` holds what the fake parsed (`container`, `key`, `query`,
-- `method`, `headers`). `fn` returns `status, headers, body`, or
-- `nil, msg, info`.
function Fake:inject(fn)
   self.injected[#self.injected + 1] = fn
end

--- The last request, or the last one with a method.
function Fake:last(method)
   for i = #self.requests, 1, -1 do
      local r = self.requests[i]
      if not method or r.method == method then return r end
   end
end

--- The number of uncommitted blocks of a blob.
function Fake:uncommitted(container, key)
   local c = self.containers[container]
   local pending = c and c.blocks[key]
   local n = 0
   for _ in pairs(pending and pending.ids or {}) do n = n + 1 end
   return n
end

-- the clock of the fake, moved by `skew` seconds
function Fake:now()
   return os.time() + (self.skew or 0)
end

function Fake:requestId()
   self.counter = self.counter + 1
   return string.format("fa4e0000-0000-0000-0000-%012d", self.counter)
end

function Fake:newEtag()
   self.etags = self.etags + 1
   return string.format('"0x8DE%012X"', self.etags)
end

-- an Azure error response
function Fake:error(status, code, msg, method)
   local id = self:requestId()
   local headers = { ["x-ms-request-id"] = id, ["x-ms-error-code"] = code,
                     ["x-ms-version"] = M.VERSION,
                     ["date"] = util.httpDate(self:now()),
                     ["content-type"] = "application/xml" }
   if method == "HEAD" then return status, headers, "" end
   return status, headers,
      '\239\187\191<?xml version="1.0" encoding="utf-8"?><Error><Code>'
      .. code .. "</Code><Message>" .. xml.escape(msg or code)
      .. "\nRequestId:" .. id .. "\nTime:"
      .. util.isoDate(self:now()) .. "</Message></Error>"
end

-- a 2xx response
function Fake:ok(status, headers, body)
   headers = headers or {}
   headers["x-ms-request-id"] = self:requestId()
   headers["x-ms-version"] = M.VERSION
   headers["date"] = headers["date"] or util.httpDate(self:now())
   return status, headers, body or ""
end

-- a JSON answer of the token endpoint
function Fake:json(status, t)
   local parts = {}
   for k, v in pairs(t) do
      parts[#parts + 1] = '"' .. k .. '":'
         .. (math.type(v) and tostring(v) or ('"' .. v .. '"'))
   end
   return status, { ["content-type"] = "application/json; charset=utf-8",
                    ["x-ms-request-id"] = self:requestId(),
                    ["date"] = util.httpDate(self:now()) },
      "{" .. table.concat(parts, ",") .. "}"
end

----------------------------------------------------------------------
-- authentication

local AUTH_FAILED = "Server failed to authenticate the request. Make"
   .. " sure the value of Authorization header is formed correctly"
   .. " including the signature."

local NOT_PERMITTED = "This request is not authorized to perform this"
   .. " operation using this permission."

-- the account, container and blob a request names
local function locate(host, path)
   local h = host:gsub(":%d+$", "")
   local account = h:match("^([^.]+)%.blob%.")
   local rest = path
   if not account then
      account, rest = path:match("^/([^/]+)(.*)$")
   end
   local container, key = (rest or ""):match("^/([^/]+)/?(.*)$")
   if key == "" then key = nil end
   return account, container and decode(container),
      key and decode(key)
end

-- check a token request and issue a token
function Fake:token(r)
   local tenant = r.path:match("^/([^/]+)/oauth2/v2%.0/token$")
   if r.method ~= "POST" or not tenant then
      return self:json(404, { error = "invalid_request",
                              error_description = "not a token request" })
   end
   if decode(tenant) ~= self.tenantId then
      return self:json(400, { error = "invalid_request",
                              error_description = "AADSTS90002: Tenant '"
                                 .. tenant .. "' not found." })
   end
   if (r.headers["content-type"] or ""):match("^[^;]*")
      ~= "application/x-www-form-urlencoded" then
      return self:json(400, { error = "invalid_request",
                              error_description = "AADSTS900144: The"
                                 .. " request body must contain the"
                                 .. " following parameter:"
                                 .. " 'grant_type'." })
   end
   local form = parseQuery(r.body)
   if form.grant_type ~= "client_credentials" then
      return self:json(400, { error = "unsupported_grant_type",
                              error_description = "AADSTS70003" })
   end
   if form.client_id ~= self.clientId then
      return self:json(400, { error = "unauthorized_client",
                              error_description = "AADSTS700016:"
                                 .. " Application with identifier '"
                                 .. tostring(form.client_id)
                                 .. "' was not found." })
   end
   if form.client_secret ~= self.clientSecret then
      return self:json(401, { error = "invalid_client",
                              error_description = "AADSTS7000215:"
                                 .. " Invalid client secret provided." })
   end
   if form.scope ~= M.SCOPE then
      return self:json(400, { error = "invalid_scope",
                              error_description = "AADSTS1002012: The"
                                 .. " provided value for scope "
                                 .. tostring(form.scope)
                                 .. " is not valid." })
   end
   self.tokenRequests = self.tokenRequests + 1
   local token = "fake-token-" .. crypto.hex(crypto.random(8))
   self.tokens[token] = self:now() + self.tokenLifetime
   return self:json(200, { token_type = "Bearer",
                           expires_in = self.tokenLifetime,
                           ext_expires_in = self.tokenLifetime,
                           access_token = token })
end

-- check a service SAS in the query; nil when fine, else the error
function Fake:checkSas(r, perm)
   local q = r.query
   if not self.key then
      return { 403, "AuthenticationFailed", "no account key" }
   end
   if not (q.sv and q.sr and q.sp and q.se) then
      return { 403, "AuthenticationFailed", "sv, sr, sp or se missing" }
   end
   local resource = "/blob/" .. self.account .. "/" .. (r.container or "")
   if q.sr == "b" then
      resource = resource .. "/" .. (r.key or "")
   elseif q.sr ~= "c" then
      return { 403, "AuthenticationFailed", "sr must be b or c" }
   end
   if M.serviceSasSig(self.key, q, resource) ~= q.sig then
      return { 403, "AuthenticationFailed", AUTH_FAILED
                  .. "\nSignature did not match." }
   end
   local expiry = util.parseIsoDate(q.se)
   if not expiry or self:now() > expiry then
      return { 403, "AuthenticationFailed", AUTH_FAILED
                  .. "\nSigned expiry time [" .. q.se .. "] must be"
                  .. " after the current time ["
                  .. util.isoDate(self:now()) .. "]" }
   end
   if q.spr and q.spr ~= "https,http" and q.spr ~= r.scheme then
      return { 403, "AuthorizationProtocolMismatch", "This request is"
                  .. " not authorized to perform this operation using"
                  .. " this protocol." }
   end
   if perm and not q.sp:find("[" .. perm .. "]") then
      return { 403, "AuthorizationPermissionMismatch", NOT_PERMITTED }
   end
end

-- check the Authorization header; nil when fine, else the error
function Fake:checkHeader(r)
   local auth = r.headers["authorization"]
   if not auth then
      return { 401, "NoAuthenticationInformation", "Server failed to"
                  .. " authenticate the request. Please refer to the"
                  .. " information in the www-authenticate header." }
   end
   local date = util.parseHttpDate(r.headers["x-ms-date"]
                                      or r.headers["date"])
   if not date then
      return { 403, "AuthenticationFailed", AUTH_FAILED
                  .. "\nx-ms-date is missing" }
   end
   if math.abs(date - self:now()) > 900 then
      return { 403, "AuthenticationFailed", AUTH_FAILED
                  .. "\nRequest date header too old" }
   end
   local version = r.headers["x-ms-version"]
   if not version then
      return { 400, "MissingRequiredHeader", "An HTTP header that's"
                  .. " mandatory for this request is not specified:"
                  .. " x-ms-version" }
   end
   local token = auth:match("^Bearer (.+)$")
   if token then
      if version < "2017-11-09" then
         return { 400, "InvalidHeaderValue", "bearer tokens need"
                     .. " x-ms-version 2017-11-09 or later" }
      end
      local expires = self.tokens[token]
      if not expires or self:now() >= expires then
         return { 401, "InvalidAuthenticationInfo", "Server failed to"
                     .. " authenticate the request. Please refer to the"
                     .. " information in the www-authenticate header."
                     .. "\nLifetime validation failed. The token is"
                     .. " expired." }
      end
      r.auth = "bearer"
      return nil
   end
   local account, sig = auth:match("^SharedKey ([^:]+):(.+)$")
   if not account then
      return { 403, "InvalidAuthenticationInfo", "bad Authorization" }
   end
   if account ~= self.account or not self.key
      or M.sharedKey(self.account, self.key, r.method, r.url, r.headers,
                     r.body and #r.body) ~= sig then
      return { 403, "AuthenticationFailed", AUTH_FAILED }
   end
   r.auth = "key"
end

----------------------------------------------------------------------
-- blobs

local function metadataOf(headers)
   local meta = {}
   for k, v in pairs(headers) do
      local name = k:match("^x%-ms%-meta%-(.+)$")
      if name then meta[name] = v end
   end
   return meta
end

local function blobHeaders(o, size)
   local h = {
      ["etag"] = o.etag,
      ["last-modified"] = util.httpDate(o.mtime),
      ["x-ms-creation-time"] = util.httpDate(o.created),
      ["content-type"] = o.contentType,
      ["content-length"] = tostring(size or #o.data),
      ["content-md5"] = crypto.base64(crypto.md5(o.data)),
      ["accept-ranges"] = "bytes",
      ["x-ms-blob-type"] = "BlockBlob",
      ["x-ms-server-encrypted"] = "true",
   }
   for k, v in pairs(o.metadata) do h["x-ms-meta-" .. k] = v end
   if o.copy then
      h["x-ms-copy-id"] = o.copy.id
      h["x-ms-copy-status"] = "success"
      h["x-ms-copy-source"] = o.copy.source
      h["x-ms-copy-progress"] = #o.data .. "/" .. #o.data
      h["x-ms-copy-completion-time"] = util.httpDate(o.mtime)
   end
   return h
end

-- whether a precondition fails for the blob `o` (nil when missing)
local function conditionFails(o, headers)
   local im = headers["if-match"]
   if im and not (o and (im == "*" or im == o.etag)) then return true end
   local inm = headers["if-none-match"]
   if inm and o and (inm == "*" or inm == o.etag) then return true end
   return false
end

-- the error of a failed precondition of a write
function Fake:writeCondition(r, o)
   if not conditionFails(o, r.headers) then return nil end
   if o and r.headers["if-none-match"] == "*" then
      return self:error(409, "BlobAlreadyExists", "The specified blob"
                           .. " already exists.")
   end
   return self:error(412, "ConditionNotMet", "The condition specified"
                        .. " using HTTP conditional header(s) is not"
                        .. " met.")
end

-- a SAS that may write the blob `o` (nil when it does not exist yet):
-- creating takes c or w, overwriting w
function Fake:mayWrite(r, o)
   if r.auth ~= "sas" then return nil end
   return self:checkSas(r, o and "w" or "cw")
end

-- the real folders above a key, for a hierarchical namespace
function Fake:makeFolders(c, key)
   if not self.hns then return end
   local pos = 1
   while true do
      local slash = key:find("/", pos, true)
      if not slash then return end
      local name = key:sub(1, slash - 1)
      if name ~= "" and not c.blobs[name] then
         c.blobs[name] = {
            data = "", contentType = "application/octet-stream",
            metadata = { hdi_isfolder = "true" }, etag = self:newEtag(),
            mtime = self:now(), created = self:now(), blocks = {},
            folder = true }
      end
      pos = slash + 1
   end
end

-- store a blob; uncommitted blocks go
function Fake:store(c, key, o)
   local old = c.blobs[key]
   o.etag = self:newEtag()
   o.mtime = self:now()
   o.created = old and old.created or o.mtime
   o.blocks = o.blocks or {}
   self:makeFolders(c, key)
   c.blobs[key] = o
   c.blocks[key] = nil
   return self:ok(201, { ["etag"] = o.etag,
                         ["last-modified"] = util.httpDate(o.mtime),
                         ["content-md5"] = crypto.base64(crypto.md5(o.data)),
                         ["x-ms-request-server-encrypted"] = "true" })
end

function Fake:putBlob(r, c)
   local h = r.headers
   if h["x-ms-blob-type"] ~= "BlockBlob" then
      return self:error(400, "MissingRequiredHeader", "An HTTP header"
                           .. " that's mandatory for this request is not"
                           .. " specified: x-ms-blob-type")
   end
   local old = c.blobs[r.key]
   local bad = self:mayWrite(r, old)
   if bad then return self:error(bad[1], bad[2], bad[3]) end
   local s, hh, b = self:writeCondition(r, old)
   if s then return s, hh, b end
   return self:store(c, r.key, {
                        data = r.body or "",
                        contentType = h["content-type"]
                           or "application/octet-stream",
                        metadata = metadataOf(h) })
end

function Fake:putBlock(r, c)
   local id = r.query.blockid or ""
   local raw = #id % 4 == 0 and id:match("^[A-Za-z0-9+/]+=?=?$")
      and crypto.unbase64(id)
   if not raw or raw == "" or #raw > 64 then
      return self:error(400, "InvalidQueryParameterValue", "Value for one"
                           .. " of the query parameters specified in the"
                           .. " request URI is invalid: blockid")
   end
   local bad = self:mayWrite(r, c.blobs[r.key])
   if bad then return self:error(bad[1], bad[2], bad[3]) end
   local pending = c.blocks[r.key] or { ids = {} }
   if pending.idLen and pending.idLen ~= #id then
      return self:error(400, "InvalidBlobOrBlock", "The specified blob or"
                           .. " block content is invalid.")
   end
   pending.idLen = #id
   pending.ids[id] = r.body or ""
   c.blocks[r.key] = pending
   return self:ok(201, { ["x-ms-request-server-encrypted"] = "true" })
end

function Fake:putBlockList(r, c)
   local doc = xml.parse(r.body or "")
   local list = doc and xml.find(doc, "BlockList")
   if not list then
      return self:error(400, "InvalidXmlDocument", "XML specified is not"
                           .. " syntactically valid.")
   end
   local old = c.blobs[r.key]
   local bad = self:mayWrite(r, old)
   if bad then return self:error(bad[1], bad[2], bad[3]) end
   local s, hh, b = self:writeCondition(r, old)
   if s then return s, hh, b end
   local pending = c.blocks[r.key] or { ids = {} }
   local committed = {}
   for _, blk in ipairs(old and old.blocks or {}) do
      committed[blk.id] = blk.data
   end
   local blocks, parts = {}, {}
   for _, kid in ipairs(list.kids) do
      local id, data = kid.text
      -- the backend sends Latest only
      if kid.name == "Latest" then
         data = pending.ids[id] or committed[id]
      else
         return self:error(400, "InvalidXmlNodeValue", "The value for one"
                              .. " of the XML nodes is not in the correct"
                              .. " format: " .. kid.name)
      end
      if not data then
         return self:error(400, "InvalidBlockList", "The specified block"
                              .. " list is invalid.")
      end
      blocks[#blocks + 1] = { id = id, data = data }
      parts[#parts + 1] = data
   end
   local h = r.headers
   return self:store(c, r.key, {
                        data = table.concat(parts), blocks = blocks,
                        contentType = h["x-ms-blob-content-type"]
                           or "application/octet-stream",
                        metadata = metadataOf(h) })
end

function Fake:copyBlob(r, c)
   local src = r.headers["x-ms-copy-source"]
   local scheme, host, path, query = M.splitUrl(src)
   local s = { scheme = scheme, query = query or {} }
   if scheme then
      s.account, s.container, s.key = locate(host, path)
   end
   if not s.key or s.account ~= self.account then
      return self:error(404, "CannotVerifyCopySource", "The specified"
                           .. " resource does not exist.")
   end
   -- the source: its own SAS, or the credentials of the request
   if s.query.sig then
      if self:checkSas(s, "r") then
         return self:error(403, "CannotVerifyCopySource", AUTH_FAILED)
      end
   elseif r.auth == "sas" then
      return self:error(404, "CannotVerifyCopySource", "The specified"
                           .. " resource does not exist.")
   end
   local sc = self.containers[s.container]
   local so = sc and sc.blobs[s.key]
   if not so then
      return self:error(404, "CannotVerifyCopySource", "The specified"
                           .. " blob does not exist.")
   end
   local old = c.blobs[r.key]
   local bad = self:mayWrite(r, old)
   if bad then return self:error(bad[1], bad[2], bad[3]) end
   local st, hh, b = self:writeCondition(r, old)
   if st then return st, hh, b end
   local meta = metadataOf(r.headers)
   if next(meta) == nil then meta = util.copy(so.metadata) end
   local id = crypto.hex(crypto.random(16))
   local status, headers = self:store(c, r.key, {
                                         data = so.data,
                                         contentType = so.contentType,
                                         metadata = meta,
                                         copy = { id = id,
                                                  source = src } })
   if status ~= 201 then return status, headers end
   headers["content-md5"] = nil
   headers["x-ms-copy-id"] = id
   headers["x-ms-copy-status"] = "success"
   return 202, headers, ""
end

function Fake:getBlob(r, c)
   if r.auth == "sas" then
      local bad = self:checkSas(r, "r")
      if bad then return self:error(bad[1], bad[2], bad[3], r.method) end
   end
   local o = c.blobs[r.key]
   if not o then
      return self:error(404, "BlobNotFound", "The specified blob does not"
                           .. " exist.", r.method)
   end
   if conditionFails(o, r.headers) then
      return self:error(412, "ConditionNotMet", "The condition specified"
                           .. " using HTTP conditional header(s) is not"
                           .. " met.", r.method)
   end
   if r.method == "HEAD" then return self:ok(200, blobHeaders(o), "") end
   local range = r.headers["x-ms-range"] or r.headers["range"]
   if not range then return self:ok(200, blobHeaders(o), o.data) end
   local first, last = range:match("^bytes=(%d+)%-(%d*)$")
   first = tonumber(first)
   last = last ~= "" and tonumber(last) or #o.data - 1
   if not first or first >= #o.data or last < first then
      local s, h, b = self:error(416, "InvalidRange", "The range specified"
                                    .. " is invalid for the current size"
                                    .. " of the resource.")
      h["content-range"] = "bytes */" .. #o.data
      return s, h, b
   end
   last = math.min(last, #o.data - 1)
   local h = blobHeaders(o, last - first + 1)
   h["content-range"] = "bytes " .. first .. "-" .. last .. "/" .. #o.data
   return self:ok(206, h, o.data:sub(first + 1, last + 1))
end

function Fake:deleteBlob(r, c)
   if r.auth == "sas" then
      local bad = self:checkSas(r, "d")
      if bad then return self:error(bad[1], bad[2], bad[3]) end
   end
   local o = c.blobs[r.key]
   if not o then
      return self:error(404, "BlobNotFound", "The specified blob does not"
                           .. " exist.")
   end
   if conditionFails(o, r.headers) then
      return self:error(412, "ConditionNotMet", "The condition specified"
                           .. " using HTTP conditional header(s) is not"
                           .. " met.")
   end
   if o.folder then
      local below = r.key .. "/"
      for name in pairs(c.blobs) do
         if name:sub(1, #below) == below then
            return self:error(409, "DirectoryIsNotEmpty", "The recursive"
                                 .. " query parameter value must be true"
                                 .. " to delete a non-empty directory.")
         end
      end
   end
   c.blobs[r.key] = nil
   c.blocks[r.key] = nil
   return self:ok(202, { ["x-ms-delete-type-permanent"] = "true" })
end

----------------------------------------------------------------------
-- listing

local MARKER = "fake!"

function Fake:list(r, c)
   if r.auth == "sas" then
      local bad = self:checkSas(r, "l")
      if bad then return self:error(bad[1], bad[2], bad[3]) end
   end
   local q = r.query
   local prefix = q.prefix or ""
   local delim = q.delimiter ~= "" and q.delimiter or nil
   local max = tonumber(q.maxresults or 5000)
   if not max or max < 1 then
      return self:error(400, "OutOfRangeQueryParameterValue", "One of the"
                           .. " query parameters specified in the request"
                           .. " URI is outside the permissible range.")
   end
   max = math.min(max, 5000)
   local from
   if q.marker and q.marker ~= "" then
      local m = q.marker:match("^" .. MARKER .. "(.+)$")
      from = m and #m % 4 == 0 and crypto.unbase64(m)
      if not from then
         return self:error(400, "OutOfRangeInput", "One of the request"
                              .. " inputs is out of range: marker")
      end
   end
   local entries, seen = {}, {}
   for name, o in pairs(c.blobs) do
      if name:sub(1, #prefix) == prefix then
         local rest = name:sub(#prefix + 1)
         local cut = delim and rest:find(delim, 1, true)
         if cut then
            local p = prefix .. rest:sub(1, cut + #delim - 1)
            if not seen[p] then
               seen[p] = true
               entries[#entries + 1] = { name = p }
            end
         else
            entries[#entries + 1] = { name = name, blob = o }
         end
      end
   end
   table.sort(entries, function(a, b) return a.name < b.name end)
   local withMeta = (q.include or ""):find("metadata", 1, true)
   local out = {
      '\239\187\191<?xml version="1.0" encoding="utf-8"?>'
         .. '<EnumerationResults ServiceEndpoint="https://'
         .. self.account .. '.blob.core.windows.net/" ContainerName="'
         .. xml.escape(r.container) .. '">',
      "<Prefix>" .. xml.escape(prefix) .. "</Prefix>",
      "<Marker>" .. xml.escape(q.marker or "") .. "</Marker>",
      "<MaxResults>" .. max .. "</MaxResults>",
      delim and ("<Delimiter>" .. xml.escape(delim) .. "</Delimiter>")
         or "",
      "<Blobs>",
   }
   local n, nextMarker = 0, nil
   for _, e in ipairs(entries) do
      if not from or e.name >= from then
         if n == max then
            nextMarker = MARKER .. crypto.base64(e.name)
            break
         end
         n = n + 1
         if e.blob then
            local o = e.blob
            out[#out + 1] = "<Blob><Name>" .. xml.escape(e.name)
               .. "</Name><Properties><Creation-Time>"
               .. util.httpDate(o.created) .. "</Creation-Time>"
               .. "<Last-Modified>" .. util.httpDate(o.mtime)
               .. "</Last-Modified><Etag>" .. o.etag:gsub('"', "")
               .. "</Etag><Content-Length>" .. #o.data
               .. "</Content-Length><Content-Type>"
               .. xml.escape(o.contentType) .. "</Content-Type>"
               .. "<BlobType>BlockBlob</BlobType></Properties>"
            if withMeta then
               out[#out + 1] = "<Metadata>"
               for k, v in pairs(o.metadata) do
                  out[#out + 1] = "<" .. k .. ">" .. xml.escape(v)
                     .. "</" .. k .. ">"
               end
               out[#out + 1] = "</Metadata>"
            end
            out[#out + 1] = "</Blob>"
         else
            out[#out + 1] = "<BlobPrefix><Name>" .. xml.escape(e.name)
               .. "</Name></BlobPrefix>"
         end
      end
   end
   out[#out + 1] = "</Blobs>"
   out[#out + 1] = nextMarker
      and ("<NextMarker>" .. nextMarker .. "</NextMarker>")
      or "<NextMarker />"
   out[#out + 1] = "</EnumerationResults>"
   return self:ok(200, { ["content-type"] = "application/xml" },
                  table.concat(out))
end

----------------------------------------------------------------------
-- dispatch

function Fake:unsupported(r)
   return self:error(400, "UnsupportedByFake", "the fake does not know "
                        .. r.method .. " " .. r.url, r.method)
end

-- answer a request to the blob endpoint
function Fake:route(r)
   if r.account ~= self.account then
      return self:error(400, "InvalidUri", "unknown account "
                           .. tostring(r.account), r.method)
   end
   local bad
   if r.query.sig then
      r.auth = "sas"
      -- the permission is checked by the operation
      bad = self:checkSas(r)
   else
      bad = self:checkHeader(r)
   end
   if bad then return self:error(bad[1], bad[2], bad[3], r.method) end
   local length = r.headers["content-length"]
   if length and tonumber(length) ~= #(r.body or "") then
      return self:error(400, "InvalidHeaderValue", "Content-Length "
                           .. length .. " does not match the body of "
                           .. #(r.body or "") .. " bytes", r.method)
   end
   local m, q = r.method, r.query
   if not r.container then return self:unsupported(r) end
   local c = self.containers[r.container]
   -- the backend creates no containers: only List Blobs
   if q.restype == "container" and not r.key then
      if m ~= "GET" or q.comp ~= "list" then return self:unsupported(r) end
   elseif not r.key then
      return self:unsupported(r)
   end
   if not c then
      return self:error(404, "ContainerNotFound", "The specified"
                           .. " container does not exist.", m)
   end
   if q.restype == "container" then return self:list(r, c) end
   if m == "PUT" then
      if q.comp == "block" then return self:putBlock(r, c) end
      if q.comp == "blocklist" then return self:putBlockList(r, c) end
      if q.comp then return self:unsupported(r) end
      if r.headers["x-ms-copy-source"] then return self:copyBlob(r, c) end
      return self:putBlob(r, c)
   end
   if q.comp then return self:unsupported(r) end
   if m == "GET" or m == "HEAD" then return self:getBlob(r, c) end
   if m == "DELETE" then return self:deleteBlob(r, c) end
   return self:unsupported(r)
end

----------------------------------------------------------------------
-- the stand-in for a request of lcloud.core.http

local function failed(_, msg, info) return false, msg, info end

-- the body of a request, read as curl reads it, with progress
local function readBody(req, provider)
   if req.body then
      if req.progress then
         req.progress(0, #req.body)
         if req.progress(#req.body, #req.body) == false then
            return failed(errors.aborted(provider))
         end
      end
      return req.body
   end
   if not req.source then
      return (req.method == "PUT" or req.method == "POST") and "" or nil
   end
   local chunks, done, total = {}, 0, req.source.size
   if req.progress and req.progress(0, total) == false then
      return failed(errors.aborted(provider))
   end
   while true do
      local s, err = req.source.read(16 * 1024)
      if s == nil and err ~= nil then
         return failed(errors.fail(tostring(err), {
                                    provider = "local", kind = "Invalid",
                                    code = "ReadError" }))
      end
      if not s then break end
      chunks[#chunks + 1] = s
      done = done + #s
      if req.progress and req.progress(done, total) == false then
         return failed(errors.aborted(provider))
      end
   end
   return table.concat(chunks)
end

--- Send a request to the fake, as `client:request(req)` of
-- `lcloud.core.http` does.
-- @tab req `method`, `url`, `headers`, `body` or `source`, `sink`,
-- `progress`, `idempotent`
-- @tab[opt] opts the options of the client
-- @return `status, headers, body`, or `nil, msg, info`
function Fake:handle(req, opts)
   opts = opts or {}
   local provider = opts.provider or "lcloud"
   assert(type(req) == "table" and type(req.url) == "string",
          "request needs a url")
   assert(not (req.body and req.source), "request has body and source")
   local method = req.method or "GET"
   local scheme, host, path, query = M.splitUrl(req.url)
   assert(scheme, "bad url: " .. req.url)
   if path == "" then path = "/" end
   local r = { method = method, url = req.url, scheme = scheme,
               host = host, path = path, query = query, headers = {},
               idempotent = req.idempotent, hasSource = req.source ~= nil,
               hasSink = req.sink ~= nil, opts = opts }
   if host:lower() == M.LOGIN then
      r.isToken = true
   else
      r.account, r.container, r.key = locate(host, path)
   end
   for k, v in pairs(req.headers or {}) do
      if v ~= false and v ~= nil then r.headers[k:lower()] = tostring(v) end
   end
   self.requests[#self.requests + 1] = r

   local body, msg, info = readBody(req, provider)
   if body == false then
      r.failed = info
      return nil, msg, info
   end
   r.body = body

   local status, headers, resp
   local inject = table.remove(self.injected, 1)
   if inject then
      status, headers, resp = inject(req, r)
      if status == nil then return nil, headers, resp end
   elseif r.isToken then
      status, headers, resp = self:token(r)
   else
      status, headers, resp = self:route(r)
   end
   r.status = status
   -- what core.http does once the headers of a success are complete
   if status >= 200 and status < 300 and req.onHeaders then
      local ok, hmsg, hinfo = req.onHeaders(status, headers)
      if ok == nil and hmsg ~= nil then return nil, hmsg, hinfo end
   end
   if method == "HEAD" then resp = "" end
   if status >= 200 and status < 300 and req.sink and method ~= "HEAD" then
      local done = 0
      for i = 1, #resp, self.chunk do
         local c = resp:sub(i, i + self.chunk - 1)
         local ok, smsg, sinfo = req.sink(c)
         if ok == nil and smsg ~= nil then
            return nil, smsg, sinfo or errors.info({
                  provider = "local", kind = "Invalid",
                  code = "WriteError" })
         end
         done = done + #c
         if req.progress and req.progress(done, #resp) == false then
            return errors.aborted(provider)
         end
      end
      return status, headers, nil
   end
   return status, headers, resp
end

return M
