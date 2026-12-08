-- The public API over core.http against the local test server in
-- spec/support/server.lua, which needs luv. The in-memory backend
-- calls progress functions once with the full size; curl reports
-- (0, 0) before the headers of a response, and (0, 0) all along when
-- the response has no Content-Length; these specs cover both.

local http = require("lcloud.core.http")
local lcloud = require("lcloud")
local files = require("spec.support.files")

local okLuv, luv = pcall(require, "luv")

if not okLuv then
   describe("lcloud over core.http", function()
      pending("needs luv for the local test server")
   end)
   return
end

local function startServer()
   local exe = luv.exepath()
   local cmd = string.format('"%s" "spec/support/server.lua"', exe)
   if package.config:sub(1, 1) == "\\" then cmd = '"' .. cmd .. '"' end
   local proc = assert(io.popen(cmd, "r"))
   local port = assert(tonumber(proc:read("l")), "server did not start")
   return proc, "http://127.0.0.1:" .. port
end

-- a backend whose get() goes through core.http to /bytes/<key> of the
-- test server, as the real backends do; enough for fs:read and
-- fs:download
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
      local status, h, body = self.http:request({
            url = base .. "/" .. route, sink = o.sink,
            progress = o.progress, idempotent = true })
      if not status then return nil, h, body end
      return true
   end
   return {
      new = function()
         return setmetatable({
               http = http.new({ provider = "srv" }),
               limits = { minPart = 5, maxPart = 1e9, maxParts = 10000,
                          maxSinglePut = 1e9 } }, B)
      end,
   }
end

describe("lcloud over core.http", function()
   local proc, base, fs

   setup(function()
      proc, base = startServer()
      package.loaded["spec.support.srv"] = serverBackend(base)
      lcloud.backends.srv = "spec.support.srv"
      lcloud.schemes.srv = "srv"
      fs = lcloud.new()
      assert(fs:auth("srv"))
   end)

   teardown(function()
      fs.backends.srv.http:close()
      http.new():request({ url = base .. "/quit" })
      proc:close()
      lcloud.backends.srv, lcloud.schemes.srv = nil, nil
   end)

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
