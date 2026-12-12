--- A fake S3 service in memory for the offline tests of the S3 backend.
--
-- It stands in for `lcloud.core.http`: `fake.http` is a module with
-- `new(opts)`, whose clients send every request to the fake instead of
-- the network. The fake checks each SigV4 signature (in
-- headers and in presigned URLs) with its own reference signer, the
-- payload hash and the session token, so a backend that signs wrongly
-- fails here.
--
-- It knows the requests the backend needs: PUT, GET (also ranges and
-- `If-Match`), HEAD and DELETE of objects, ListObjectsV2, CopyObject,
-- DeleteObjects, the multipart upload (create, part, complete, abort,
-- ListParts) and ListMultipartUploads. Every answer carries a `Date`;
-- `fake.skew` moves the clock of the fake. It answers in the formats of
-- AWS, with `x-amz-request-id` and quoted ETags.
--
--     local fake = fakeS3.new{keyId = ..., secret = ..., region = ...,
--                             buckets = {"bucket"}}
--     fake.requests       -- every request, in order
--     fake:inject(fn)     -- fn(req, r) answers the next request instead
--     fake:cut(n, fn)     -- the next body breaks after n bytes
--     fake:handle(req)    -- send a request (e.g. a presigned URL)
--
-- Owned by test-aws.
-- @module spec.support.fakeS3

local crypto = require("lcloud.core.crypto")
local errors = require("lcloud.core.errors")
local util = require("lcloud.core.util")
local xml = require("lcloud.core.xml")

local M = {}

M.UNSIGNED = "UNSIGNED-PAYLOAD"

----------------------------------------------------------------------
-- reference SigV4, independent of the backend

-- Percent-encoding of the fake itself, so that a fault in the encoding
-- of lcloud.core.util does not hit the backend and the fake alike:
-- everything except A-Z a-z 0-9 - . _ ~ and the characters of `keep`.
local function pct(s, keep)
   return (tostring(s):gsub("[^A-Za-z0-9%-%._~" .. (keep or "") .. "]",
                            function(c)
                               return string.format("%%%02X", c:byte())
   end))
end

local function unpct(s)
   return (s:gsub("%%(%x%x)", function(h)
                     return string.char(tonumber(h, 16))
   end))
end

local function trim(s)
   return (tostring(s):gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s+", " "))
end

--- The signing key of a day.
function M.signingKey(secret, day, region, service)
   local k = crypto.hmac("AWS4" .. secret, day)
   k = crypto.hmac(k, region)
   k = crypto.hmac(k, service or "s3")
   return crypto.hmac(k, "aws4_request")
end

--- The canonical query string of a table of decoded values.
function M.canonicalQuery(query, without)
   local names = {}
   for k in pairs(query) do
      if k ~= without then names[#names + 1] = k end
   end
   table.sort(names)
   local parts = {}
   for _, k in ipairs(names) do
      local v = query[k]
      parts[#parts + 1] = pct(k) .. "=" .. pct(v == true and "" or v)
   end
   return table.concat(parts, "&")
end

--- The signature of a request.
-- @tab t `method`, `path` (encoded, as sent), `query` (decoded
-- values), `headers` (lower-case names to values, only the signed
-- ones), `payloadHash`, `amzDate`, `region`, `secret`
-- @treturn string signature as hex
-- @treturn string signed header names
-- @treturn string canonical request
function M.signature(t)
   local names = {}
   for k in pairs(t.headers) do names[#names + 1] = k end
   table.sort(names)
   local canon = {}
   for _, k in ipairs(names) do
      canon[#canon + 1] = k .. ":" .. trim(t.headers[k]) .. "\n"
   end
   local signed = table.concat(names, ";")
   local request = table.concat({
         t.method, t.path, M.canonicalQuery(t.query, t.without),
         table.concat(canon), signed, t.payloadHash }, "\n")
   local day = t.amzDate:sub(1, 8)
   local scope = day .. "/" .. t.region .. "/s3/aws4_request"
   local toSign = "AWS4-HMAC-SHA256\n" .. t.amzDate .. "\n" .. scope
      .. "\n" .. crypto.sha256Hex(request)
   local sig = crypto.hex(crypto.hmac(
                             M.signingKey(t.secret, day, t.region),
                             toSign))
   return sig, signed, request
end

----------------------------------------------------------------------
-- URLs

local function parseQuery(qs)
   local q = {}
   for part in (qs or ""):gmatch("[^&]+") do
      local k, v = part:match("^([^=]*)=?(.*)$")
      q[unpct(k)] = unpct(v)
   end
   return q
end

--- Split a URL into scheme, host (with port), path and query string.
function M.splitUrl(url)
   local scheme, host, rest = url:match("^(%a+)://([^/?]+)(.*)$")
   if not scheme then return nil end
   local path, qs = rest:match("^([^?]*)%??(.*)$")
   if path == "" then path = "/" end
   return scheme, host, path, qs
end

----------------------------------------------------------------------
-- the fake

local Fake = {}
Fake.__index = Fake

--- Make a fake service.
-- @tab cfg `keyId`, `secret`, `region` (default `us-east-1`),
-- `sessionToken` (then required), `buckets` (list of names),
-- `minPart` (default 5 MiB), `pageSize` (default 1000)
function M.new(cfg)
   local f = setmetatable({}, Fake)
   f.keyId = cfg.keyId
   f.secret = cfg.secret
   f.region = cfg.region or "us-east-1"
   f.sessionToken = cfg.sessionToken
   f.minPart = cfg.minPart or 5 * 1024 * 1024
   f.buckets = {}
   for _, b in ipairs(cfg.buckets or {}) do
      f.buckets[b] = { objects = {}, uploads = {} }
   end
   f.requests = {}
   f.injected = {}
   f.clients = {}
   f.counter = 0
   f.chunk = 16 * 1024

   -- the stand-in for lcloud.core.http: real clients, whose single
   -- attempts go to handle
   f.http = require("spec.support.fakeclient")(f)
   return f
end

--- Answer the next request with `fn(req, r)` instead of the service.
-- `r` holds what the fake parsed (`bucket`, `key`, `query`, `method`).
-- `fn` returns `status, headers, body`, or `nil, msg, info`.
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

function Fake:requestId()
   self.counter = self.counter + 1
   return string.format("FAKE%012d", self.counter)
end

-- an S3 error response
function Fake:error(status, code, msg, method)
   local id = self:requestId()
   local headers = { ["x-amz-request-id"] = id,
                     ["content-type"] = "application/xml" }
   if method == "HEAD" then return status, headers, "" end
   return status, headers,
      '<?xml version="1.0" encoding="UTF-8"?><Error><Code>' .. code
      .. "</Code><Message>" .. xml.escape(msg or code)
      .. "</Message><RequestId>" .. id .. "</RequestId></Error>"
end

-- a 2xx response
function Fake:ok(status, headers, body)
   headers = headers or {}
   headers["x-amz-request-id"] = self:requestId()
   headers["date"] = headers["date"] or util.httpDate(self:now())
   return status, headers, body or ""
end

----------------------------------------------------------------------
-- authentication

-- the clock of the fake, moved by `skew` seconds
function Fake:now()
   return os.time() + (self.skew or 0)
end

-- the time of an X-Amz-Date such as 20251205T120000Z
function Fake:timeOf(amzDate) -- luacheck: ignore self
   return util.timegm(tonumber(amzDate:sub(1, 4)),
                      tonumber(amzDate:sub(5, 6)),
                      tonumber(amzDate:sub(7, 8)),
                      tonumber(amzDate:sub(10, 11)),
                      tonumber(amzDate:sub(12, 13)),
                      tonumber(amzDate:sub(14, 15)))
end

-- which bucket and key a request names, and how
function Fake:locate(host, path)
   local h = host:gsub(":%d+$", "")
   local bucket = h:match("^(.+)%.s3[%.%-][%w%-%.]*amazonaws%.com$")
   local style = "vhost"
   local keyPath
   if bucket then
      keyPath = path:sub(2)
   elseif self.endpointHost and h ~= self.endpointHost
      and h:sub(-#self.endpointHost - 1) == "." .. self.endpointHost then
      bucket = h:sub(1, -#self.endpointHost - 2)
      keyPath = path:sub(2)
   else
      style = "path"
      bucket, keyPath = path:match("^/([^/]*)/?(.*)$")
   end
   return bucket and unpct(bucket), unpct(keyPath or ""),
      style
end

-- check the signature in the headers; nil when fine, else the error
function Fake:checkHeaders(req, host, path, query, body)
   local headers = {}
   for k, v in pairs(req.headers or {}) do
      if v ~= false and v ~= nil then headers[k:lower()] = tostring(v) end
   end
   local auth = headers["authorization"]
   if not auth then
      return { 403, "AccessDenied", "Anonymous access is not allowed" }
   end
   local keyId, day, region, signed, sig = auth:match(
      "^AWS4%-HMAC%-SHA256 Credential=([^/]+)/(%d+)/([^/]+)/s3/"
         .. "aws4_request, ?SignedHeaders=([^,]+), ?Signature=(%x+)$")
   if not keyId then
      return { 400, "AuthorizationHeaderMalformed", "bad header: " .. auth }
   end
   if keyId ~= self.keyId then
      return { 403, "InvalidAccessKeyId", "The AWS Access Key Id you"
                  .. " provided does not exist in our records." }
   end
   if region ~= self.region then
      return { 400, "AuthorizationHeaderMalformed", "the region '"
                  .. region .. "' is wrong; expecting '" .. self.region
                  .. "'" }
   end
   local amzDate = headers["x-amz-date"]
   if not amzDate or amzDate:sub(1, 8) ~= day then
      return { 403, "AccessDenied", "x-amz-date missing or not of the"
                  .. " credential's day" }
   end
   local hash = headers["x-amz-content-sha256"]
   if not hash then
      return { 400, "InvalidRequest", "missing x-amz-content-sha256" }
   end
   if hash ~= M.UNSIGNED and hash ~= crypto.sha256Hex(body or "") then
      return { 400, "XAmzContentSHA256Mismatch",
               "The provided 'x-amz-content-sha256' header does not"
                  .. " match what was computed." }
   end
   if self.sessionToken
      and headers["x-amz-security-token"] ~= self.sessionToken then
      return { 403, "InvalidToken", "The provided token is malformed or"
                  .. " otherwise invalid." }
   end
   -- every x-amz-* header, host and content-type must be signed
   local set = {}
   for name in signed:gmatch("[^;]+") do set[name] = true end
   if not set.host then
      return { 403, "AccessDenied", "host is not signed" }
   end
   for k in pairs(headers) do
      if (k:match("^x%-amz%-") or k == "content-type"
          or k == "content-md5") and not set[k] then
         return { 403, "AccessDenied", "header " .. k .. " is not signed" }
      end
   end
   local signedHeaders = {}
   for name in pairs(set) do
      if name == "host" then
         signedHeaders.host = host
      elseif headers[name] then
         signedHeaders[name] = headers[name]
      else
         return { 403, "AccessDenied", "signed header " .. name
                     .. " is missing" }
      end
   end
   local want = M.signature({
         method = req.method or "GET", path = path, query = query,
         headers = signedHeaders, payloadHash = hash, amzDate = amzDate,
         region = region, secret = self.secret })
   if want ~= sig then
      return { 403, "SignatureDoesNotMatch", "The request signature we"
                  .. " calculated does not match the signature you"
                  .. " provided. Check your key and signing method." }
   end
   if math.abs(self:timeOf(amzDate) - os.time()) > 900 then
      return { 403, "RequestTimeTooSkewed", "The difference between the"
                  .. " request time and the current time is too large." }
   end
   self.lastSigned = signed
end

-- check a presigned URL; nil when fine, else the error
function Fake:checkPresigned(req, host, path, query)
   if query["X-Amz-Algorithm"] ~= "AWS4-HMAC-SHA256" then
      return { 400, "AuthorizationQueryParametersError",
               "X-Amz-Algorithm must be AWS4-HMAC-SHA256" }
   end
   local keyId, day, region = (query["X-Amz-Credential"] or ""):match(
      "^([^/]+)/(%d+)/([^/]+)/s3/aws4_request$")
   if keyId ~= self.keyId then
      return { 403, "InvalidAccessKeyId", "unknown key id" }
   end
   local amzDate = query["X-Amz-Date"] or ""
   if amzDate:sub(1, 8) ~= day or region ~= self.region then
      return { 400, "AuthorizationQueryParametersError",
               "bad credential scope" }
   end
   local expires = tonumber(query["X-Amz-Expires"])
   if not expires or expires < 1 or expires > 604800 then
      return { 400, "AuthorizationQueryParametersError",
               "X-Amz-Expires must be between 1 and 604800" }
   end
   if self:now() > self:timeOf(amzDate) + expires then
      return { 403, "AccessDenied", "Request has expired" }
   end
   if self.sessionToken
      and query["X-Amz-Security-Token"] ~= self.sessionToken then
      return { 403, "InvalidToken", "token missing" }
   end
   local signedHeaders = {}
   for name in (query["X-Amz-SignedHeaders"] or ""):gmatch("[^;]+") do
      if name == "host" then
         signedHeaders.host = host
      else
         local v
         for k, hv in pairs(req.headers or {}) do
            if k:lower() == name then v = hv end
         end
         if not v then
            return { 403, "AccessDenied", "signed header missing" }
         end
         signedHeaders[name] = v
      end
   end
   if not signedHeaders.host then
      return { 403, "AccessDenied", "host is not signed" }
   end
   local want = M.signature({
         method = req.method or "GET", path = path, query = query,
         without = "X-Amz-Signature", headers = signedHeaders,
         payloadHash = M.UNSIGNED, amzDate = amzDate, region = region,
         secret = self.secret })
   if want ~= query["X-Amz-Signature"] then
      return { 403, "SignatureDoesNotMatch", "The request signature we"
                  .. " calculated does not match the signature you"
                  .. " provided." }
   end
end

----------------------------------------------------------------------
-- objects

local function etagOf(data)
   return crypto.hex(crypto.md5(data))
end

local function objectHeaders(o, size)
   local h = {
      ["etag"] = '"' .. o.etag .. '"',
      ["last-modified"] = util.httpDate(o.mtime),
      ["content-type"] = o.contentType,
      ["content-length"] = tostring(size or #o.data),
      ["accept-ranges"] = "bytes",
   }
   for k, v in pairs(o.metadata) do h["x-amz-meta-" .. k] = v end
   return h
end

local function metadataOf(headers)
   local meta = {}
   for k, v in pairs(headers) do
      local name = k:lower():match("^x%-amz%-meta%-(.+)$")
      if name then meta[name] = v end
   end
   return meta
end

local function headerOf(headers, name)
   for k, v in pairs(headers or {}) do
      if v and k:lower() == name then return v end
   end
end

-- the list of ListObjectsV2
function Fake:listObjects(bucket, q)
   local prefix = q.prefix or ""
   local delim = q.delimiter
   local maxKeys = tonumber(q["max-keys"] or "1000")
   local encode = q["encoding-type"] == "url"
   local after = q["continuation-token"]
   if after then
      after = after:match("^tok/(.*)=$")
      if not after then
         return self:error(400, "InvalidArgument",
                           "The continuation token provided is"
                              .. " incorrect")
      end
      after = unpct(after)
   end
   after = after or q["start-after"]
   local keys = {}
   for k in pairs(bucket.objects) do
      if k:sub(1, #prefix) == prefix then keys[#keys + 1] = k end
   end
   table.sort(keys)
   -- entries in order: objects and common prefixes
   local entries, seen = {}, {}
   for _, k in ipairs(keys) do
      local rest = k:sub(#prefix + 1)
      local cut = delim and delim ~= "" and rest:find(delim, 1, true)
      if cut then
         local p = prefix .. rest:sub(1, cut + #delim - 1)
         if not seen[p] then
            seen[p] = true
            entries[#entries + 1] = { prefix = p }
         end
      else
         entries[#entries + 1] = { key = k }
      end
   end
   -- as S3 and GCS do it (measured): a space as "+", "+" as "%2B"
   local function enc(s)
      return encode and (pct(s, "/ "):gsub(" ", "+")) or s
   end
   local out, count, last = {}, 0, nil
   local truncated = false
   for _, e in ipairs(entries) do
      local name = e.key or e.prefix
      if not after or name > after then
         if count >= maxKeys then
            truncated = true
            break
         end
         count = count + 1
         last = name
         if e.key then
            local o = bucket.objects[e.key]
            out[#out + 1] = xml.node("Contents", {
                  xml.node("Key", enc(e.key)),
                  xml.node("LastModified", util.isoDate(o.mtime)
                              :gsub("Z$", ".000Z")),
                  xml.node("ETag", '"' .. o.etag .. '"'),
                  xml.node("Size", #o.data),
                  xml.node("StorageClass", "STANDARD") })
         else
            out[#out + 1] = xml.node("CommonPrefixes", {
                  xml.node("Prefix", enc(e.prefix)) })
         end
      end
   end
   local kids = {
      xml.node("Name", q.bucketName),
      xml.node("Prefix", enc(prefix)),
      xml.node("KeyCount", count),
      xml.node("MaxKeys", maxKeys),
      xml.node("IsTruncated", truncated and "true" or "false"),
   }
   if delim then kids[#kids + 1] = xml.node("Delimiter", enc(delim)) end
   if encode then kids[#kids + 1] = xml.node("EncodingType", "url") end
   if truncated then
      -- an opaque token with characters that need encoding
      kids[#kids + 1] = xml.node("NextContinuationToken",
                                 "tok/" .. pct(last) .. "=")
   end
   for _, n in ipairs(out) do kids[#kids + 1] = n end
   return self:ok(200, { ["content-type"] = "application/xml" },
                  xml.write(xml.node("ListBucketResult", kids), true))
end

-- DeleteObjects: the keys of the body go; in quiet mode the answer
-- names only the keys that failed. `fake.deleteErrors` maps a key to
-- the code of a failure for it.
function Fake:deleteObjects(bucket, headers, body)
   if self.noBulkDelete then
      return self:error(501, "NotImplemented", "A header or query you"
                           .. " provided implies functionality that is"
                           .. " not implemented.")
   end
   local md5 = headerOf(headers, "content-md5")
   if not md5 then
      return self:error(400, "InvalidRequest", "Missing required header"
                           .. " for this request: Content-MD5")
   end
   if md5 ~= crypto.base64(crypto.md5(body or "")) then
      return self:error(400, "BadDigest", "The Content-MD5 you specified"
                           .. " did not match what we received.")
   end
   local doc = xml.parse(body or "")
   local del = doc and xml.find(doc, "Delete")
   local objects = xml.all(del, "Object")
   if not del or #objects == 0 or #objects > 1000 then
      return self:error(400, "MalformedXML", "The XML you provided was"
                           .. " not well-formed")
   end
   local quiet = xml.text(del, "Quiet") == "true"
   local out = {}
   for _, obj in ipairs(objects) do
      local key = xml.text(obj, "Key")
      local code = (self.deleteErrors or {})[key]
      if code then
         out[#out + 1] = xml.node("Error", {
               xml.node("Key", key), xml.node("Code", code),
               xml.node("Message", "message of " .. code) })
      else
         bucket.objects[key] = nil
         if not quiet then
            out[#out + 1] = xml.node("Deleted", { xml.node("Key", key) })
         end
      end
   end
   return self:ok(200, { ["content-type"] = "application/xml" },
                  xml.write(xml.node("DeleteResult", out), true))
end

function Fake:route(r, req, body)
   local q, method = r.query, r.method
   local bucket = self.buckets[r.bucket or ""]
   if not bucket then
      return self:error(404, "NoSuchBucket",
                        "The specified bucket does not exist", method)
   end
   local key = r.key
   local headers = req.headers or {}

   if key == "" then
      if method == "GET" and q["list-type"] == "2" then
         q.bucketName = r.bucket
         return self:listObjects(bucket, q)
      elseif method == "GET" and q.uploads then
         local ups = {}
         for id, u in pairs(bucket.uploads) do
            if u.key:sub(1, #(q.prefix or "")) == (q.prefix or "") then
               ups[#ups + 1] = xml.node("Upload", {
                     xml.node("Key", u.key), xml.node("UploadId", id) })
            end
         end
         return self:ok(200, {}, xml.write(xml.node(
            "ListMultipartUploadsResult", ups), true))
      elseif method == "HEAD" then
         return self:ok(200, {}, "")
      elseif method == "POST" and q.delete then
         return self:deleteObjects(bucket, headers, body)
      end
      return self:error(400, "InvalidRequest", "not supported by the fake",
                        method)
   end

   local o = bucket.objects[key]
   local uploadId = q.uploadId

   if method == "PUT" and uploadId then
      local u = bucket.uploads[uploadId]
      if not u or u.key ~= key then
         return self:error(404, "NoSuchUpload", "The specified upload does"
                              .. " not exist.")
      end
      local n = tonumber(q.partNumber)
      if not n or n < 1 or n > 10000 then
         return self:error(400, "InvalidArgument", "Part number must be"
                              .. " an integer between 1 and 10000")
      end
      u.parts[n] = { data = body, etag = etagOf(body) }
      return self:ok(200, { etag = '"' .. u.parts[n].etag .. '"' })
   elseif method == "PUT" then
      local src = headerOf(headers, "x-amz-copy-source")
      local data, ctype, meta
      if src then
         -- S3 wants the source URL-encoded
         if src:find("[^A-Za-z0-9%-%._~/%%]") then
            return self:error(400, "InvalidArgument", "Invalid copy source"
                                 .. " encoding")
         end
         local sb, sk = unpct(src):match("^/?([^/]+)/(.*)$")
         local from = self.buckets[sb or ""]
         if not from then
            return self:error(404, "NoSuchBucket", "The specified bucket"
                                 .. " does not exist")
         end
         local so = from.objects[sk]
         if not so then
            return self:error(404, "NoSuchKey", "The specified key does"
                                 .. " not exist.")
         end
         data, ctype, meta = so.data, so.contentType, so.metadata
      else
         data = body
         ctype = headerOf(headers, "content-type")
            or "binary/octet-stream"
         meta = metadataOf(headers)
      end
      local obj = { data = data, etag = etagOf(data), contentType = ctype,
                    metadata = meta, mtime = os.time() }
      bucket.objects[key] = obj
      if src then
         return self:ok(200, { ["content-type"] = "application/xml" },
                        xml.write(xml.node("CopyObjectResult", {
                                    xml.node("LastModified",
                                             util.isoDate(obj.mtime)),
                                    xml.node("ETag", '"' .. obj.etag
                                                .. '"') }), true))
      end
      return self:ok(200, { etag = '"' .. obj.etag .. '"' })
   elseif method == "POST" and q.uploads then
      local id = "up." .. crypto.hex(crypto.random(8)) .. "/+="
      bucket.uploads[id] = {
         key = key, parts = {},
         contentType = headerOf(headers, "content-type")
            or "binary/octet-stream",
         metadata = metadataOf(headers) }
      return self:ok(200, { ["content-type"] = "application/xml" },
                     xml.write(xml.node("InitiateMultipartUploadResult", {
                                 xml.node("Bucket", r.bucket),
                                 xml.node("Key", key),
                                 xml.node("UploadId", id) }), true))
   elseif method == "POST" and uploadId then
      local u = bucket.uploads[uploadId]
      if not u or u.key ~= key then
         return self:error(404, "NoSuchUpload", "The specified upload does"
                              .. " not exist.")
      end
      local doc = xml.parse(body or "")
      local parts = xml.all(doc and xml.find(doc,
                                             "CompleteMultipartUpload"),
                            "Part")
      if #parts == 0 then
         return self:error(400, "MalformedXML", "The XML you provided was"
                              .. " not well-formed")
      end
      local data, md5s, prev = {}, {}, 0
      for i, p in ipairs(parts) do
         local n = tonumber(xml.text(p, "PartNumber"))
         local tag = (xml.text(p, "ETag") or ""):gsub('"', "")
         local part = u.parts[n or -1]
         if not part or part.etag ~= tag then
            return self:error(400, "InvalidPart", "One or more of the"
                                 .. " specified parts could not be found.")
         end
         if n <= prev then
            return self:error(400, "InvalidPartOrder", "The list of parts"
                                 .. " was not in ascending order.")
         end
         if i < #parts and #part.data < self.minPart then
            return self:error(400, "EntityTooSmall", "Your proposed"
                                 .. " upload is smaller than the minimum"
                                 .. " allowed size")
         end
         prev = n
         data[#data + 1] = part.data
         md5s[#md5s + 1] = crypto.md5(part.data)
      end
      local all = table.concat(data)
      local obj = { data = all, contentType = u.contentType,
                    metadata = u.metadata, mtime = os.time(),
                    etag = crypto.hex(crypto.md5(table.concat(md5s)))
                       .. "-" .. #parts }
      bucket.objects[key] = obj
      bucket.uploads[uploadId] = nil
      return self:ok(200, { ["content-type"] = "application/xml" },
                     xml.write(xml.node("CompleteMultipartUploadResult", {
                                 xml.node("Bucket", r.bucket),
                                 xml.node("Key", key),
                                 xml.node("ETag", '"' .. obj.etag .. '"')
                     }), true))
   elseif method == "DELETE" and uploadId then
      if not bucket.uploads[uploadId] then
         return self:error(404, "NoSuchUpload", "The specified upload does"
                              .. " not exist.")
      end
      bucket.uploads[uploadId] = nil
      return self:ok(204)
   elseif method == "DELETE" then
      bucket.objects[key] = nil
      return self:ok(204)
   elseif method == "GET" and uploadId then
      local u = bucket.uploads[uploadId]
      if not u then
         return self:error(404, "NoSuchUpload", "The specified upload does"
                              .. " not exist.")
      end
      local kids = {}
      for n, p in pairs(u.parts) do
         kids[#kids + 1] = xml.node("Part", {
               xml.node("PartNumber", n), xml.node("ETag", p.etag),
               xml.node("Size", #p.data) })
      end
      return self:ok(200, {}, xml.write(xml.node("ListPartsResult", kids),
                                        true))
   elseif method == "GET" or method == "HEAD" then
      if not o then
         return self:error(404, "NoSuchKey", "The specified key does not"
                              .. " exist.", method)
      end
      local match = headerOf(headers, "if-match")
      if match and match ~= "*" and match ~= '"' .. o.etag .. '"'
         and match ~= o.etag then
         return self:error(412, "PreconditionFailed", "At least one of"
                              .. " the pre-conditions you specified did"
                              .. " not hold", method)
      end
      local range = headerOf(headers, "range")
      if range and method == "GET" then
         local a, b = range:match("^bytes=(%d+)%-(%d*)$")
         a = tonumber(a)
         b = tonumber(b) or #o.data - 1
         if not a or a >= #o.data or b < a then
            return self:error(416, "InvalidRange", "The requested range is"
                                 .. " not satisfiable")
         end
         b = math.min(b, #o.data - 1)
         local h = objectHeaders(o, b - a + 1)
         h["content-range"] = string.format("bytes %d-%d/%d", a, b,
                                            #o.data)
         return self:ok(206, h, o.data:sub(a + 1, b + 1))
      end
      return self:ok(200, objectHeaders(o),
                     method == "GET" and o.data or "")
   end
   return self:error(405, "MethodNotAllowed", "The specified method is not"
                        .. " allowed against this resource.", method)
end

-- false instead of nil in front of a failure
local function failed(_, msg, info) return false, msg, info end

-- read the body from a string or a source, with progress; false, msg,
-- info on an abort or a local failure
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

--- Send a request to the fake, as `client:request` would.
-- @tab req the request, as for `lcloud.core.http`
-- @tab[opt] opts the options of the client
-- @return status, headers, body; or nil, msg, info
function Fake:handle(req, opts)
   opts = opts or {}
   local provider = opts.provider or "lcloud"
   assert(type(req) == "table" and type(req.url) == "string",
          "request needs a url")
   assert(not (req.body and req.source), "request has body and source")
   local method = req.method or "GET"
   local scheme, host, path, qs = M.splitUrl(req.url)
   assert(scheme, "bad url: " .. req.url)
   local query = parseQuery(qs)
   local bucket, key, style = self:locate(host, path)
   local r = { method = method, url = req.url, scheme = scheme,
               host = host, path = path, query = query, bucket = bucket,
               key = key, style = style, headers = {},
               idempotent = req.idempotent, hasSource = req.source ~= nil,
               hasSink = req.sink ~= nil, opts = opts }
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
   else
      local bad
      if query["X-Amz-Signature"] then
         bad = self:checkPresigned(req, host, path, query)
      else
         bad = self:checkHeaders(req, host, path, query, body)
      end
      if bad then
         status, headers, resp = self:error(bad[1], bad[2], bad[3], method)
      else
         status, headers, resp = self:route(r, req, body)
      end
   end
   r.status = status
   -- what core.http does once the headers of a success are complete
   if status >= 200 and status < 300 and req.onHeaders then
      local ok, hmsg, hinfo = req.onHeaders(status, headers)
      if ok == nil and hmsg ~= nil then return nil, hmsg, hinfo end
   end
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
