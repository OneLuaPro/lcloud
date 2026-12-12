--- Backend for AWS S3 and S3-compatible services.
--
-- Signs every request with AWS Signature Version 4 and talks to the
-- service only through `lcloud.core.http`. It follows the backend
-- interface of `doc/ldoc/manual/07-design.md`; the API in `lcloud` is
-- its only user.
--
-- Besides AWS, any service with the S3 API works through `endpoint`,
-- `region` and `urlStyle`, e.g. MinIO or moto. A service that answers
-- differently in details (provider name, error codes, metadata and
-- request id headers) derives its backend through a `flavor`, as
-- `lcloud.backend.gcs` does for Google Cloud Storage.
--
-- Large uploads are signed with `UNSIGNED-PAYLOAD`: hashing the body
-- in Lua would read every byte twice. TLS protects the content on the
-- way; a string body is always hashed and signed.
--
-- Internal module.
-- @module lcloud.backend.s3

local crypto = require("lcloud.core.crypto")
local errors = require("lcloud.core.errors")
local http = require("lcloud.core.http")
local util = require("lcloud.core.util")
local xml = require("lcloud.core.xml")

local M = {}

local UNSIGNED = "UNSIGNED-PAYLOAD"
local EMPTY_SHA = "e3b0c44298fc1c149afbf4c8996fb924"
   .. "27ae41e4649b934ca495991b7852b855"
local MIB = 1024 * 1024
local GIB = 1024 * MIB

--- Limits of S3 in bytes, as the API needs them.
-- @table limits
-- @field minPart smallest part but the last (5 MiB)
-- @field maxPart largest part (5 GiB)
-- @field maxParts most parts of an upload (10000)
-- @field maxSinglePut largest object of a single `PUT` (5 GiB)
M.limits = {
   minPart = 5 * MIB,
   maxPart = 5 * GIB,
   maxParts = 10000,
   maxSinglePut = 5 * GIB,
}

--- Longest lifetime of a presigned URL in seconds (7 days).
M.maxExpires = 7 * 24 * 3600

-- S3 error codes and their kind; any other code goes by the status
local kindOfCode = {
   NoSuchKey = "NotFound",
   NoSuchBucket = "NotFound",
   NoSuchUpload = "NotFound",
   NoSuchVersion = "NotFound",
   AccessDenied = "AccessDenied",
   AllAccessDisabled = "AccessDenied",
   AccountProblem = "AccessDenied",
   InvalidAccessKeyId = "Auth",
   SignatureDoesNotMatch = "Auth",
   ExpiredToken = "Auth",
   InvalidToken = "Auth",
   TokenRefreshRequired = "Auth",
   RequestTimeTooSkewed = "Auth",
   AuthorizationHeaderMalformed = "Auth",
   MissingSecurityHeader = "Auth",
   PreconditionFailed = "Conflict",
   ConditionalRequestConflict = "Conflict",
   OperationAborted = "Conflict",
   InvalidObjectState = "Conflict",
   BucketNotEmpty = "Conflict",
   InvalidArgument = "Invalid",
   InvalidRange = "Invalid",
   InvalidRequest = "Invalid",
   InvalidPart = "Invalid",
   InvalidPartOrder = "Invalid",
   EntityTooSmall = "Invalid",
   EntityTooLarge = "Invalid",
   MalformedXML = "Invalid",
   KeyTooLongError = "Invalid",
   MetadataTooLarge = "Invalid",
   PermanentRedirect = "Invalid",
   SlowDown = "Throttled",
   Throttling = "Throttled",
   ThrottlingException = "Throttled",
   RequestLimitExceeded = "Throttled",
   TooManyRequests = "Throttled",
   ServiceUnavailable = "Throttled",
   InternalError = "Server",
   RequestTimeout = "Timeout",
}
--- S3 error codes and their `kind`; any other code goes by the HTTP
-- status (`errors.kindOfStatus`).
-- @table kindOfCode
M.kindOfCode = kindOfCode

--- What sets AWS S3 apart from a service with the S3 API.
--
-- A derived backend such as `lcloud.backend.gcs` passes its own
-- flavor to `new`; every field is required.
-- @table flavor
-- @field provider the name in `info.provider` and in messages
-- @field kindOfCode error codes and their `kind`
-- @field metaPrefixes response header prefixes of user metadata
-- @field requestIdHeaders response headers with the request id
-- @field bulkDelete whether the service has `DeleteObjects`
-- (`POST ?delete`); without it `deleteTree` sends one `DELETE` per
-- object
-- @field multipartEtag whether the ETag of a multipart object is
-- `md5(md5(part 1) .. md5(part 2) ..)-N`, as with AWS; `mpComplete`
-- relies on it to recognize its own upload
M.flavor = {
   provider = "s3",
   kindOfCode = kindOfCode,
   metaPrefixes = { "x-amz-meta-" },
   requestIdHeaders = { "x-amz-request-id" },
   bulkDelete = true,
   multipartEtag = true,
}

--- Most keys of one `DeleteObjects` request.
M.maxBulkDelete = 1000

-- -------------------------------------------------------------------
-- Signature Version 4

-- SigV4 trims spaces and tabs; spelled out, since %s follows the
-- locale of the C library and may take e.g. 0xA0 (part of UTF-8 "à")
local function trim(s)
   return (s:gsub("^[ \t]+", ""):gsub("[ \t]+$", "")
              :gsub("[ \t]+", " "))
end
-- for the tests
M.trimHeader = trim

local function scopeOf(day, region)
   return day .. "/" .. region .. "/s3/aws4_request"
end

local function signingKey(secret, day, region)
   local k = crypto.hmac("AWS4" .. secret, day)
   k = crypto.hmac(k, region)
   k = crypto.hmac(k, "s3")
   return crypto.hmac(k, "aws4_request")
end

local function signature(cred, amzDate, canonical)
   local day = amzDate:sub(1, 8)
   local scope = scopeOf(day, cred.region)
   local toSign = "AWS4-HMAC-SHA256\n" .. amzDate .. "\n" .. scope
      .. "\n" .. crypto.sha256Hex(canonical)
   local key = signingKey(cred.secret, day, cred.region)
   return crypto.hex(crypto.hmac(key, toSign)), scope
end

--- Sign a request in place (Signature Version 4, header form).
--
-- Adds `x-amz-date`, `x-amz-content-sha256` (unless given),
-- `x-amz-security-token` (with a session token) and `Authorization`
-- to `headers`. Every header in `headers` is signed, plus `host`.
-- @tab cred `{keyId, secret, sessionToken, region}`
-- @string method e.g. `"GET"`
-- @string host the `Host` header, with a port that is not the default
-- @string path the encoded path, e.g. `"/bucket/a%20b.txt"`
-- @tab query the query parameters, not encoded
-- @tab headers names as sent
-- @string payloadHash hex SHA-256 of the body, or `UNSIGNED-PAYLOAD`
-- @string amzDate the time as `20130524T000000Z`
-- @treturn tab `headers`
function M.sign(cred, method, host, path, query, headers, payloadHash,
                amzDate)
   headers["x-amz-date"] = amzDate
   headers["x-amz-content-sha256"] = headers["x-amz-content-sha256"]
      or payloadHash
   if cred.sessionToken then
      headers["x-amz-security-token"] = cred.sessionToken
   end
   local lower, names = { host = host }, {}
   for k, v in pairs(headers) do
      if v ~= false then lower[k:lower()] = trim(tostring(v)) end
   end
   for k in pairs(lower) do names[#names + 1] = k end
   table.sort(names)
   local canon = {}
   for i, k in ipairs(names) do canon[i] = k .. ":" .. lower[k] .. "\n" end
   local signed = table.concat(names, ";")
   local canonical = table.concat({
         method, path, util.queryString(query), table.concat(canon),
         signed, headers["x-amz-content-sha256"] }, "\n")
   local sig, scope = signature(cred, amzDate, canonical)
   headers["Authorization"] = "AWS4-HMAC-SHA256 Credential="
      .. cred.keyId .. "/" .. scope .. ", SignedHeaders=" .. signed
      .. ", Signature=" .. sig
   return headers
end

--- A presigned URL (Signature Version 4, query form).
-- @tab cred as for `sign`
-- @string method `"GET"` or `"PUT"`
-- @string base scheme and host, e.g. `"https://b.s3.amazonaws.com"`
-- @string host the `Host` header
-- @string path the encoded path
-- @int expires lifetime in seconds
-- @string amzDate the time as `20130524T000000Z`
-- @treturn string the URL
function M.presignUrl(cred, method, base, host, path, expires, amzDate)
   local query = {
      ["X-Amz-Algorithm"] = "AWS4-HMAC-SHA256",
      ["X-Amz-Credential"] = cred.keyId .. "/"
         .. scopeOf(amzDate:sub(1, 8), cred.region),
      ["X-Amz-Date"] = amzDate,
      ["X-Amz-Expires"] = tostring(expires),
      ["X-Amz-SignedHeaders"] = "host",
   }
   if cred.sessionToken then
      query["X-Amz-Security-Token"] = cred.sessionToken
   end
   local qs = util.queryString(query)
   local canonical = table.concat({
         method, path, qs, "host:" .. host .. "\n", "host", UNSIGNED },
      "\n")
   local sig = signature(cred, amzDate, canonical)
   return base .. path .. "?" .. qs .. "&X-Amz-Signature=" .. sig
end

-- -------------------------------------------------------------------
-- configuration

-- cfg from the environment, as the luasql checks set it
local function fromEnvironment()
   return {
      keyId = util.var("AWS_ACCESS_KEY_ID"),
      secret = util.var("AWS_SECRET_ACCESS_KEY"),
      sessionToken = util.var("AWS_SESSION_TOKEN"),
      region = util.var("AWS_REGION") or util.var("AWS_DEFAULT_REGION"),
      endpoint = util.var("AWS_ENDPOINT_URL_S3")
         or util.var("AWS_ENDPOINT_URL"),
   }
end

-- the fields of cfg; any other field is a programming error
local knownFields = {
   keyId = true, secret = true, sessionToken = true, region = true,
   endpoint = true, urlStyle = true,
}

local function checkField(who, cfg, name, required)
   local v = cfg[name]
   if v == nil and not required then return end
   if type(v) ~= "string" or v == "" then
      error(who .. ": cfg." .. name .. " must be a non-empty string", 3)
   end
end

-- scheme, host (as in the Host header) and base path of an endpoint
local function parseEndpoint(who, endpoint)
   local scheme, authority, path =
      endpoint:match("^(%a[%w+.-]*)://([^/?#]+)([^?#]*)$")
   if not scheme then
      error(who .. ": endpoint must look like https://host[:port][/path]", 3)
   end
   scheme = scheme:lower()
   if scheme ~= "http" and scheme ~= "https" then
      error(who .. ": endpoint must use http or https", 3)
   end
   -- curl leaves out the default port in the Host header
   authority = authority:lower()
   if scheme == "https" then
      authority = authority:gsub(":443$", "")
   else
      authority = authority:gsub(":80$", "")
   end
   return scheme, authority, (path:gsub("/+$", ""))
end

-- -------------------------------------------------------------------
-- backend

local Backend = {}
Backend.__index = Backend

--- Make an S3 backend.
--
-- Fields of `cfg`: `keyId`, `secret` (required), `sessionToken`,
-- `region` (default `"us-east-1"`), `endpoint` (default AWS, e.g.
-- `"http://127.0.0.1:5000"`), `urlStyle` (`"vhost"` or `"path"`).
-- Any other field raises an error, so a typo such as `regoin` cannot
-- fall back to `us-east-1` unnoticed.
--
-- Without `cfg` the backend reads `AWS_ACCESS_KEY_ID`,
-- `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, `AWS_REGION` (or
-- `AWS_DEFAULT_REGION`) and `AWS_ENDPOINT_URL_S3` (or
-- `AWS_ENDPOINT_URL`).
--
-- The URL style defaults to `"vhost"` for AWS and to `"path"` for an
-- `endpoint`. A bucket with a dot in its name always uses `"path"` on
-- HTTPS, since its host name would not match the certificate.
--
-- A derived backend passes `flavor` (see `flavor`) and always a
-- `cfg`; the environment variables are those of AWS only.
-- @tab[opt] cfg credentials and settings
-- @tab[opt] opts `proxy`, `caInfo`, `timeout` and `retries` for `http.new`
-- @tab[opt] flavor for derived backends only, default `M.flavor`
-- @treturn ?tab the backend object
-- @treturn ?string message, when the environment has no credentials
-- @treturn ?tab info
function M.new(cfg, opts, flavor)
   flavor = flavor or M.flavor
   local who = flavor.provider
   if cfg ~= nil and type(cfg) ~= "table" then
      error(who .. ": cfg must be a table", 2)
   end
   if opts ~= nil and type(opts) ~= "table" then
      error(who .. ": opts must be a table", 2)
   end
   if cfg == nil then
      if flavor ~= M.flavor then
         error(who .. ": a derived backend must pass cfg", 2)
      end
      cfg = fromEnvironment()
      if not cfg.keyId or not cfg.secret then
         return errors.fail("s3: AWS_ACCESS_KEY_ID and "
                               .. "AWS_SECRET_ACCESS_KEY are not set",
                            { provider = "s3", kind = "Auth",
                              code = "NoCredentials" })
      end
   end
   for k in pairs(cfg) do
      if not knownFields[k] then
         error(who .. ": unknown field cfg." .. tostring(k), 2)
      end
   end
   checkField(who, cfg, "keyId", true)
   checkField(who, cfg, "secret", true)
   checkField(who, cfg, "sessionToken")
   checkField(who, cfg, "region")
   checkField(who, cfg, "endpoint")
   if cfg.urlStyle ~= nil and cfg.urlStyle ~= "vhost"
      and cfg.urlStyle ~= "path" then
      error(who .. ": cfg.urlStyle must be \"vhost\" or \"path\"", 2)
   end
   opts = opts or {}

   local b = setmetatable({}, Backend)
   b.provider = who
   b.flavor = flavor
   b.limits = util.copy(M.limits)
   b.cred = { keyId = cfg.keyId, secret = cfg.secret,
              sessionToken = cfg.sessionToken,
              region = cfg.region or "us-east-1" }
   if cfg.endpoint then
      b.scheme, b.host, b.basePath = parseEndpoint(who, cfg.endpoint)
      b.urlStyle = cfg.urlStyle or "path"
      b.aws = false
   else
      b.scheme, b.basePath = "https", ""
      b.host = "s3." .. b.cred.region .. ".amazonaws.com"
      b.urlStyle = cfg.urlStyle or "vhost"
      b.aws = true
   end
   b.masker = errors.newMasker()
   b.masker:add(cfg.secret)
   b.masker:add(cfg.sessionToken)
   b.http = http.new({ provider = who, proxy = opts.proxy,
                       caInfo = opts.caInfo, timeout = opts.timeout,
                       retries = opts.retries })
   return b
end

--- What is wrong with a bucket name, or nil.
-- In the vhost style the name comes first in the host name, where e.g.
-- `evil.example#` would send the signed request elsewhere; so only
-- `A-Z a-z 0-9 . _ -` pass (GCS also allows `_`). `fs` asks this
-- before it calls a method, so that the error points at its caller.
-- @string bucket
-- @treturn ?string the message
function Backend:bucketError(bucket)
   if type(bucket) ~= "string" or bucket == "" then
      return self.provider .. ": bucket must be a non-empty string"
   end
   if bucket:find("[^A-Za-z0-9._-]") then
      return self.provider .. ": bucket name '" .. bucket
         .. "' has a character other than A-Z, a-z, 0-9, '.', '_'"
         .. " or '-'"
   end
end

local function checkBucket(self, bucket)
   local msg = self:bucketError(bucket)
   if msg then error(msg, 3) end
end

local function checkKey(self, key)
   if type(key) ~= "string" or key == "" then
      error(self.provider .. ": key must be a non-empty string", 3)
   end
end

-- base URL, Host header and encoded path of an object (or the bucket
-- when key is nil)
function Backend:locate(bucket, key)
   local objPath = "/" .. util.uriEncode(key or "", true)
   local vhost = self.urlStyle == "vhost"
      and not (self.scheme == "https" and bucket:find(".", 1, true))
   if vhost then
      local host = bucket .. "." .. self.host
      return self.scheme .. "://" .. host, host, self.basePath .. objPath
   end
   return self.scheme .. "://" .. self.host, self.host,
      self.basePath .. "/" .. util.uriEncode(bucket) .. objPath
end

-- the request id of a response, from the first header the flavor names
function Backend:requestIdOf(headers)
   for _, name in ipairs(self.flavor.requestIdHeaders) do
      if headers[name] then return headers[name] end
   end
end

-- a failure with masked message
function Backend:fail(msg, t)
   t.provider = self.provider
   return errors.fail(self.masker:mask(msg), t)
end

-- the failure of a response with an error status or error document;
-- where names the object or bucket for the message
function Backend:failure(status, headers, body, where)
   local code, message = xml.errorOf(body)
   local doc = type(body) == "string" and body ~= "" and xml.parse(body)
      or nil
   local requestId = self:requestIdOf(headers)
      or (doc and xml.text(doc, "Error/RequestId"))
   local kind = code and self.flavor.kindOfCode[code]
   if not kind then
      kind = status >= 300 and errors.kindOfStatus(status) or "Server"
   end
   local msg = message or ("HTTP " .. status)
   if code then msg = code .. ": " .. msg end
   if where then msg = msg .. " (" .. where .. ")" end
   local region = headers["x-amz-bucket-region"]
   if region and region ~= self.cred.region then
      msg = msg .. " (the bucket is in region " .. region .. ")"
   end
   return self:fail(msg, { kind = kind, code = code, status = status,
                           requestId = requestId })
end

-- one signed request
-- r: method, bucket, key, query, headers, body or source, sink,
-- progress, idempotent
-- returns status, headers, body; or nil, msg, info
function Backend:call(r)
   local base, host, path = self:locate(r.bucket, r.key)
   local query = r.query or {}
   local headers = util.copy(r.headers)
   local hash
   if r.body then
      hash = crypto.sha256Hex(r.body)
   elseif r.source then
      hash = UNSIGNED
   else
      hash = EMPTY_SHA
   end
   M.sign(self.cred, r.method, host, path, query, headers, hash,
          util.amzDate())
   local qs = util.queryString(query)
   local status, h, body = self.http:request({
         method = r.method,
         url = base .. path .. (qs ~= "" and ("?" .. qs) or ""),
         headers = headers, body = r.body, source = r.source,
         sink = r.sink, progress = r.progress, onHeaders = r.onHeaders,
         idempotent = r.idempotent, budget = r.budget,
   })
   if not status then
      body.provider = body.provider or self.provider
      return nil, self.masker:mask(h), body
   end
   if status < 200 or status >= 300 then
      return self:failure(status, h, body,
                          r.bucket .. "/" .. (r.key or ""))
   end
   return status, h, body
end

-- a call that expects an XML document in the response
--
-- S3 may answer 200 with an error document, e.g. InternalError for
-- CompleteMultipartUpload and CopyObject. Such an answer of an
-- idempotent request is repeated like a failed status, when its kind
-- is retryable, with the wait of the client. These repeats and those
-- of the client share one budget, so one call sends at most
-- `retries + 1` requests.
function Backend:callXml(r, top)
   local status, h, body, doc
   r.budget = r.budget or { left = self.http.retries }
   while true do
      status, h, body = self:call(r)
      if not status then return nil, h, body end
      doc = xml.parse(body or "")
      if not (doc and xml.find(doc, "Error")) then break end
      local _, fmsg, finfo = self:failure(status, h, body,
                                          r.bucket .. "/"
                                             .. (r.key or ""))
      if not (r.idempotent and finfo.retryable and r.budget.left > 0) then
         return nil, fmsg, finfo
      end
      r.budget.left = r.budget.left - 1
      local repeats = math.max(1, self.http.retries - r.budget.left)
      self.http.sleep(self.http:delay(repeats, h))
   end
   local node = doc and xml.find(doc, top)
   if not node then
      return self:fail(self.provider .. ": unexpected response, no " .. top,
                       { kind = "Server", code = "BadResponse",
                         status = status,
                         requestId = self:requestIdOf(h) })
   end
   return node, h
end

local function unquote(etag)
   if not etag then return nil end
   return (etag:gsub('^W/', ""):gsub('^"(.*)"$', "%1"))
end

-- headers of contentType and metadata
local function objectHeaders(self, o)
   local headers = {
      ["Content-Type"] = o.contentType or "application/octet-stream",
   }
   if o.metadata ~= nil and type(o.metadata) ~= "table" then
      error(self.provider .. ": metadata must be a table", 3)
   end
   for k, v in pairs(o.metadata or {}) do
      headers["x-amz-meta-" .. tostring(k):lower()] = tostring(v)
   end
   return headers
end

local function canRewind(src)
   return type(src) == "string" or type(src.rewind) == "function"
end

local function checkSource(self, src)
   if type(src) == "string" then return end
   if type(src) ~= "table" or type(src.read) ~= "function"
      or type(src.size) ~= "number" then
      error(self.provider
               .. ": source must be a string or have read() and size", 3)
   end
end

--- The backend object, made by `new`.
--
-- It has the methods of the backend interface
-- (`doc/ldoc/manual/07-design.md`) and the table `limits`. Each
-- method returns its result, or `nil, errmsg, info` on a failure of
-- the service; wrong arguments raise an error.
-- @type Backend

--- Attributes of an object.
-- @string bucket
-- @string key
-- @treturn ?tab `{size, modification, etag, contentType, metadata}`
-- @treturn ?string message
-- @treturn ?tab info
function Backend:head(bucket, key)
   checkBucket(self, bucket)
   checkKey(self, key)
   local status, h, info = self:call({ method = "HEAD", bucket = bucket,
                                       key = key, idempotent = true })
   if not status then return nil, h, info end
   local metadata = {}
   for k, v in pairs(h) do
      for _, p in ipairs(self.flavor.metaPrefixes) do
         if #k > #p and k:sub(1, #p) == p then
            metadata[k:sub(#p + 1)] = v
         end
      end
   end
   return {
      size = tonumber(h["content-length"]),
      modification = util.parseHttpDate(h["last-modified"]),
      etag = unquote(h["etag"]),
      contentType = h["content-type"],
      metadata = metadata,
   }
end

--- Read an object or a range of it.
-- A range must come back as asked (206 from its first byte), or as
-- the whole object (200) for `{0}`; else the read fails with kind
-- `Server` and code `BadResponse` before any byte reaches the sink.
-- @string bucket
-- @string key
-- @tab[opt] o `sink`, `range = {first, last}` (bytes from 0, `last`
-- included and optional), `progress`; `ifVersion`, a `version` from
-- `onMeta`: the object only if it is still that one, else kind
-- `Conflict` with status 412 (sent as `If-Match`); `onMeta`,
-- `function(meta)` called before the first byte with `{version,
-- size, first}` (see `util.getMeta`), whose `nil, msg, info` stops the
-- transfer
-- @treturn ?string|bool the content without a sink, else `true`
-- @treturn ?string message
-- @treturn ?tab info
function Backend:get(bucket, key, o)
   checkBucket(self, bucket)
   checkKey(self, key)
   o = o or {}
   local headers = {}
   local first, last
   if o.range ~= nil then
      first, last = o.range[1], o.range[2]
      if math.type(first) ~= "integer" or first < 0
         or (last ~= nil and (math.type(last) ~= "integer"
                              or last < first)) then
         error(self.provider
                  .. ": range must be {first[, last]} with 0 <= first "
                  .. "<= last", 2)
      end
      headers["Range"] = "bytes=" .. first .. "-" .. (last or "")
   end
   if o.ifVersion ~= nil then
      if type(o.ifVersion) ~= "string" or o.ifVersion == "" then
         error(self.provider .. ": ifVersion must be a non-empty string",
               2)
      end
      headers["If-Match"] = '"' .. o.ifVersion .. '"'
   end
   if o.onMeta ~= nil and type(o.onMeta) ~= "function" then
      error(self.provider .. ": onMeta must be a function", 2)
   end
   local function onHeaders(st, h)
      local meta = util.getMeta(st, h)
      -- the whole object is what bytes=0- asks for (RFC 9110 lets a
      -- server ignore Range)
      local whole = st == 200 and first == 0 and last == nil
      if first and not whole and (st ~= 206 or meta.first ~= first) then
         local got = st == 206 and ("bytes from " .. tostring(meta.first))
            or ("status " .. st)
         return self:fail(self.provider .. ": asked for bytes from "
                             .. first .. ", got " .. got,
                          { kind = "Server", code = "BadResponse",
                            status = st, retryable = false,
                            requestId = self:requestIdOf(h) })
      end
      if o.onMeta then return o.onMeta(meta) end
      return true
   end
   local status, h, body = self:call({
         method = "GET", bucket = bucket, key = key, headers = headers,
         sink = o.sink, progress = o.progress, onHeaders = onHeaders,
         idempotent = true })
   if not status then return nil, h, body end
   if o.sink then return true end
   return body
end

--- Store an object with a single request.
-- @string bucket
-- @string key
-- @param src a string or a source
-- @tab[opt] o `contentType` (default `application/octet-stream`),
-- `metadata` (`{name = value}`, sent as `x-amz-meta-*`), `progress`
-- @treturn ?tab `{etag}`
-- @treturn ?string message
-- @treturn ?tab info
function Backend:put(bucket, key, src, o)
   checkBucket(self, bucket)
   checkKey(self, key)
   checkSource(self, src)
   o = o or {}
   local r = { method = "PUT", bucket = bucket, key = key,
               headers = objectHeaders(self, o), progress = o.progress,
               idempotent = canRewind(src) }
   if type(src) == "string" then r.body = src else r.source = src end
   local status, h, info = self:call(r)
   if not status then return nil, h, info end
   return { etag = unquote(h["etag"]) }
end

--- Remove an object; a missing object is no failure, a missing
-- bucket is.
-- @string bucket
-- @string key
-- @treturn ?bool `true`
-- @treturn ?string message
-- @treturn ?tab info
function Backend:delete(bucket, key)
   checkBucket(self, bucket)
   checkKey(self, key)
   local status, msg, info = self:call({ method = "DELETE",
                                         bucket = bucket, key = key,
                                         idempotent = true })
   if not status then
      if info.code == "NoSuchKey" then return true end
      return nil, msg, info
   end
   return true
end

-- remove keys with one DeleteObjects request; keys with characters
-- that XML 1.0 cannot carry go one by one
function Backend:deleteBatch(bucket, keys)
   local objects, single = {}, {}
   for _, k in ipairs(keys) do
      if k:find("[\0\1-\8\11\12\14-\31\r]") then
         single[#single + 1] = k
      else
         objects[#objects + 1] = xml.node("Object", { xml.node("Key", k) })
      end
   end
   for _, k in ipairs(single) do
      local ok, msg, info = self:delete(bucket, k)
      if not ok then return nil, msg, info end
   end
   if #objects == 0 then return true end
   table.insert(objects, 1, xml.node("Quiet", "true"))
   local body = xml.write(xml.node("Delete", objects), true)
   local res, msg, info = self:callXml({
         method = "POST", bucket = bucket, query = { delete = true },
         idempotent = true, body = body,
         headers = { ["Content-Type"] = "application/xml",
                     ["Content-MD5"] = crypto.base64(crypto.md5(body)) } },
      "DeleteResult")
   if not res then return nil, msg, info end
   -- in quiet mode the result names only the keys that failed
   local failed = {}
   for _, e in ipairs(xml.all(res, "Error")) do
      local code = xml.text(e, "Code")
      if code ~= "NoSuchKey" then
         failed[#failed + 1] = { key = xml.text(e, "Key"), code = code,
                                 message = xml.text(e, "Message") }
      end
   end
   if #failed == 0 then return true end
   local first = failed[1]
   return self:fail(string.format(
                       "%s: %d of %d objects not deleted; first %s: %s: %s",
                       self.provider, #failed, #objects - 1,
                       tostring(first.key), tostring(first.code),
                       tostring(first.message)),
                    { kind = self.flavor.kindOfCode[first.code]
                         or "Server",
                      code = first.code, status = 200, failed = failed })
end

--- Delete everything below a prefix.
--
-- With `DeleteObjects` (AWS S3) the keys of each page of the listing
-- go in one request, up to 1000 at a time. A service without it (Cloud
-- Storage) gets one `DELETE` per object, in descending key order once
-- the listing is complete, so children go before their parents (a
-- bucket with a hierarchical namespace keeps no empty folders). A key
-- that failed is named in the message; `info.failed` lists all of them
-- as `{key, code, message}`.
-- @string bucket
-- @string prefix ends in `/`, or `""` for the whole bucket
-- @treturn ?bool `true`
-- @treturn ?string message
-- @treturn ?tab info
function Backend:deleteTree(bucket, prefix)
   checkBucket(self, bucket)
   if type(prefix) ~= "string"
      or (prefix ~= "" and prefix:sub(-1) ~= "/") then
      error(self.provider .. ": deleteTree needs a prefix ending in '/'",
            2)
   end
   local token, all = nil, {}
   repeat
      local page, msg, info = self:list(bucket, prefix, {
                                           token = token,
                                           maxKeys = M.maxBulkDelete })
      if not page then return nil, msg, info end
      local keys = {}
      for i, item in ipairs(page.items) do keys[i] = item.key end
      if not self.flavor.bulkDelete then
         table.move(keys, 1, #keys, #all + 1, all)
      elseif #keys > 0 then
         local ok
         ok, msg, info = self:deleteBatch(bucket, keys)
         if not ok then return nil, msg, info end
      end
      token = page.next
   until not token
   -- one at a time: children first
   table.sort(all, function(x, y) return x > y end)
   for _, k in ipairs(all) do
      local ok, msg, info = self:delete(bucket, k)
      if not ok then return nil, msg, info end
   end
   return true
end

-- decode a key of a listing with encoding-type=url (like
-- application/x-www-form-urlencoded: "+" is a space)
local function urlDecode(s)
   if not s then return nil end
   return util.uriDecode((s:gsub("+", " ")))
end

--- One page of a listing.
-- @string bucket
-- @string[opt] prefix
-- @tab[opt] o `delimiter`, `maxKeys` (S3 returns at most 1000),
-- `token` (the `next` of the page before)
-- @treturn ?tab `{items, prefixes, next}`; `items[i]` is `{key, size,
-- modification, etag}`, `prefixes[i]` a string, `next` the token of
-- the next page or `nil`; a truncated page without a token (a service
-- that answers in the format of ListObjects version 1) fails with kind
-- `Server` and code `BadResponse` rather than end the listing early
-- @treturn ?string message
-- @treturn ?tab info
function Backend:list(bucket, prefix, o)
   checkBucket(self, bucket)
   o = o or {}
   local query = { ["list-type"] = "2", ["encoding-type"] = "url" }
   if prefix and prefix ~= "" then query.prefix = prefix end
   if o.delimiter then query.delimiter = o.delimiter end
   if o.maxKeys then
      if math.type(o.maxKeys) ~= "integer" or o.maxKeys < 1 then
         error(self.provider .. ": maxKeys must be a positive integer", 2)
      end
      query["max-keys"] = tostring(o.maxKeys)
   end
   if o.token then query["continuation-token"] = o.token end
   local res, h, info = self:callXml({ method = "GET", bucket = bucket,
                                       query = query, idempotent = true },
                                     "ListBucketResult")
   if not res then return nil, h, info end
   local encoded = xml.text(res, "EncodingType") == "url"
   local function key(s)
      if encoded then return urlDecode(s) end
      return s
   end
   local out = { items = {}, prefixes = {} }
   for _, c in ipairs(xml.all(res, "Contents")) do
      out.items[#out.items + 1] = {
         key = key(xml.text(c, "Key")),
         size = tonumber(xml.text(c, "Size")),
         modification = util.parseIsoDate(xml.text(c, "LastModified")),
         etag = unquote(xml.text(c, "ETag")),
      }
   end
   for _, c in ipairs(xml.all(res, "CommonPrefixes")) do
      out.prefixes[#out.prefixes + 1] = key(xml.text(c, "Prefix"))
   end
   if xml.text(res, "IsTruncated") == "true" then
      out.next = xml.text(res, "NextContinuationToken")
      if not out.next or out.next == "" then
         -- going on would leave the rest out without a word, and
         -- rm{recursive} would report success
         return self:fail(self.provider .. ": truncated listing of "
                             .. bucket .. " without a continuation token",
                          { kind = "Server", code = "BadResponse",
                            status = 200, requestId = self:requestIdOf(h) })
      end
   end
   return out
end

--- Copy an object on the server, within S3 (up to 5 GiB).
--
-- A 200 with an error document that may pass is repeated.
-- @string sb source bucket
-- @string sk source key
-- @string db target bucket
-- @string dk target key
-- @treturn ?bool `true`
-- @treturn ?string message
-- @treturn ?tab info
function Backend:copy(sb, sk, db, dk)
   checkBucket(self, sb)
   checkKey(self, sk)
   checkBucket(self, db)
   checkKey(self, dk)
   local res, msg, info = self:callXml({
         method = "PUT", bucket = db, key = dk, idempotent = true,
         headers = { ["x-amz-copy-source"] = "/" .. util.uriEncode(sb)
                        .. "/" .. util.uriEncode(sk, true) } },
      "CopyObjectResult")
   if not res then return nil, msg, info end
   return true
end

--- Start a multipart upload.
-- @string bucket
-- @string key
-- @tab[opt] o `contentType`, `metadata`
-- @treturn ?tab the upload handle
-- @treturn ?string message
-- @treturn ?tab info
function Backend:mpCreate(bucket, key, o)
   checkBucket(self, bucket)
   checkKey(self, key)
   o = o or {}
   local res, hdr, info = self:callXml({
         method = "POST", bucket = bucket, key = key,
         query = { uploads = true }, headers = objectHeaders(self, o) },
      "InitiateMultipartUploadResult")
   if not res then return nil, hdr, info end
   local id = xml.text(res, "UploadId")
   if not id or id == "" then
      return self:fail(self.provider .. ": no UploadId in the response",
                       { kind = "Server", code = "BadResponse" })
   end
   -- the start by the clock of the server, see mpComplete
   return { bucket = bucket, key = key, id = id, etags = {}, sizes = {},
            started = util.parseHttpDate(hdr["date"]) }
end

local function checkHandle(self, h)
   if type(h) ~= "table" or type(h.id) ~= "string"
      or type(h.etags) ~= "table" then
      error(self.provider .. ": not an upload handle", 3)
   end
end

--- Upload one part.
-- @tab h the handle from `mpCreate`
-- @int n part number from 1 to `limits.maxParts`
-- @param src a source (or a string)
-- @func[opt] progress `function(done, total)`; `false` aborts
-- @treturn ?bool `true`
-- @treturn ?string message
-- @treturn ?tab info
function Backend:mpPart(h, n, src, progress)
   checkHandle(self, h)
   if math.type(n) ~= "integer" or n < 1 or n > self.limits.maxParts then
      error(self.provider .. ": part number must be an integer from 1 to "
               .. self.limits.maxParts, 2)
   end
   checkSource(self, src)
   local r = { method = "PUT", bucket = h.bucket, key = h.key,
               query = { partNumber = tostring(n), uploadId = h.id },
               progress = progress, idempotent = canRewind(src) }
   if type(src) == "string" then r.body = src else r.source = src end
   local status, hdr, info = self:call(r)
   if not status then return nil, hdr, info end
   -- without the ETag the part would silently drop out of the list
   -- of mpComplete
   local etag = hdr["etag"]
   if not etag or etag == "" then
      return self:fail(self.provider .. ": no ETag for part " .. n,
                       { kind = "Server", code = "BadResponse",
                         status = status,
                         requestId = self:requestIdOf(hdr) })
   end
   h.etags[n] = etag
   h.sizes = h.sizes or {}
   h.sizes[n] = type(src) == "string" and #src or src.size
   return true
end

-- whether the object of a finished upload is there, after a repeated
-- CompleteMultipartUpload answered NoSuchUpload: the answer to an
-- earlier attempt that did finish may have been lost
function Backend:confirmComplete(h, numbers)
   local total = 0
   for _, n in ipairs(numbers) do
      local size = h.sizes and h.sizes[n]
      if not size then return nil end
      total = total + size
   end
   local st = self:head(h.bucket, h.key)
   if not st or st.size ~= total then return nil end
   local md5s, etag = {}, (st.etag or ""):lower()
   for i, n in ipairs(numbers) do
      local e = unquote(h.etags[n]):lower()
      if not e:match("^" .. ("%x"):rep(32) .. "$") then
         md5s = nil
         break
      end
      md5s[i] = crypto.unhex(e)
   end
   if md5s and self.flavor.multipartEtag then
      -- the ETag of exactly these parts
      local want = crypto.hex(crypto.md5(table.concat(md5s))) .. "-"
         .. #numbers
      if etag ~= want then return nil end
   elseif not (h.started and st.modification
               and st.modification >= h.started) then
      -- without MD5 ETags (SSE-KMS): the size and a time after the
      -- start, both by the clock of the server
      return nil
   end
   return { etag = st.etag }
end

--- Finish a multipart upload.
--
-- The request is idempotent: a failure that may pass, also a 200 with
-- an error document, is repeated, as AWS recommends. When a repeat
-- answers `NoSuchUpload`, an earlier attempt may have finished with
-- its answer lost; a `HEAD` then checks for the object: its size must
-- be the sum of the parts and its ETag the multipart ETag of the
-- parts (without MD5 part ETags: a time of change after the start of
-- the upload). If so, the call succeeds with that ETag.
-- @tab h the handle from `mpCreate`
-- @treturn ?tab `{etag}`
-- @treturn ?string message
-- @treturn ?tab info
function Backend:mpComplete(h)
   checkHandle(self, h)
   local numbers = {}
   for n in pairs(h.etags) do numbers[#numbers + 1] = n end
   table.sort(numbers)
   local parts = {}
   for i, n in ipairs(numbers) do
      parts[i] = xml.node("Part", { xml.node("PartNumber", n),
                                    xml.node("ETag", h.etags[n]) })
   end
   local res, msg, info = self:callXml({
         method = "POST", bucket = h.bucket, key = h.key,
         query = { uploadId = h.id }, idempotent = true,
         headers = { ["Content-Type"] = "application/xml" },
         body = xml.write(xml.node("CompleteMultipartUpload", parts)) },
      "CompleteMultipartUploadResult")
   if not res then
      if info.code == "NoSuchUpload" then
         local done = self:confirmComplete(h, numbers)
         if done then return done end
      end
      return nil, msg, info
   end
   return { etag = unquote(xml.text(res, "ETag")) }
end

--- Abort a multipart upload and remove its parts.
--
-- A part still in flight can survive an abort, so the upload is
-- aborted again until S3 no longer knows it (at most 3 times).
-- @tab h the handle from `mpCreate`
-- @treturn ?bool `true`
-- @treturn ?string message
-- @treturn ?tab info
function Backend:mpAbort(h)
   checkHandle(self, h)
   local msg, info
   for _ = 1, 3 do
      local status
      status, msg, info = self:call({
            method = "DELETE", bucket = h.bucket, key = h.key,
            query = { uploadId = h.id }, idempotent = true })
      if not status and info.code ~= "NoSuchUpload" then
         return nil, msg, info
      end
      status, msg, info = self:call({
            method = "GET", bucket = h.bucket, key = h.key,
            query = { uploadId = h.id, ["max-parts"] = "1" },
            idempotent = true })
      if not status then
         if info.kind == "NotFound" then return true end
         return nil, msg, info
      end
   end
   return self:fail(self.provider .. ": the upload " .. h.id
                       .. " is still open",
                    { kind = "Conflict", code = "UploadStillOpen" })
end

--- A presigned URL for one object.
-- @string bucket
-- @string key
-- @tab[opt] o `expires` (seconds, default 3600, at most 7 days; more
-- raises an error), `method` (`"GET"` or `"PUT"`)
-- @treturn string the URL; no request is sent
function Backend:presign(bucket, key, o)
   checkBucket(self, bucket)
   checkKey(self, key)
   o = o or {}
   local expires = o.expires or 3600
   if math.type(expires) ~= "integer" or expires < 1
      or expires > M.maxExpires then
      error(self.provider .. ": expires must be an integer from 1 to "
               .. M.maxExpires,
            2)
   end
   local method = o.method or "GET"
   if method ~= "GET" and method ~= "PUT" then
      error(self.provider .. ": method must be \"GET\" or \"PUT\"", 2)
   end
   local base, host, path = self:locate(bucket, key)
   return M.presignUrl(self.cred, method, base, host, path, expires,
                       util.amzDate())
end

return M
