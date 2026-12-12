--- Cloud storage for Lua: AWS S3, Azure Blob Storage and Google Cloud
-- Storage behind one API.
--
--     local lcloud = require("lcloud")
--     local fs = lcloud.new({ timeout = 30 })
--     assert(fs:auth("s3"))       -- credentials from the environment
--     local ok, err, info = fs:upload("data.csv", "s3://bucket/in/")
--     if not ok then print(err, info.kind) end
--
-- URIs have the form `scheme://bucket/key`; the schemes are `s3`,
-- `az` (Azure; the bucket is the container) and `gs`. A URI that ends
-- in `/`, or names only the bucket, names a "directory". Where a
-- function takes a URI, a `lcloud.path.CloudPath` works too.
--
-- Misuse of the API raises `error()`. A failure of the service, the
-- network or a local file returns `nil, errmsg, info`; see
-- @{04-error-handling.md|Error handling} for the `info` table. Scripts
-- test `info.kind`.
--
-- **Options.** Many functions take an optional last argument `opts`:
-- a table with named fields, listed below as `opts.name`. Every field
-- has a default, so a field or the whole table can be left out; a
-- value that is not a table, a field the function does not know, or a
-- field of the wrong type raises an error. So does a CR, LF or NUL in
-- `contentType` or `metadata`, since they go into HTTP headers.
--
--     fs:upload("data.csv", "s3://bucket/in/")             -- defaults
--     fs:upload("data.csv", "s3://bucket/in/", {
--        contentType = "text/csv",
--        progress = function(done, total) print(done, total) end,
--     })
--
-- Several accounts of one provider need several `fs` objects, one per
-- account. `fs:path` wraps a URI in a `lcloud.path.CloudPath`.
-- @module lcloud

local errors = require("lcloud.core.errors")
local stream = require("lcloud.core.stream")
local util = require("lcloud.core.util")
local pathmod = require("lcloud.path")

local lcloud = {}

--- Version of the module.
lcloud._VERSION = "lcloud 1.0.0"

--- URI schemes and the provider each one selects.
-- @table schemes
lcloud.schemes = { s3 = "s3", az = "azure", gs = "gcs" }

--- Providers and the module of their backend.
-- @table backends
lcloud.backends = {
   s3 = "lcloud.backend.s3",
   azure = "lcloud.backend.azure",
   gcs = "lcloud.backend.gcs",
}

--- Defaults of `lcloud.new`.
-- @table defaults
-- @field timeout seconds without progress before a transfer fails (60)
-- @field retries repeats of a failed idempotent request, and resumes of
-- a download that breaks off (3)
-- @field chunkSize part size of multipart uploads in bytes (8 MiB);
-- the backend's `limits.minPart` raises it where needed
-- @field maxReadBytes the most bytes `fs:read` returns (100 MiB)
lcloud.defaults = {
   timeout = 60,
   retries = 3,
   chunkSize = 8 * 1024 * 1024,
   maxReadBytes = 100 * 1024 * 1024,
}

-- the methods every backend object has
local backendMethods = {
   "head", "get", "put", "delete", "list", "copy", "mpCreate", "mpPart",
   "mpComplete", "mpAbort", "presign",
}
local limitFields = { "minPart", "maxPart", "maxParts", "maxSinglePut" }

-- a few content types by file suffix
local contentTypes = {
   csv = "text/csv", txt = "text/plain", json = "application/json",
   xml = "application/xml", html = "text/html", htm = "text/html",
   zip = "application/zip", gz = "application/gzip",
   pdf = "application/pdf", png = "image/png", jpg = "image/jpeg",
   jpeg = "image/jpeg", lua = "text/plain", parquet =
      "application/vnd.apache.parquet",
}

local function guessContentType(name)
   local ext = name:match("%.([%w]+)$")
   return ext and contentTypes[ext:lower()] or "application/octet-stream"
end

-- the last component of a local path, where "/" and "\\" separate
local function basename(p)
   return p:match("([^/\\]+)[/\\]*$") or p
end

-- the last component of a key, where only "/" separates
local function keyBasename(key)
   return key:match("([^/]+)/*$") or key
end

local function isDirKey(key)
   return key == "" or key:sub(-1) == "/"
end

-- the prefix of everything below a key
local function dirPrefix(key)
   if isDirKey(key) then return key end
   return key .. "/"
end

-- the fields each function accepts in opts, with their types; the
-- ranges of numbers are checked where they are used
local optFields = {
   ["lcloud.new"] = { proxy = "string", caInfo = "string",
                      timeout = "number", retries = "number",
                      chunkSize = "number", maxReadBytes = "number" },
   ls = { recursive = "boolean" },
   read = { offset = "number", length = "number", maxBytes = "number",
            progress = "function" },
   write = { contentType = "string", metadata = "table",
             progress = "function", chunkSize = "number" },
   download = { progress = "function" },
   copy = { progress = "function" },
   rm = { recursive = "boolean" },
   presign = { expires = "number", method = "string" },
}
optFields.upload = optFields.write

-- a CR, LF or NUL would end a header line early
local function checkHeaderText(who, what, s)
   if s:find("[\r\n\0]") then
      error(who .. ": " .. what .. " has a CR, LF or NUL", 4)
   end
end

-- opts of the function `name`, or {}; raises an error at the caller of
-- that function for a value that is not a table, an unknown field or a
-- field of the wrong type
local function checkOpts(opts, name)
   if opts == nil then return {} end
   if type(opts) ~= "table" then
      error(name .. ": options must be a table", 3)
   end
   local known = optFields[name]
   for k, v in pairs(opts) do
      local t = known[k]
      if not t then
         error(name .. ": unknown option '" .. tostring(k) .. "'", 3)
      end
      if type(v) ~= t then
         error(string.format("%s: option '%s' must be a %s, not a %s",
                             name, k, t, type(v)), 3)
      end
   end
   -- content type and metadata go into headers
   if opts.contentType then
      checkHeaderText(name, "contentType", opts.contentType)
   end
   for k, v in pairs(opts.metadata or {}) do
      if type(k) ~= "string" or k == "" then
         error(name .. ": metadata names must be non-empty strings", 3)
      end
      -- the rule of core.http for header names, checked here so that
      -- the error points at the caller
      if k:find("[\0-\32\127:]") then
         error(name .. ": metadata name " .. string.format("%q", k)
                  .. " has a control character, a space or ':'", 3)
      end
      if type(v) ~= "string" and type(v) ~= "number" then
         error(name .. ": metadata '" .. k .. "' must be a string or a"
                  .. " number", 3)
      end
      checkHeaderText(name, "metadata '" .. k .. "'", k .. "=" .. v)
   end
   return opts
end

-- `v` as an integer when it is a whole number of at least `min`, or
-- nil when it is nil; anything else raises an error at the caller of
-- the function that checks its options
local function checkCount(who, name, v, min)
   if v == nil then return nil end
   local n = type(v) == "number" and math.tointeger(v)
   if not n or n < min then
      error(string.format("%s: %s must be a whole number >= %d", who,
                          name, min), 3)
   end
   return n
end

local Fs = {}
Fs.__index = Fs

--- Make a new `fs` object.
-- A field of the wrong type or out of range raises an error.
-- @tab[opt] opts
-- @string[opt] opts.proxy proxy URL; without it, curl reads
-- `http_proxy`, `https_proxy` and `no_proxy`
-- @string[opt] opts.caInfo CA bundle file for TLS; without it,
-- `CURL_CA_INFO` or `CURL_CA_BUNDLE`, else the bundle of curl or of
-- the system (see @{02-credentials.md|Credentials})
-- @int[opt] opts.timeout seconds without progress before a transfer
-- fails, at least 1; see `defaults`
-- @int[opt] opts.retries repeats of a failed idempotent request, and
-- resumes of a download that breaks off (see `Fs:download`), at least
-- 0; see `defaults`
-- @int[opt] opts.chunkSize part size of multipart uploads in bytes;
-- see `defaults`
-- @int[opt] opts.maxReadBytes the most bytes `fs:read` returns; see
-- `defaults`
-- @treturn Fs the `fs` object
function lcloud.new(opts)
   local who = "lcloud.new"
   opts = checkOpts(opts, who)
   local d = lcloud.defaults
   local fs = setmetatable({}, Fs)
   fs.opts = {
      proxy = opts.proxy,
      caInfo = opts.caInfo,
      timeout = checkCount(who, "timeout", opts.timeout or d.timeout, 1),
      retries = checkCount(who, "retries", opts.retries or d.retries, 0),
   }
   fs.chunkSize = checkCount(who, "chunkSize",
                             opts.chunkSize or d.chunkSize, 1)
   fs.maxReadBytes = checkCount(who, "maxReadBytes",
                                opts.maxReadBytes or d.maxReadBytes, 0)
   fs.backends = {}
   return fs
end

--- The `fs` object.
--
-- `lcloud.new` makes it; every method takes URIs of the providers
-- that `fs:auth` was called for. Each method returns its result, or
-- `nil, errmsg, info` on a failure of the service, the network or a
-- local file.
-- @type Fs

--- Set the credentials of a provider.
--
-- `cfg` goes unchanged to the backend; its fields are described in
-- @{02-credentials.md|Credentials}. Without `cfg`, the backend reads
-- these environment variables:
--
-- * `s3`: `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, optionally
--   `AWS_SESSION_TOKEN`, `AWS_REGION` (or `AWS_DEFAULT_REGION`) and
--   `AWS_ENDPOINT_URL_S3` (or `AWS_ENDPOINT_URL`)
-- * `azure`: `AZURE_STORAGE_CONNECTION_STRING`, or else
--   `AZURE_TENANT_ID`, `AZURE_CLIENT_ID`, `AZURE_CLIENT_SECRET` and
--   `AZURE_STORAGE_ACCOUNT` (service principal)
-- * `gcs`: `GCS_HMAC_ACCESS_ID` and `GCS_HMAC_SECRET` (HMAC key)
--
-- Without `cfg` and without these variables, the result is a failure
-- of kind `Auth` and code `NoCredentials`. A `cfg` with wrong fields
-- raises an error at the call of `fs:auth`. A second call for the same
-- provider replaces the credentials.
-- @string provider `"s3"`, `"azure"` or `"gcs"`
-- @tab[opt] cfg the credentials and settings
-- @treturn ?bool `true`
-- @treturn ?string message
-- @treturn ?tab info
function Fs:auth(provider, cfg)
   local modname = lcloud.backends[provider]
   if not modname then
      error("unknown provider '" .. tostring(provider) .. "'", 2)
   end
   if cfg ~= nil and type(cfg) ~= "table" then
      error("auth: cfg must be a table", 2)
   end
   local ok, mod = pcall(require, modname)
   if not ok then
      error("backend for '" .. provider .. "' is not available: "
               .. tostring(mod), 2)
   end
   -- a misuse that the backend finds is reported at our caller: run
   -- through pcall, an error raised for the caller of mod.new carries
   -- no position, so it gets ours; any other error stays as it is
   local cok, b, msg, info = pcall(mod.new, cfg, util.copy(self.opts))
   if not cok then
      if type(b) == "string" and not b:find("^.-:%d+: ") then
         error(b, 2)
      end
      error(b, 0)
   end
   if not b then return nil, msg, info end
   for _, m in ipairs(backendMethods) do
      if type(b[m]) ~= "function" then
         error("backend '" .. provider .. "' lacks " .. m, 2)
      end
   end
   for _, f in ipairs(limitFields) do
      if type(b.limits) ~= "table" or type(b.limits[f]) ~= "number" then
         error("backend '" .. provider .. "' lacks limits." .. f, 2)
      end
   end
   self.backends[provider] = b
   return true
end

-- the URI of a string or a CloudPath; anything else stays as it is
local function asUri(u)
   if getmetatable(u) == pathmod.CloudPath then return u:uri() end
   return u
end

-- internal, not part of the API: backend, bucket, key and provider of
-- a URI
function Fs:resolve(uri, level)
   level = (level or 2) + 1
   if not pathmod.isUri(uri) then
      error("not a cloud URI: '" .. tostring(uri) .. "'", level)
   end
   local scheme, bucket, key = pathmod.parse(uri)
   local provider = lcloud.schemes[scheme]
   if not provider then
      error("unknown scheme '" .. scheme .. "'", level)
   end
   local b = self.backends[provider]
   if not b then
      error("no credentials for '" .. provider .. "'; call fs:auth('"
               .. provider .. "') first", level)
   end
   -- a bucket name the backend refuses (e.g. one that would change
   -- the host name of S3) is a misuse of our caller
   local bmsg = b.bucketError and b:bucketError(bucket)
   if bmsg then error(bmsg, level) end
   return b, bucket, key, provider
end

-- an entry of ls and glob; a "directory" keeps the trailing slash of
-- its key in the URI
local function entry(scheme, bucket, key, item, mode)
   return {
      uri = scheme .. "://" .. bucket .. "/" .. key,
      key = key,
      name = keyBasename(key),
      size = item and item.size or 0,
      modification = item and item.modification,
      etag = item and item.etag,
      mode = mode,
   }
end

-- one page after the other; calls fn(item, isPrefix) for each entry
local function listAll(b, bucket, prefix, delimiter, fn)
   local token
   repeat
      local r, msg, info = b:list(bucket, prefix,
                                  { delimiter = delimiter, token = token })
      if not r then return nil, msg, info end
      for _, item in ipairs(r.items or {}) do fn(item, false) end
      for _, p in ipairs(r.prefixes or {}) do fn(p, true) end
      token = r.next
   until not token
   return true
end

--- Whether an object or a "directory" exists.
-- A "directory" is a prefix with objects below it, or a real folder of
-- an Azure account with a hierarchical namespace, also an empty one.
-- For a bucket URI, whether the bucket exists.
-- @string uri
-- @treturn ?bool `true` or `false`
-- @treturn ?string message
-- @treturn ?tab info
function Fs:exists(uri)
   uri = asUri(uri)
   local b, bucket, key = self:resolve(uri)
   if not isDirKey(key) then
      local st, msg, info = b:head(bucket, key)
      if st then return true end
      if info.kind ~= "NotFound" then return nil, msg, info end
   end
   local r, msg, info = b:list(bucket, dirPrefix(key),
                               { delimiter = "/", maxKeys = 1 })
   if not r then
      if info.kind == "NotFound" then return false end
      return nil, msg, info
   end
   -- the listing of a bucket works when the bucket exists, also when
   -- it is empty
   if key == "" then return true end
   -- a page may be empty when the backend filtered out real folders
   -- (Azure with hierarchical namespace); more pages still mean entries
   if #(r.items or {}) > 0 or #(r.prefixes or {}) > 0 or r.next ~= nil then
      return true
   end
   -- an empty real folder, named with a trailing slash
   if isDirKey(key) then
      local st, hmsg, hinfo = b:head(bucket, key:sub(1, -2))
      if st then return st.directory == true end
      if hinfo.kind ~= "NotFound" then return nil, hmsg, hinfo end
   end
   return false
end

--- Attributes of an object, named as in `lfs.attributes`.
-- A prefix with objects below it, or a real folder of a storage with
-- a hierarchical namespace, gives `mode = "directory"`.
-- A missing object fails with kind `NotFound`.
-- @string uri
-- @treturn ?tab `{size, modification, mode, etag, contentType,
-- metadata}`; `modification` is UTC seconds as from `os.time()`,
-- `mode` is `"file"` or `"directory"`, `metadata` has lower-case names
-- without the provider's prefix; a "directory" has only `size = 0`,
-- `mode`, `metadata = {}` and, for a real folder, `modification`
-- @treturn ?string message
-- @treturn ?tab info
function Fs:stat(uri)
   uri = asUri(uri)
   local b, bucket, key, provider = self:resolve(uri)
   local msg, info
   if not isDirKey(key) then
      local st
      st, msg, info = b:head(bucket, key)
      if st and st.directory then
         return { size = 0, modification = st.modification,
                  mode = "directory", metadata = {} }
      end
      if st then
         return {
            size = st.size, modification = st.modification, mode = "file",
            etag = st.etag, contentType = st.contentType,
            metadata = st.metadata or {},
         }
      end
      if info.kind ~= "NotFound" then return nil, msg, info end
   end
   local r, lmsg, linfo = b:list(bucket, dirPrefix(key),
                                 { delimiter = "/", maxKeys = 1 })
   if not r then return nil, lmsg, linfo end
   if #(r.items or {}) > 0 or #(r.prefixes or {}) > 0 or r.next
      or key == "" then
      return { size = 0, mode = "directory", metadata = {} }
   end
   -- an empty real folder, named with a trailing slash
   if isDirKey(key) then
      local st, hmsg, hinfo = b:head(bucket, key:sub(1, -2))
      if st and st.directory then
         return { size = 0, modification = st.modification,
                  mode = "directory", metadata = {} }
      end
      if not st and hinfo.kind ~= "NotFound" then
         return nil, hmsg, hinfo
      end
   end
   if msg then return nil, msg, info end
   return errors.fail("not found: " .. uri,
                      { provider = provider, kind = "NotFound" })
end

--- List a "directory".
-- Real folders of an Azure account with a hierarchical namespace show
-- up as `"directory"` entries when they have entries of their own;
-- `recursive` lists objects only. Placeholder objects, whose keys end
-- in `/` (made by the consoles of S3 and Cloud Storage), are skipped.
-- @string uri a bucket or a prefix; a missing trailing slash is added
-- @tab[opt] opts
-- @bool[opt=false] opts.recursive everything below, not just one level
-- @treturn ?tab list of entries sorted by URI; each is `{uri, key,
-- name, size, modification, etag, mode}` with `mode` `"file"` or
-- `"directory"`; `uri` and `key` of a "directory" end in `/`, its
-- `name` does not, and it has `size = 0`
-- @treturn ?string message
-- @treturn ?tab info
function Fs:ls(uri, opts)
   uri = asUri(uri)
   opts = checkOpts(opts, "ls")
   local b, bucket, key = self:resolve(uri)
   local scheme = pathmod.parse(uri)
   local prefix = dirPrefix(key)
   local out = {}
   local ok, msg, info = listAll(
      b, bucket, prefix, (not opts.recursive) and "/" or nil,
      function(item, isPrefix)
         if isPrefix then
            local p = type(item) == "table" and item.key or item
            out[#out + 1] = entry(scheme, bucket, p, nil, "directory")
         elseif not isDirKey(item.key) then
            out[#out + 1] = entry(scheme, bucket, item.key, item, "file")
         end
   end)
   if not ok then return nil, msg, info end
   table.sort(out, function(x, y) return x.uri < y.uri end)
   return out
end

-- -------------------------------------------------------------------
-- glob

-- match a key against a glob: `*` and `?` stay within one level,
-- `**` crosses levels, `[...]` is a class (`[!...]` negates)
local function globMatch(pat, s)
   local memo = {}
   local width = #s + 2
   local function match(pi, si)
      local mk = pi * width + si
      if memo[mk] ~= nil then return memo[mk] end
      local r
      if pi > #pat then
         r = si > #s
      elseif pat:sub(pi, pi + 1) == "**" then
         local rest = pi + 2
         r = false
         if pat:sub(rest, rest) == "/" and match(rest + 1, si) then
            r = true
         else
            for k = si, #s + 1 do
               if match(rest, k) then r = true; break end
            end
         end
      else
         local c = pat:sub(pi, pi)
         if c == "*" then
            r = false
            for k = si, #s + 1 do
               if match(pi + 1, k) then r = true; break end
               if k <= #s and s:sub(k, k) == "/" then break end
            end
         elseif c == "?" then
            r = si <= #s and s:sub(si, si) ~= "/" and match(pi + 1, si + 1)
         elseif c == "[" then
            local close = pat:find("]", pi + 2, true)
            if not close then
               r = s:sub(si, si) == "[" and match(pi + 1, si + 1)
            else
               local class = pat:sub(pi + 1, close - 1)
               local neg = class:match("^[!^]") ~= nil
               if neg then class = class:sub(2) end
               local ch = s:sub(si, si)
               local hit = false
               local i = 1
               while i <= #class do
                  local a, b = class:sub(i, i), class:sub(i + 2, i + 2)
                  if class:sub(i + 1, i + 1) == "-" and b ~= "" then
                     if ch >= a and ch <= b then hit = true end
                     i = i + 3
                  else
                     if ch == a then hit = true end
                     i = i + 1
                  end
               end
               if neg then hit = not hit end
               r = si <= #s and ch ~= "/" and hit and match(close + 1, si + 1)
            end
         else
            r = si <= #s and s:sub(si, si) == c and match(pi + 1, si + 1)
         end
      end
      memo[mk] = r
      return r
   end
   return match(1, 1)
end
--- Match a key against a glob pattern, as `fs:glob` does.
-- Exposed for the tests; not part of the API.
-- @string pat the pattern
-- @string s the key
-- @treturn bool
-- @local
lcloud.globMatch = globMatch

--- Find objects by a glob pattern.
-- `*` and `?` match within one level, `**` across levels, `[abc]` and
-- `[a-z]` match one character, `[!a]` negates. Only objects match,
-- not "directories" and not placeholder objects whose keys end in `/`.
--
--     for uri in assert(fs:glob("s3://bucket/logs/**/*.csv")) do
--        print(uri)
--     end
--
-- `fs:glob` returns `nil, errmsg, info` on a failure, so the call in
-- the `for` needs `assert` (or a check before the loop); without it, a
-- failure ends in "attempt to call a nil value".
--
-- The listing starts at the part of the key before the first
-- wildcard and goes through all levels below it, so a wildcard early
-- in the key lists much.
-- @string pattern a URI with wildcards in the key
-- @treturn ?function an iterator over the matching URIs, sorted; the
-- second value of each step is the entry as in `fs:ls`; all matches
-- are collected before the first step
-- @treturn ?string message
-- @treturn ?tab info
function Fs:glob(pattern)
   pattern = asUri(pattern)
   local b, bucket, key = self:resolve(pattern)
   local scheme = pathmod.parse(pattern)
   local literal = key:match("^([^*?%[]*)")
   local hits = {}
   local ok, msg, info = listAll(b, bucket, literal, nil, function(item)
                                    if not isDirKey(item.key)
                                       and globMatch(key, item.key) then
                                       hits[#hits + 1] = entry(
                                          scheme, bucket, item.key, item,
                                          "file")
                                    end
   end)
   if not ok then return nil, msg, info end
   table.sort(hits, function(x, y) return x.uri < y.uri end)
   local i = 0
   return function()
      i = i + 1
      local e = hits[i]
      if e then return e.uri, e end
   end
end

-- -------------------------------------------------------------------
-- reading and writing

-- a download that got at least this many bytes before it broke has its
-- whole budget of resumes again
local RESUME_PROGRESS = 8 * 1024 * 1024

-- GET an object, or `range` of it, into `sink`. When the body breaks
-- off (a retryable failure after some bytes), the download resumes
-- with a range from the next byte, on the condition that the object
-- is still the version of the first response (its strong ETag). An
-- object that changed (412) starts over once, after `reset()` emptied
-- what `sink` got; `reset` returns `true` or `nil, msg, info`. There
-- are `retries` resumes; a break after `RESUME_PROGRESS` bytes or more
-- gives them all back. `tracker` sees all requests as one transfer,
-- with the size from the first response as its total.
-- Returns the number of bytes, or `nil, msg, info` (with
-- `info.resumes` once it resumed).
local function getResumable(fs, b, bucket, key, range, sink, reset,
                            tracker)
   local first, last = 0, nil
   if range then first, last = range[1], range[2] end
   local budget = fs.opts.retries
   local left = budget
   local received, version, total = 0, nil, nil
   local resumes, restarted = 0, false
   local brokeMsg, brokeInfo
   local function failed(msg, info)
      if resumes > 0 then info.resumes = resumes end
      return nil, msg, info
   end
   while true do
      local got = 0
      local o = {
         progress = tracker:part(received),
         sink = function(chunk)
            local ok, msg, info = sink(chunk)
            if ok == nil and msg ~= nil then return nil, msg, info end
            got = got + #chunk
         end,
      }
      local resuming = received > 0
      if resuming then
         o.range, o.ifVersion = { first + received, last }, version
      else
         o.range = range
         o.onMeta = function(meta)
            version = meta.version
            if meta.size then
               -- the bytes this download gets in all
               local stop = meta.size - 1
               if last and last < stop then stop = last end
               total = math.max(0, stop - first + 1)
               tracker.total = total
            end
            return true
         end
      end
      local ok, msg, info = b:get(bucket, key, o)
      received = received + got
      if ok then return received end
      if type(info) ~= "table" then return nil, msg, info end
      if resuming and info.kind == "Conflict" and info.status == 412 then
         -- the object changed: once more from the start
         if restarted or left == 0 then
            return failed("object changed during download: " .. msg, info)
         end
         restarted, left = true, left - 1
         local rok, rmsg, rinfo = reset()
         if not rok then return failed(rmsg, rinfo) end
         received, version, total, tracker.total = 0, nil, nil, nil
      else
         if info.retryable and total and received >= total then
            -- the break came after the last byte
            return received
         end
         if not (info.retryable and received > 0 and version) then
            -- a service that ignores the range: the break stands
            if resuming and info.code == "BadResponse" then
               return failed(brokeMsg, brokeInfo)
            end
            return failed(msg, info)
         end
         if got >= RESUME_PROGRESS then left = budget end
         if left == 0 then return failed(msg, info) end
         left, resumes = left - 1, resumes + 1
         brokeMsg, brokeInfo = msg, info
         -- the same waits as the repeats of core.http
         local client = b.http
         if type(client) == "table" and client.delay then
            client.sleep(client:delay(math.max(1, budget - left)))
         end
      end
   end
end

--- Read an object, or a range of it, into a string.
-- `length = 0` sends only a HEAD: it gives `""` for an object that
-- exists and fails with kind `NotFound` for a missing one. A read that
-- breaks off resumes as `Fs:download` does.
-- @string uri the object; must not end in `/`
-- @tab[opt] opts
-- @int[opt] opts.offset first byte, from 0
-- @int[opt] opts.length how many bytes, at least 0; default up to the
-- end
-- @int[opt] opts.maxBytes the most bytes accepted, default
-- `maxReadBytes` of `lcloud.new` (100 MiB); more fails with kind
-- `Invalid` and code `TooLarge`
-- @func[opt] opts.progress `function(done, total)`; `false` aborts;
-- a download without a size from the service calls it only at the end
-- @treturn ?string the data
-- @treturn ?string message
-- @treturn ?tab info
function Fs:read(uri, opts)
   uri = asUri(uri)
   opts = checkOpts(opts, "read")
   local b, bucket, key = self:resolve(uri)
   if isDirKey(key) then error("read: URI names no object", 2) end
   local offset = checkCount("read", "offset", opts.offset, 0)
   local length = checkCount("read", "length", opts.length, 0)
   local maxBytes = checkCount("read", "maxBytes", opts.maxBytes, 0)
   local range
   if offset or length then
      local first = offset or 0
      if length == 0 then
         local st, msg, info = b:head(bucket, key)
         if not st then return nil, msg, info end
         return ""
      end
      range = { first, length and (first + length - 1) or nil }
   end
   -- a fresh collector also when the download starts over
   local limit = maxBytes or self.maxReadBytes
   local collect, result
   local function reset()
      collect, result = stream.collector(limit)
      return true
   end
   reset()
   local tracker = stream.progress(opts.progress)
   local n, msg, info = getResumable(self, b, bucket, key, range,
                                     function(chunk)
                                        return collect(chunk)
                                     end, reset, tracker)
   if not n then return nil, msg, info end
   local data = result()
   tracker:at(#data)                  -- the last byte, with its total
   return data
end

-- upload `size` bytes from makeSource(offset, size), single or in
-- parts; `state` holds the open source and the open multipart upload,
-- for putFrom to clean up after an error raised on the way
local function putParts(state, b, bucket, key, size, makeSource, opts,
                        provider, chunkSize)
   local limits = b.limits
   -- the provider's smallest part size raises it, the largest one
   -- caps it
   local partSize = math.min(math.max(chunkSize, limits.minPart),
                             limits.maxPart)
   local tracker = stream.progress(opts.progress, size)
   local putOpts = {
      contentType = opts.contentType or guessContentType(key),
      metadata = opts.metadata,
   }
   local function open(offset, len)
      local src, smsg, sinfo = makeSource(offset, len)
      state.src = src
      return src, smsg, sinfo
   end
   local function close(src)
      state.src = nil
      if src.close then src.close() end
   end

   if size <= partSize and size <= limits.maxSinglePut then
      local src, smsg, sinfo = open(0, size)
      if not src then return nil, smsg, sinfo end
      putOpts.progress = tracker:part(0)
      local r, msg, info = b:put(bucket, key, src, putOpts)
      close(src)
      if not r then return nil, msg, info end
      tracker:at(size)
      return true
   end

   local parts = math.ceil(size / partSize)
   if parts > limits.maxParts then
      local mib = 1024 * 1024
      partSize = math.ceil(size / limits.maxParts / mib) * mib
      parts = math.ceil(size / partSize)
   end
   if partSize > limits.maxPart then
      return errors.fail("object too large for the provider",
                         { provider = provider, kind = "Invalid",
                           code = "TooLarge" })
   end

   local h, msg, info = b:mpCreate(bucket, key, putOpts)
   if not h then return nil, msg, info end
   state.h = h
   -- the failure, with a note when the abort failed too (parts may be
   -- left behind at the provider then)
   local function fail(fmsg, finfo)
      state.h = nil
      local aok, amsg = b:mpAbort(h)
      if not aok then
         local t = {}
         for k, v in pairs(finfo or {}) do t[k] = v end
         t.abortFailed = true
         fmsg, finfo = tostring(fmsg) .. "; abort failed: "
            .. tostring(amsg), t
      end
      return nil, fmsg, finfo
   end
   for n = 1, parts do
      local offset = (n - 1) * partSize
      local len = math.min(partSize, size - offset)
      local src, smsg, sinfo = open(offset, len)
      if not src then return fail(smsg, sinfo) end
      local ok, pmsg, pinfo = b:mpPart(h, n, src, tracker:part(offset))
      close(src)
      if not ok then return fail(pmsg, pinfo) end
      if tracker.aborted or not tracker:at(offset + len) then
         local _, amsg, ainfo = errors.aborted(provider)
         return fail(amsg, ainfo)
      end
   end
   local r, cmsg, cinfo = b:mpComplete(h)
   if not r then return fail(cmsg, cinfo) end
   state.h = nil
   return true
end

-- internal, not part of the API: putParts; an error raised on the way
-- (e.g. in the progress function of the caller) closes the source and
-- aborts the multipart upload, then goes on unchanged
function Fs:putFrom(b, bucket, key, size, makeSource, opts, provider,
                    chunkSize)
   local state = {}
   local ok, r, msg, info = pcall(putParts, state, b, bucket, key, size,
                                  makeSource, opts, provider,
                                  chunkSize or self.chunkSize)
   if ok then return r, msg, info end
   if state.src and state.src.close then pcall(state.src.close) end
   if state.h then pcall(b.mpAbort, b, state.h) end
   error(r, 0)
end

--- Write a string to an object.
-- Large strings go up in parts, as with `upload`.
-- @string uri the object; must not end in `/`
-- @string data
-- @tab[opt] opts as for `upload`
-- @treturn ?bool `true`
-- @treturn ?string message
-- @treturn ?tab info
function Fs:write(uri, data, opts)
   uri = asUri(uri)
   opts = checkOpts(opts, "write")
   if type(data) ~= "string" then
      error("write: data must be a string", 2)
   end
   local b, bucket, key, provider = self:resolve(uri)
   if isDirKey(key) then error("write: URI names no object", 2) end
   local chunkSize = checkCount("write", "chunkSize", opts.chunkSize, 1)
   return self:putFrom(b, bucket, key, #data, function(offset, size)
                          return stream.stringSource(
                             data:sub(offset + 1, offset + size))
                       end, opts, provider, chunkSize)
end

--- Upload a local file.
-- Small files go up in one request, large ones in parts of
-- `opts.chunkSize`. A failed or aborted multipart upload is removed
-- from the provider.
-- @string localPath the file
-- @string uri the target; ending in `/`, the file name is appended
-- @tab[opt] opts
-- @string[opt] opts.contentType default from the suffix of the object
-- name (e.g. `text/csv` for `.csv`), else `application/octet-stream`
-- @tab[opt] opts.metadata `{name = value}` with string names and
-- string or number values; names are sent in lower case
-- @func[opt] opts.progress `function(done, total)` over the whole
-- file; `false` aborts with kind `Aborted`; an error raised there
-- removes the multipart upload, then goes on to the caller
-- @int[opt] opts.chunkSize part size in bytes, at least 1; the
-- provider's smallest part size and most parts raise it where needed,
-- its largest part size caps it
-- @treturn ?bool `true`
-- @treturn ?string message
-- @treturn ?tab info
function Fs:upload(localPath, uri, opts)
   uri = asUri(uri)
   opts = checkOpts(opts, "upload")
   if type(localPath) ~= "string" then
      error("upload: local path must be a string", 2)
   end
   local chunkSize = checkCount("upload", "chunkSize", opts.chunkSize, 1)
   local b, bucket, key, provider = self:resolve(uri)
   if isDirKey(key) then key = key .. basename(localPath) end
   local size, err = stream.fileSize(localPath)
   if not size then return stream.localFailure(err, "ReadError") end
   return self:putFrom(b, bucket, key, size, function(offset, len)
                          return stream.fileSource(localPath, offset, len)
                       end, opts, provider, chunkSize)
end

-- move `part` to `target`. Outside Windows a rename replaces an
-- existing target in one step, so the target is never missing. On
-- Windows a rename onto an existing file fails; there the target is
-- moved aside first and put back when the move fails.
local function replaceFile(part, target)
   local old
   local f = io.open(target, "rb")
   if f then
      -- on Linux and macOS, io.open also opens a directory; reading
      -- from it fails (an empty file just gives no data)
      local _, rerr = f:read(0)
      f:close()
      if rerr then
         os.remove(part)
         return stream.localFailure(target .. ": " .. tostring(rerr),
                                    "WriteError")
      end
      if util.windows then
         -- a name of our own; a file left by someone else stays
         old = util.siblingName(target, ".lcloud-old")
         local ok, err = os.rename(target, old)
         if not ok then
            os.remove(part)
            return stream.localFailure(err, "WriteError")
         end
      end
   end
   local ok, err = os.rename(part, target)
   if not ok then
      os.remove(part)
      if old and not os.rename(old, target) then
         -- the old file has a random name now; the caller must learn it
         local _, msg, info = stream.localFailure(err, "WriteError")
         info.oldFile = old
         return nil, msg .. "; the old file is kept as " .. old, info
      end
      return stream.localFailure(err, "WriteError")
   end
   if old then os.remove(old) end
   return true
end

-- GET an object into the file `path`, which is made or emptied, and
-- resume a broken download (see getResumable); the number of bytes,
-- or nil, msg, info; an error raised on the way (e.g. in the progress
-- function of the caller) closes and removes the file, then goes on
-- unchanged
local function getInto(fs, b, bucket, key, path, tracker)
   local fileSink, close, sinfo = stream.fileSink(path)
   if not fileSink then return nil, close, sinfo end
   local function sink(chunk) return fileSink(chunk) end
   -- empty the file for a start over
   local function reset()
      close()
      local f, c, i = stream.fileSink(path)
      if not f then
         close = function() return true end
         return nil, c, i
      end
      fileSink, close = f, c
      return true
   end
   local gok, received, msg, info = pcall(getResumable, fs, b, bucket,
                                          key, nil, sink, reset, tracker)
   local cok, cerr = close()
   if not gok then
      os.remove(path)
      error(received, 0)
   end
   if received and not cok then
      received, msg, info = stream.localFailure(cerr, "WriteError")
   end
   if not received then return nil, msg, info end
   return received
end

--- Download an object into a local file.
-- The data goes to a file `<localPath>.<random>.lcloud-part` next to
-- the target first and replaces the target at the end, so a failure
-- leaves an existing file untouched, also an error raised in
-- `progress`; the part file is removed then. Outside Windows the
-- replacement is one atomic rename. On Windows, an existing file is
-- moved to `<localPath>.<random>.lcloud-old` for that moment and put
-- back when the replacement fails; if even that fails, the message
-- names that file, and `info.oldFile` holds its name. `<random>` is
-- 12 hex digits, new for each download, so that downloads to the same
-- target in several processes do not write into one file, and files
-- of these names that exist already are left alone.
--
-- When the connection breaks in the middle of the data, the download
-- goes on from the next byte if the object has not changed (same
-- ETag); an object that changed starts over once, which takes one of
-- the resumes. There are `retries` resumes (see `lcloud.new`), all of
-- them again after a break that came 8 MiB or more after the one
-- before; `retries = 0` turns them off. A download that fails all the
-- same reports the last failure, with `info.resumes` telling how often
-- it resumed (the start over not counted).
-- @string uri the object; must not end in `/`
-- @string localPath the file; ending in `/` or `\`, the object name is
-- appended (its part after the last `/` or `\`)
-- @tab[opt] opts
-- @func[opt] opts.progress `function(done, total)`; `false` aborts;
-- a download without a size from the service calls it only at the end
-- @treturn ?bool `true`
-- @treturn ?string message
-- @treturn ?tab info
function Fs:download(uri, localPath, opts)
   uri = asUri(uri)
   opts = checkOpts(opts, "download")
   if type(localPath) ~= "string" then
      error("download: local path must be a string", 2)
   end
   local b, bucket, key = self:resolve(uri)
   if isDirKey(key) then error("download: URI names no object", 2) end
   if localPath:match("[/\\]$") then
      localPath = localPath .. basename(key)
   end
   -- a name of our own, so that two downloads to one target do not
   -- write into one file
   local part = util.siblingName(localPath, ".lcloud-part")
   local tracker = stream.progress(opts.progress)
   local received, msg, info = getInto(self, b, bucket, key, part,
                                       tracker)
   if not received then
      os.remove(part)
      return nil, msg, info
   end
   local ok
   ok, msg, info = replaceFile(part, localPath)
   if not ok then return nil, msg, info end
   tracker:at(received)               -- the last byte, with its total
   return true
end

--- Copy an object.
-- Within one provider (one `fs:auth`), the copy happens on the server;
-- S3 and Cloud Storage copy up to 5 GiB that way, and `progress` is not
-- called. Across providers, the data goes through a temporary local
-- file, which is removed in any case; outside Windows it is made
-- readable only by its owner, in `TMPDIR`, `TEMP` or `TMP` (else in
-- `/tmp`), on Windows it goes to `TEMP`, `TMP` or `TMPDIR`. The
-- progress function sees the download and then the upload; the
-- download resumes after a break as with `download`. The copy
-- keeps content type and metadata either way; Azure allows only
-- letters, digits and `_` in metadata names, so a copy to Azure with
-- other names fails with kind `Invalid`.
-- @string src source URI
-- @string dst target URI; ending in `/`, the source name is appended
-- @tab[opt] opts
-- @func[opt] opts.progress `function(done, total)`; `false` aborts;
-- a download without a size from the service calls it only at the end
-- @treturn ?bool `true`
-- @treturn ?string message
-- @treturn ?tab info
function Fs:copy(src, dst, opts)
   src, dst = asUri(src), asUri(dst)
   opts = checkOpts(opts, "copy")
   local sb, sbucket, skey = self:resolve(src)
   local db, dbucket, dkey = self:resolve(dst)
   if isDirKey(skey) then error("copy: source names no object", 2) end
   if isDirKey(dkey) then dkey = dkey .. keyBasename(skey) end
   if sb == db then
      return sb:copy(sbucket, skey, dbucket, dkey)
   end
   -- content type and metadata go along, as with a copy on the server
   local st, msg, info = sb:head(sbucket, skey)
   if not st then return nil, msg, info end
   -- the data goes straight into a file of our own (see util.tmpFile),
   -- not through download, which would add files next to it
   local tmp, terr = util.tmpFile()
   if not tmp then
      return stream.localFailure("temporary file: " .. tostring(terr),
                                 "WriteError")
   end
   local function transfer()
      local tracker = stream.progress(opts.progress)
      local received, gmsg, ginfo = getInto(self, sb, sbucket, skey, tmp,
                                            tracker)
      if not received then return nil, gmsg, ginfo end
      tracker:at(received)
      local scheme = pathmod.parse(dst)
      return self:upload(
         tmp, scheme .. "://" .. dbucket .. "/" .. dkey,
         { progress = opts.progress, contentType = st.contentType,
           metadata = st.metadata })
   end
   -- the file goes in every case, also when an error is raised
   local cok, ok
   cok, ok, msg, info = pcall(transfer)
   os.remove(tmp)
   if not cok then error(ok, 0) end
   if not ok then return nil, msg, info end
   return true
end

--- Remove an object, or everything below a prefix.
-- Removing a missing object is not a failure. With `recursive`, the
-- objects below go first, children before parents; on an Azure account
-- with a hierarchical namespace the real folders go too.
-- @string uri
-- @tab[opt] opts
-- @bool[opt=false] opts.recursive also everything below `uri/`; needed
-- when `uri` ends in `/` or names a bucket
-- @treturn ?bool `true`
-- @treturn ?string message
-- @treturn ?tab info
function Fs:rm(uri, opts)
   uri = asUri(uri)
   opts = checkOpts(opts, "rm")
   local b, bucket, key = self:resolve(uri)
   if isDirKey(key) and not opts.recursive then
      error("rm: '" .. uri .. "' is a directory; pass recursive = true", 2)
   end
   if opts.recursive then
      -- children first: a real folder can only go once it is empty
      local ok, msg, info
      if b.deleteTree then
         ok, msg, info = b:deleteTree(bucket, dirPrefix(key))
      else
         local keys = {}
         ok, msg, info = listAll(b, bucket, dirPrefix(key), nil,
                                 function(item)
                                    keys[#keys + 1] = item.key
         end)
         if ok then
            table.sort(keys, function(x, y) return x > y end)
            for _, k in ipairs(keys) do
               ok, msg, info = b:delete(bucket, k)
               if not ok then break end
            end
         end
      end
      if not ok then return nil, msg, info end
   end
   if not isDirKey(key) then
      local ok, msg, info = b:delete(bucket, key)
      if not ok then return nil, msg, info end
   end
   return true
end

--- A URL that grants access to an object without credentials.
--
-- S3 and Cloud Storage sign the URL with the key; `expires` may be at
-- most 7 days, more raises an error. Azure makes a service SAS with
-- an account key and sets no maximum for `expires`; with a SAS token
-- or a service principal the result is a failure of kind
-- `NotSupported`, since handing out the SAS token would grant all its
-- rights. A `PUT` to an Azure URL must send the header
-- `x-ms-blob-type: BlockBlob`.
-- @string uri the object; must not end in `/`
-- @tab[opt] opts
-- @int[opt=3600] opts.expires validity in seconds, at least 1;
-- fractions are cut off; the end must be a date the system can
-- represent (before the year 10000, on Windows before 3001)
-- @string[opt="GET"] opts.method `"GET"` or `"PUT"`
-- @treturn ?string the URL
-- @treturn ?string message
-- @treturn ?tab info; kind `NotSupported` where the credentials cannot
-- sign URLs
function Fs:presign(uri, opts)
   uri = asUri(uri)
   opts = checkOpts(opts, "presign")
   local b, bucket, key = self:resolve(uri)
   if isDirKey(key) then error("presign: URI names no object", 2) end
   local method = (opts.method or "GET"):upper()
   if method ~= "GET" and method ~= "PUT" then
      error("presign: method must be GET or PUT", 2)
   end
   local expires = opts.expires or 3600
   if type(expires) ~= "number" or expires ~= expires then
      error("presign: expires must be a number", 2)
   end
   local whole = math.tointeger(math.floor(expires))
   if whole and whole < 1 then
      error("presign: expires must be at least 1 second", 2)
   end
   -- the end must be a date the providers can write (a year with four
   -- digits); os.date raises an error for what it cannot represent
   local now = os.time()
   local ok, d = false, nil
   if whole and whole <= math.maxinteger - now then
      ok, d = pcall(os.date, "!*t", now + whole)
   end
   if not (ok and type(d) == "table" and d.year <= 9999) then
      error("presign: expires is out of range", 2)
   end
   return b:presign(bucket, key, { expires = whole, method = method })
end

--- A `CloudPath` for a URI.
-- No request is sent.
-- @string uri
-- @treturn lcloud.path.CloudPath
function Fs:path(uri)
   return pathmod.new(self, asUri(uri))
end

return lcloud
