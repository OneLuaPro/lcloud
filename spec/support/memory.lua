--- A backend that keeps objects in memory, for the tests of the API
-- and of the contract itself. It follows the backend interface of
-- `doc/ldoc/manual/07-design.md` without any network.
--
-- cfg fields: `provider` (default `"memory"`), `buckets` (list of
-- bucket names), `limits` (overrides), `presign` (true: return a fake
-- URL instead of `NotSupported`), `store` (share objects between
-- instances), `folders` (behave like Azure with a hierarchical
-- namespace: parents become real folders), `deleteTree` (offer the
-- optional `deleteTree` method).
--
-- `b:inject(method, kind, code, skip)` makes a later call of `method`
-- fail like a service would: the call after `skip` (default 0) more
-- calls returns `nil, msg, info` with that `kind` and `code`, once.
--
-- `b:cut(n, fn)` breaks the next `get` that has data for its sink:
-- after `n` bytes, if there are that many, it fails like a closed
-- connection (kind `Transport`,
-- code `PARTIAL_FILE`, retryable), and `fn()`, if given, runs at that
-- moment (e.g. to change the object). With cfg `noVersion`, `onMeta`
-- of `get` gets no `version`, as from a service without a strong ETag.
-- @module spec.support.memory

local crypto = require("lcloud.core.crypto")
local errors = require("lcloud.core.errors")

local M = {}

local Backend = {}
Backend.__index = Backend

function M.new(cfg)
   cfg = cfg or {}
   local b = setmetatable({}, Backend)
   b.provider = cfg.provider or "memory"
   b.store = cfg.store or { buckets = {} }
   for _, name in ipairs(cfg.buckets or { "bucket" }) do
      b.store.buckets[name] = b.store.buckets[name] or {}
   end
   b.limits = {
      minPart = 4, maxPart = 1024 * 1024, maxParts = 10000,
      maxSinglePut = 1024 * 1024,
   }
   for k, v in pairs(cfg.limits or {}) do b.limits[k] = v end
   b.presignable = cfg.presign
   b.folders = cfg.folders
   if cfg.deleteTree then b.deleteTree = Backend.removeTree end
   b.noVersion = cfg.noVersion
   b.calls = {}
   b.faults = {}
   b.cuts = {}
   return b
end

-- the status of an injected failure, as a service would send it
local statusOfKind = {
   NotFound = 404, AccessDenied = 403, Auth = 403, Conflict = 409,
   Invalid = 400, Throttled = 503, Server = 500,
}

--- Let a later call of `method` fail; see the module.
function Backend:inject(method, kind, code, skip)
   local queue = self.faults[method] or {}
   queue[#queue + 1] = { kind = kind, code = code or kind,
                         skip = skip or 0 }
   self.faults[method] = queue
end

--- Let the next `get` with data break after `n` bytes; see the module.
function Backend:cut(n, fn)
   self.cuts[#self.cuts + 1] = { left = n, fn = fn }
end

function Backend:fail(kind, code, msg, status)
   return errors.fail(msg or code, { provider = self.provider, kind = kind,
                                     code = code, status = status })
end

function Backend:bucketOf(bucket)
   local objects = self.store.buckets[bucket]
   if not objects then
      return self:fail("NotFound", "NoSuchBucket",
                       "bucket not found: " .. bucket, 404)
   end
   return objects
end

local function readAll(src, progress)
   if type(src) == "string" then
      if progress and progress(#src, #src) == false then return nil end
      return src
   end
   local chunks, done = {}, 0
   while true do
      local s, err = src.read(65536)
      if err then error(err) end
      if not s then break end
      chunks[#chunks + 1] = s
      done = done + #s
      if progress and progress(done, src.size) == false then return nil end
   end
   return table.concat(chunks)
end

local function lowerKeys(t)
   local out = {}
   for k, v in pairs(t or {}) do out[k:lower()] = v end
   return out
end

function Backend:record(name)
   self.calls[#self.calls + 1] = name
end

function Backend:head(bucket, key)
   self:record("head")
   local objects, msg, info = self:bucketOf(bucket)
   if not objects then return nil, msg, info end
   local o = objects[key]
   if not o then
      return self:fail("NotFound", "NoSuchKey", "not found: " .. key, 404)
   end
   if o.folder then
      return { size = 0, modification = o.modification, etag = o.etag,
               metadata = {}, directory = true }
   end
   return { size = #o.data, modification = o.modification, etag = o.etag,
            contentType = o.contentType, metadata = lowerKeys(o.metadata) }
end

function Backend:get(bucket, key, o)
   self:record("get")
   o = o or {}
   local objects, msg, info = self:bucketOf(bucket)
   if not objects then return nil, msg, info end
   local obj = objects[key]
   if not obj then
      return self:fail("NotFound", "NoSuchKey", "not found: " .. key, 404)
   end
   if o.ifVersion ~= nil and o.ifVersion ~= obj.etag then
      return self:fail("Conflict", "PreconditionFailed",
                       "precondition failed: " .. key, 412)
   end
   local data, first = obj.data, 0
   if o.range then
      local last
      first, last = o.range[1], o.range[2] or (#data - 1)
      if first >= #data then
         return self:fail("Invalid", "InvalidRange", "invalid range", 416)
      end
      data = data:sub(first + 1, last + 1)
   end
   if o.onMeta then
      local ok, mmsg, minfo = o.onMeta({
            version = not self.noVersion and obj.etag or nil,
            size = #obj.data, first = first })
      if ok == nil and mmsg ~= nil then return nil, mmsg, minfo end
   end
   -- a break of the connection after cut.left bytes
   local full = #data
   local cut = full > 0 and o.sink and table.remove(self.cuts, 1)
   if cut and cut.left > full then cut = nil end
   if cut then data = data:sub(1, cut.left) end
   if o.progress and o.progress(#data, full) == false then
      return errors.aborted(self.provider)
   end
   if not o.sink then return data end
   if data ~= "" then
      local ok, smsg, sinfo = o.sink(data)
      if ok == nil and smsg ~= nil then return nil, smsg, sinfo end
   end
   if cut then
      if cut.fn then cut.fn() end
      return errors.fail("transfer closed with outstanding read data"
                            .. " remaining",
                         { provider = self.provider, kind = "Transport",
                           code = "PARTIAL_FILE" })
   end
   return true
end

function Backend:store1(bucket, key, data, o)
   local objects, msg, info = self:bucketOf(bucket)
   if not objects then return nil, msg, info end
   local etag = crypto.hex(crypto.md5(data))
   if self.folders then
      local pos = 1
      while true do
         local slash = key:find("/", pos, true)
         if not slash then break end
         local dir = key:sub(1, slash - 1)
         objects[dir] = objects[dir] or { data = "", etag = "folder",
                                          modification = os.time(),
                                          folder = true, metadata = {} }
         pos = slash + 1
      end
   end
   objects[key] = { data = data, etag = etag, modification = os.time(),
                    contentType = o.contentType
                       or "application/octet-stream",
                    metadata = o.metadata or {} }
   return { etag = etag }
end

function Backend:put(bucket, key, src, o)
   self:record("put")
   o = o or {}
   local data = readAll(src, o.progress)
   if not data then return errors.aborted(self.provider) end
   return self:store1(bucket, key, data, o)
end

function Backend:delete(bucket, key)
   self:record("delete")
   local objects, msg, info = self:bucketOf(bucket)
   if not objects then return nil, msg, info end
   if objects[key] and objects[key].folder then
      for k in pairs(objects) do
         if k:sub(1, #key + 1) == key .. "/" then
            return self:fail("Conflict", "DirectoryIsNotEmpty",
                             "directory not empty: " .. key, 409)
         end
      end
   end
   objects[key] = nil
   return true
end

-- the optional deleteTree method: everything below prefix, real folders
-- included, children first, then the folder named by the prefix
function Backend:removeTree(bucket, prefix)
   self:record("deleteTree")
   local objects, msg, info = self:bucketOf(bucket)
   if not objects then return nil, msg, info end
   local keys = {}
   for k in pairs(objects) do
      if k:sub(1, #prefix) == prefix then keys[#keys + 1] = k end
   end
   table.sort(keys, function(x, y) return x > y end)
   for _, k in ipairs(keys) do
      local ok, dmsg, dinfo = self:delete(bucket, k)
      if not ok then return nil, dmsg, dinfo end
   end
   -- last the real folder named by the prefix itself
   local own = objects[prefix:sub(1, -2)]
   if prefix:sub(-1) == "/" and own and own.folder then
      return self:delete(bucket, prefix:sub(1, -2))
   end
   return true
end

function Backend:list(bucket, prefix, o)
   self:record("list")
   o = o or {}
   local objects, msg, info = self:bucketOf(bucket)
   if not objects then return nil, msg, info end
   prefix = prefix or ""
   local keys = {}
   for k in pairs(objects) do
      if k:sub(1, #prefix) == prefix then keys[#keys + 1] = k end
   end
   table.sort(keys)
   -- entries in order: items and common prefixes
   local entries, seen = {}, {}
   for _, k in ipairs(keys) do
      local rest = k:sub(#prefix + 1)
      local cut = o.delimiter and rest:find(o.delimiter, 1, true)
      if cut then
         local p = prefix .. rest:sub(1, cut + #o.delimiter - 1)
         if not seen[p] then
            seen[p] = true
            entries[#entries + 1] = { prefix = p }
         end
      else
         entries[#entries + 1] = { key = k }
      end
   end
   local start = tonumber(o.token or "1")
   local stop = #entries
   if o.maxKeys then stop = math.min(stop, start + o.maxKeys - 1) end
   local r = { items = {}, prefixes = {} }
   for i = start, stop do
      local e = entries[i]
      if e.prefix then
         r.prefixes[#r.prefixes + 1] = e.prefix
      elseif not objects[e.key].folder then
         local obj = objects[e.key]
         r.items[#r.items + 1] = { key = e.key, size = #obj.data,
                                   modification = obj.modification,
                                   etag = obj.etag }
      end
   end
   if stop < #entries then r.next = tostring(stop + 1) end
   return r
end

function Backend:copy(sb, sk, db, dk)
   self:record("copy")
   local objects, msg, info = self:bucketOf(sb)
   if not objects then return nil, msg, info end
   local o = objects[sk]
   if not o then
      return self:fail("NotFound", "NoSuchKey", "not found: " .. sk, 404)
   end
   local r, cmsg, cinfo = self:store1(db, dk, o.data, o)
   if not r then return nil, cmsg, cinfo end
   return true
end

function Backend:mpCreate(bucket, key, o)
   self:record("mpCreate")
   local objects, msg, info = self:bucketOf(bucket)
   if not objects then return nil, msg, info end
   self.store.uploads = self.store.uploads or {}
   local h = { bucket = bucket, key = key, parts = {}, opts = o or {} }
   self.store.uploads[h] = true
   return h
end

function Backend:mpPart(h, n, src, progress)
   self:record("mpPart")
   if not self.store.uploads[h] then
      return self:fail("NotFound", "NoSuchUpload", "no such upload", 404)
   end
   local data = readAll(src, progress)
   if not data then return errors.aborted(self.provider) end
   h.parts[n] = data
   return true
end

function Backend:mpComplete(h)
   self:record("mpComplete")
   if not self.store.uploads[h] then
      return self:fail("NotFound", "NoSuchUpload", "no such upload", 404)
   end
   self.store.uploads[h] = nil
   -- the parts in order of their numbers, which may have gaps; all but
   -- the last need minPart bytes, as with S3
   local numbers = {}
   for n in pairs(h.parts) do numbers[#numbers + 1] = n end
   table.sort(numbers)
   local datas, digests = {}, {}
   for i, n in ipairs(numbers) do
      local part = h.parts[n]
      if i < #numbers and #part < self.limits.minPart then
         return self:fail("Invalid", "EntityTooSmall", "part " .. n
                             .. " is smaller than minPart", 400)
      end
      datas[i], digests[i] = part, crypto.md5(part)
   end
   local r, msg, info = self:store1(h.bucket, h.key, table.concat(datas),
                                    h.opts)
   if not r then return nil, msg, info end
   -- the ETag of a multipart object, as S3 makes it
   r.etag = crypto.hex(crypto.md5(table.concat(digests))) .. "-"
      .. #numbers
   self.store.buckets[h.bucket][h.key].etag = r.etag
   return r
end

function Backend:mpAbort(h)
   self:record("mpAbort")
   self.store.uploads[h] = nil
   return true
end

function Backend:presign(bucket, key, o)
   self:record("presign")
   if not self.presignable then
      return self:fail("NotSupported", nil, "presign not supported")
   end
   return string.format("memory://%s/%s?method=%s&expires=%d", bucket, key,
                        o.method, o.expires)
end

-- every method can fail on demand (see inject); "deleteTree" is the
-- name of removeTree
for name, method in pairs({ head = "head", get = "get", put = "put",
                            delete = "delete", list = "list",
                            copy = "copy", mpCreate = "mpCreate",
                            mpPart = "mpPart", mpComplete = "mpComplete",
                            mpAbort = "mpAbort", presign = "presign",
                            removeTree = "deleteTree" }) do
   local real = Backend[name]
   Backend[name] = function(self, ...)
      local queue = self.faults[method]
      local f = queue and queue[1]
      if f then
         if f.skip > 0 then
            f.skip = f.skip - 1
         else
            table.remove(queue, 1)
            self:record(method)
            return self:fail(f.kind, f.code, "injected " .. f.code,
                             statusOfKind[f.kind])
         end
      end
      return real(self, ...)
   end
end

--- Number of unfinished multipart uploads.
function M.openUploads(b)
   local n = 0
   for _ in pairs(b.store.uploads or {}) do n = n + 1 end
   return n
end

return M
