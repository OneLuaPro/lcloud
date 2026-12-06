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
-- in `/`, or names only the bucket, names a "directory".
--
-- Misuse of the API raises `error()`. A failure of the service, the
-- network or a local file returns `nil, errmsg, info`; see
-- @{04-error-handling.md|Error handling} for the `info` table. Scripts
-- test `info.kind`.
--
-- **Options.** Many functions take an optional last argument `opts`:
-- a table with named fields, listed below as `opts.name`. Every field
-- has a default, so a field or the whole table can be left out; a
-- value that is not a table raises an error.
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
-- @field chunkSize part size of multipart uploads in bytes (8 MiB);
-- the backend's `limits.minPart` raises it where needed
-- @field maxReadBytes the most bytes `fs:read` returns (100 MiB)
lcloud.defaults = {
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

local function basename(p)
   return p:match("([^/\\]+)[/\\]*$") or p
end

local function isDirKey(key)
   return key == "" or key:sub(-1) == "/"
end

-- the prefix of everything below a key
local function dirPrefix(key)
   if isDirKey(key) then return key end
   return key .. "/"
end

local function tmpFile()
   local dir = (util.var("TEMP") or util.var("TMP") or util.var("TMPDIR")
                   or "/tmp"):gsub("[/\\]+$", "")
   local name = string.format("lcloud-%d-%06d.tmp", os.time(),
                              math.random(0, 999999))
   return dir .. "/" .. name
end

local function checkOpts(opts, name)
   if opts ~= nil and type(opts) ~= "table" then
      error(name .. ": options must be a table", 3)
   end
   return opts or {}
end

local Fs = {}
Fs.__index = Fs

--- Make a new `fs` object.
-- @tab[opt] opts
-- @string[opt] opts.proxy proxy URL; without it, curl reads
-- `http_proxy`, `https_proxy` and `no_proxy`
-- @int[opt=60] opts.timeout seconds without progress before a
-- transfer fails
-- @int[opt=3] opts.retries repeats of a failed idempotent request
-- @int[opt] opts.chunkSize part size of multipart uploads in bytes;
-- see `defaults`
-- @int[opt] opts.maxReadBytes the most bytes `fs:read` returns; see
-- `defaults`
-- @treturn Fs the `fs` object
function lcloud.new(opts)
   opts = checkOpts(opts, "lcloud.new")
   local fs = setmetatable({}, Fs)
   fs.opts = {
      proxy = opts.proxy,
      timeout = opts.timeout,
      retries = opts.retries,
   }
   fs.chunkSize = opts.chunkSize or lcloud.defaults.chunkSize
   fs.maxReadBytes = opts.maxReadBytes or lcloud.defaults.maxReadBytes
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
-- the environment variables of the luasql checks:
--
-- * `s3`: `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, optionally
--   `AWS_SESSION_TOKEN`, `AWS_REGION` and `AWS_ENDPOINT_URL`
-- * `azure`: `AZURE_STORAGE_CONNECTION_STRING`, or else
--   `AZURE_TENANT_ID`, `AZURE_CLIENT_ID`, `AZURE_CLIENT_SECRET` and
--   `AZURE_STORAGE_ACCOUNT` (service principal)
-- * `gcs`: `GCS_HMAC_ACCESS_ID` and `GCS_HMAC_SECRET` (HMAC key)
--
-- Without `cfg` and without these variables, the result is a failure
-- of kind `Auth` and code `NoCredentials`. A `cfg` with wrong fields
-- raises an error. A second call for the same provider replaces the
-- credentials.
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
   local b, msg, info = mod.new(cfg, util.copy(self.opts))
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

-- backend, bucket, key and provider of a URI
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
   return b, bucket, key, provider
end

local function entry(scheme, bucket, key, item, mode)
   local uri = scheme .. "://" .. bucket .. "/" .. key:gsub("/$", "")
   return {
      uri = uri,
      key = key,
      name = basename(key),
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
   -- a page may be empty when the backend filtered out real folders
   -- (Azure with hierarchical namespace); more pages still mean entries
   return #(r.items or {}) > 0 or #(r.prefixes or {}) > 0 or r.next ~= nil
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
   if msg then return nil, msg, info end
   return errors.fail("not found: " .. uri,
                      { provider = provider, kind = "NotFound" })
end

--- List a "directory".
-- Real folders of an Azure account with a hierarchical namespace show
-- up as `"directory"` entries when they have entries of their own;
-- `recursive` lists objects only.
-- @string uri a bucket or a prefix; a missing trailing slash is added
-- @tab[opt] opts
-- @bool[opt=false] opts.recursive everything below, not just one level
-- @treturn ?tab list of entries sorted by URI; each is `{uri, key,
-- name, size, modification, etag, mode}` with `mode` `"file"` or
-- `"directory"`; `uri` has no trailing slash, `key` keeps it for a
-- "directory", and a "directory" has `size = 0`
-- @treturn ?string message
-- @treturn ?tab info
function Fs:ls(uri, opts)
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
         elseif item.key ~= prefix then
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
-- not "directories".
--
--     for uri in fs:glob("s3://bucket/logs/**/*.csv") do print(uri) end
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
   local b, bucket, key = self:resolve(pattern)
   local scheme = pathmod.parse(pattern)
   local literal = key:match("^([^*?%[]*)")
   local hits = {}
   local ok, msg, info = listAll(b, bucket, literal, nil, function(item)
                                    if globMatch(key, item.key) then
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

--- Read an object, or a range of it, into a string.
-- @string uri the object; must not end in `/`
-- @tab[opt] opts
-- @int[opt] opts.offset first byte, from 0
-- @int[opt] opts.length how many bytes; default up to the end
-- @int[opt] opts.maxBytes the most bytes accepted, default
-- `maxReadBytes` of `lcloud.new` (100 MiB); more fails with kind
-- `Invalid` and code `TooLarge`
-- @func[opt] opts.progress `function(done, total)`; `false` aborts
-- @treturn ?string the data
-- @treturn ?string message
-- @treturn ?tab info
function Fs:read(uri, opts)
   opts = checkOpts(opts, "read")
   local b, bucket, key = self:resolve(uri)
   if isDirKey(key) then error("read: URI names no object", 2) end
   local range
   if opts.offset or opts.length then
      local first = opts.offset or 0
      if opts.length == 0 then return "" end
      range = { first, opts.length and (first + opts.length - 1) or nil }
   end
   local sink, result = stream.collector(opts.maxBytes or self.maxReadBytes)
   local tracker = stream.progress(opts.progress)
   local ok, msg, info = b:get(bucket, key, {
                                  sink = sink, range = range,
                                  progress = tracker:part(0) })
   if not ok then return nil, msg, info end
   return result()
end

-- upload `size` bytes from makeSource(offset, size), single or in parts
function Fs:putFrom(b, bucket, key, size, makeSource, opts, provider)
   local limits = b.limits
   local partSize = math.max(opts.chunkSize or self.chunkSize,
                             limits.minPart)
   local tracker = stream.progress(opts.progress, size)
   local putOpts = {
      contentType = opts.contentType or guessContentType(key),
      metadata = opts.metadata,
   }

   if size <= partSize and size <= limits.maxSinglePut then
      local src, smsg, sinfo = makeSource(0, size)
      if not src then return nil, smsg, sinfo end
      putOpts.progress = tracker:part(0)
      local r, msg, info = b:put(bucket, key, src, putOpts)
      if src.close then src.close() end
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
   local function fail(fmsg, finfo)
      b:mpAbort(h)
      return nil, fmsg, finfo
   end
   for n = 1, parts do
      local offset = (n - 1) * partSize
      local len = math.min(partSize, size - offset)
      local src, smsg, sinfo = makeSource(offset, len)
      if not src then return fail(smsg, sinfo) end
      local ok, pmsg, pinfo = b:mpPart(h, n, src, tracker:part(offset))
      if src.close then src.close() end
      if not ok then return fail(pmsg, pinfo) end
      if tracker.aborted or not tracker:at(offset + len) then
         local _, amsg, ainfo = errors.aborted(provider)
         return fail(amsg, ainfo)
      end
   end
   local r, cmsg, cinfo = b:mpComplete(h)
   if not r then return fail(cmsg, cinfo) end
   return true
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
   opts = checkOpts(opts, "write")
   if type(data) ~= "string" then
      error("write: data must be a string", 2)
   end
   local b, bucket, key, provider = self:resolve(uri)
   if isDirKey(key) then error("write: URI names no object", 2) end
   return self:putFrom(b, bucket, key, #data, function(offset, size)
                          return stream.stringSource(
                             data:sub(offset + 1, offset + size))
                       end, opts, provider)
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
-- @tab[opt] opts.metadata `{name = value}`; names are sent in lower
-- case
-- @func[opt] opts.progress `function(done, total)` over the whole
-- file; `false` aborts with kind `Aborted`
-- @int[opt] opts.chunkSize part size in bytes; the provider's
-- smallest part size and most parts raise it where needed
-- @treturn ?bool `true`
-- @treturn ?string message
-- @treturn ?tab info
function Fs:upload(localPath, uri, opts)
   opts = checkOpts(opts, "upload")
   if type(localPath) ~= "string" then
      error("upload: local path must be a string", 2)
   end
   local b, bucket, key, provider = self:resolve(uri)
   if isDirKey(key) then key = key .. basename(localPath) end
   local size, err = stream.fileSize(localPath)
   if not size then return stream.localFailure(err) end
   return self:putFrom(b, bucket, key, size, function(offset, len)
                          return stream.fileSource(localPath, offset, len)
                       end, opts, provider)
end

--- Download an object into a local file.
-- The data goes to `localPath .. ".lcloud-part"` first and replaces
-- the target at the end, so a failure leaves an existing file
-- untouched.
-- @string uri the object; must not end in `/`
-- @string localPath the file; ending in `/` or `\`, the object name is
-- appended
-- @tab[opt] opts
-- @func[opt] opts.progress `function(done, total)`; `false` aborts
-- @treturn ?bool `true`
-- @treturn ?string message
-- @treturn ?tab info
function Fs:download(uri, localPath, opts)
   opts = checkOpts(opts, "download")
   if type(localPath) ~= "string" then
      error("download: local path must be a string", 2)
   end
   local b, bucket, key = self:resolve(uri)
   if isDirKey(key) then error("download: URI names no object", 2) end
   if localPath:match("[/\\]$") then
      localPath = localPath .. basename(key)
   end
   local part = localPath .. ".lcloud-part"
   local sink, close, sinfo = stream.fileSink(part)
   if not sink then return nil, close, sinfo end
   local tracker = stream.progress(opts.progress)
   local ok, msg, info = b:get(bucket, key, { sink = sink,
                                              progress = tracker:part(0) })
   local cok, cerr = close()
   if ok and not cok then
      ok, msg, info = stream.localFailure(cerr)
   end
   if not ok then
      os.remove(part)
      return nil, msg, info
   end
   os.remove(localPath)
   local rok, rerr = os.rename(part, localPath)
   if not rok then
      os.remove(part)
      return stream.localFailure(rerr)
   end
   return true
end

--- Copy an object.
-- Within one provider (one `fs:auth`), the copy happens on the server;
-- S3 and Cloud Storage copy up to 5 GiB that way, and `progress` is not
-- called. Across providers, the data goes through a temporary local
-- file (in `TEMP`, `TMP` or `TMPDIR`); the progress function then sees
-- the download and then the upload.
-- @string src source URI
-- @string dst target URI; ending in `/`, the source name is appended
-- @tab[opt] opts
-- @func[opt] opts.progress `function(done, total)`; `false` aborts
-- @treturn ?bool `true`
-- @treturn ?string message
-- @treturn ?tab info
function Fs:copy(src, dst, opts)
   opts = checkOpts(opts, "copy")
   local sb, sbucket, skey = self:resolve(src)
   local db, dbucket, dkey = self:resolve(dst)
   if isDirKey(skey) then error("copy: source names no object", 2) end
   if isDirKey(dkey) then dkey = dkey .. basename(skey) end
   if sb == db then
      return sb:copy(sbucket, skey, dbucket, dkey)
   end
   local tmp = tmpFile()
   local ok, msg, info = self:download(src, tmp, opts)
   if ok then
      local scheme = pathmod.parse(dst)
      ok, msg, info = self:upload(tmp, scheme .. "://" .. dbucket .. "/"
                                     .. dkey, opts)
   end
   os.remove(tmp)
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
-- an account key; with a SAS token it returns the URL with that token,
-- which ignores `expires` and `method`; with a service principal the
-- result is a failure of kind `NotSupported`. A `PUT` to an Azure URL
-- must send the header `x-ms-blob-type: BlockBlob`.
-- @string uri the object; must not end in `/`
-- @tab[opt] opts
-- @int[opt=3600] opts.expires validity in seconds
-- @string[opt="GET"] opts.method `"GET"` or `"PUT"`
-- @treturn ?string the URL
-- @treturn ?string message
-- @treturn ?tab info; kind `NotSupported` where the credentials cannot
-- sign URLs
function Fs:presign(uri, opts)
   opts = checkOpts(opts, "presign")
   local b, bucket, key = self:resolve(uri)
   if isDirKey(key) then error("presign: URI names no object", 2) end
   local method = (opts.method or "GET"):upper()
   if method ~= "GET" and method ~= "PUT" then
      error("presign: method must be GET or PUT", 2)
   end
   local expires = opts.expires or 3600
   if type(expires) ~= "number" or expires <= 0 then
      error("presign: expires must be a positive number", 2)
   end
   return b:presign(bucket, key, { expires = math.floor(expires),
                                   method = method })
end

--- A `CloudPath` for a URI.
-- No request is sent.
-- @string uri
-- @treturn lcloud.path.CloudPath
function Fs:path(uri)
   return pathmod.new(self, uri)
end

return lcloud
