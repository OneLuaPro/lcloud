-- The public API over core.http against the local test server in
-- spec/support/server.lua, which needs luv. The in-memory backend
-- calls progress functions once with the full size; curl reports
-- (0, 0) before the headers of a response, and (0, 0) all along when
-- the response has no Content-Length; these specs cover both.

local errors = require("lcloud.core.errors")
local http = require("lcloud.core.http")
local util = require("lcloud.core.util")
local lcloud = require("lcloud")
local files = require("spec.support.files")

local okLuv, luv = pcall(require, "luv")

if not okLuv then
   describe("lcloud over core.http", function()
      pending("needs luv for the local test server")
   end)
   return
end

local testserver = require("spec.support.testserver")

-- a backend whose get() goes through core.http to /bytes/<key> of the
-- test server, as the real backends do; enough for fs:read and
-- fs:download. Like them, it sends range and ifVersion as Range and
-- If-Match, hands onMeta what the headers say and refuses a range
-- that did not come back as asked.
local function serverBackend(base)
   local B = {}
   B.__index = B
   local function nop() return true end
   for _, m in ipairs({ "head", "put", "delete", "list", "copy",
                        "mpCreate", "mpPart", "mpComplete", "mpAbort",
                        "presign" }) do
      B[m] = nop
   end
   -- a key "chunked/N" answers without Content-Length
   function B:get(_, key, o)
      local route = key:find("/", 1, true) and key or ("bytes/" .. key)
      local headers, first = {}, nil
      if o.range then
         first = o.range[1]
         headers.Range = "bytes=" .. first .. "-" .. (o.range[2] or "")
      end
      if o.ifVersion then
         headers["If-Match"] = '"' .. o.ifVersion .. '"'
      end
      local function onHeaders(st, h)
         local meta = util.getMeta(st, h)
         local whole = st == 200 and first == 0 and o.range[2] == nil
         if first and not whole and (st ~= 206 or meta.first ~= first) then
            return errors.fail("range ignored", {
                                  provider = "srv", kind = "Server",
                                  code = "BadResponse", retryable = false })
         end
         if o.onMeta then return o.onMeta(meta) end
         return true
      end
      local status, h, body = self.http:request({
            url = base .. "/" .. route, headers = headers, sink = o.sink,
            progress = o.progress, onHeaders = onHeaders,
            idempotent = true })
      if not status then return nil, h, body end
      if status >= 300 then
         return errors.fail("HTTP " .. status, {
                               provider = "srv", status = status,
                               kind = errors.kindOfStatus(status) })
      end
      return true
   end
   return {
      new = function()
         return setmetatable({
               http = http.new({ provider = "srv",
                                 sleep = function() end }),
               limits = { minPart = 5, maxPart = 1e9, maxParts = 10000,
                          maxSinglePut = 1e9 } }, B)
      end,
   }
end

describe("lcloud over core.http", function()
   local proc, base, fs

   setup(function()
      proc, base = testserver.start()
      package.loaded["spec.support.srv"] = serverBackend(base)
      lcloud.backends.srv = "spec.support.srv"
      lcloud.schemes.srv = "srv"
      fs = lcloud.new()
      assert(fs:auth("srv"))
   end)

   teardown(function()
      fs.backends.srv.http:close()
      testserver.stop(proc, base)
      lcloud.backends.srv, lcloud.schemes.srv = nil, nil
   end)

   after_each(files.removeAll)

   -- the calls of a progress function
   local function recorder()
      local calls = {}
      return calls, function(done, total)
         calls[#calls + 1] = { done, total }
      end
   end

   -- every call knows the total, and the last one is the last byte
   local function checkCalls(calls, n)
      assert.is_true(#calls > 0, "progress never called")
      for _, c in ipairs(calls) do
         assert.are.equal(n, c[2], "a call with total " .. c[2])
      end
      assert.are.same({ n, n }, calls[#calls])
      if #calls > 1 then
         assert.are_not.same(calls[#calls - 1], calls[#calls])
      end
   end

   it("reports the progress of read with the real total", function()
      local calls, fn = recorder()
      local data = assert(fs:read("srv://b/1000", { progress = fn }))
      assert.are.equal(1000, #data)
      checkCalls(calls, 1000)
   end)

   it("reports the progress of download with the real total", function()
      local target = files.tmpFile()
      local calls, fn = recorder()
      assert.is_true(fs:download("srv://b/3000000", target,
                                 { progress = fn }))
      os.remove(target)
      checkCalls(calls, 3000000)
   end)

   it("reports the end of a read without Content-Length", function()
      local calls, fn = recorder()
      local data = assert(fs:read("srv://b/chunked/200000",
                                  { progress = fn }))
      assert.are.equal(200000, #data)
      checkCalls(calls, 200000)
   end)

   it("reports the end of a download without Content-Length",
      function()
         local target = files.tmpFile()
         local calls, fn = recorder()
         assert.is_true(fs:download("srv://b/chunked/3000000", target,
                                    { progress = fn }))
         local f = assert(io.open(target, "rb"))
         local size = f:seek("end")
         f:close()
         os.remove(target)
         assert.are.equal(3000000, size)
         checkCalls(calls, 3000000)
      end)

   describe("a download that breaks off", function()
      local v1 = string.rep("0123456789", 10000)
      local v2 = string.rep("abcdefghij", 10000)

      -- the requests the test server got for an id of /cut
      local function hits(id)
         local _, _, body = fs.backends.srv.http:request({
               url = base .. "/hits/" .. id })
         return tonumber(body)
      end

      local function download(key, opts)
         local target = files.tmpFile()
         local ok, msg, info = fs:download("srv://b/" .. key, target, opts)
         local data = files.readFile(target)
         os.remove(target)
         return ok, msg, info, data
      end

      it("resumes from the next byte", function()
         local calls, fn = recorder()
         local ok, msg, _, data = download("cut/d1?after=30000",
                                           { progress = fn })
         assert.is_true(ok, msg)
         assert.are.equal(v1, data)
         assert.are.equal(2, hits("d1"))
         checkCalls(calls, 100000)
         for i = 2, #calls do
            assert.is_true(calls[i][1] > calls[i - 1][1])
         end
      end)

      it("resumes a read of a range", function()
         local data = assert(fs:read("srv://b/cut/r1?after=1000",
                                     { offset = 10, length = 5000 }))
         assert.are.equal(v1:sub(11, 5010), data)
         assert.are.equal(2, hits("r1"))
      end)

      it("starts over once when the object changed", function()
         local ok, msg, _, data = download("cut/c1?after=30000&change=1")
         assert.is_true(ok, msg)
         assert.are.equal(v2, data)
         -- the break, the resume (412), the new start
         assert.are.equal(3, hits("c1"))
      end)

      it("keeps the break when the server ignores the range", function()
         local ok, _, info = download("cut/n1?after=30000&norange=1")
         assert.is_nil(ok)
         assert.are.equal("PARTIAL_FILE", info.code)
         assert.are.equal(1, info.resumes)
         assert.are.equal(2, hits("n1"))
      end)

      it("does not resume without an ETag", function()
         local ok, _, info = download("cut/e1?after=30000&noetag=1")
         assert.is_nil(ok)
         assert.are.equal("Transport", info.kind)
         assert.is_nil(info.resumes)
         assert.are.equal(1, hits("e1"))
      end)

      it("does not resume with retries = 0", function()
         local fs0 = lcloud.new({ retries = 0 })
         assert(fs0:auth("srv"))
         local r, _, info = fs0:read("srv://b/cut/z1?after=30000")
         fs0.backends.srv.http:close()
         assert.is_nil(r)
         assert.are.equal("Transport", info.kind)
         assert.are.equal(1, hits("z1"))
      end)
   end)

   describe("an error raised in a progress function", function()
      local function boom(done)
         if done > 0 then error("boom", 0) end
      end

      it("goes through curl to the caller of read", function()
         assert.has_error(function()
               fs:read("srv://b/100000", { progress = boom })
         end, "boom")
         -- the client still works
         assert.are.equal(10, #assert(fs:read("srv://b/10")))
      end)

      it("goes through curl and leaves no part file", function()
         local target = files.tmpFile("old")
         assert.has_error(function()
               fs:download("srv://b/3000000", target, { progress = boom })
         end, "boom")
         -- the part file has a random name next to the target
         local dir = target:match("^(.*)[/\\]")
         local name = target:sub(#dir + 2)
         for entry in luv.fs_scandir_next, assert(luv.fs_scandir(dir)) do
            assert.is_nil(entry:find(name .. ".", 1, true), entry)
         end
         assert.are.equal("old", files.readFile(target))
         os.remove(target)
      end)
   end)
end)
