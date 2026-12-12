local crypto = require("lcloud.core.crypto")
local stream = require("lcloud.core.stream")

local function readAll(src, n)
   local out = {}
   while true do
      local s, err = src.read(n or 3)
      assert.is_nil(err)
      if not s then break end
      out[#out + 1] = s
   end
   return table.concat(out)
end

local files = require("spec.support.files")
local tmpName = files.tmpFile

describe("core.stream", function()
   after_each(files.removeAll)

   it("reads a string source, rewinds and digests", function()
      local src = stream.stringSource("hello world", "sha256")
      assert.are.equal(11, src.size)
      assert.are.equal("hello world", readAll(src))
      assert.are.equal(crypto.sha256("hello world"), src.digest())
      assert.is_true(src.rewind())
      assert.is_nil(src.digest())
      assert.are.equal("hello world", readAll(src, 100))
      assert.are.equal(crypto.sha256("hello world"), src.digest())
   end)

   describe("with a file", function()
      local path
      before_each(function()
         path = tmpName()
         local f = assert(io.open(path, "wb"))
         f:write("0123456789")
         f:close()
      end)
      after_each(function() os.remove(path) end)

      it("reads parts of it", function()
         assert.are.equal(10, stream.fileSize(path))
         local src = assert(stream.fileSource(path, 2, 5, "md5"))
         assert.are.equal(5, src.size)
         assert.are.equal("23456", readAll(src))
         assert.are.equal(crypto.md5("23456"), src.digest())
         assert.is_true(src.rewind())
         assert.are.equal("23456", readAll(src, 2))
         local all = assert(stream.fileSource(path))
         assert.are.equal("0123456789", readAll(all, 4))
      end)

      it("closes early", function()
         local src = assert(stream.fileSource(path))
         assert.are.equal("012", src.read(3))
         src.close()
         assert.is_true(src.rewind())
         assert.are.equal("0123456789", readAll(src))
      end)

      it("refuses ranges beyond the end", function()
         assert.has_error(function() stream.fileSource(path, 11) end,
                          "offset beyond the end of " .. path)
         assert.has_error(function() stream.fileSource(path, 5, 6) end,
                          "size beyond the end of " .. path)
      end)

      it("says when the file got shorter meanwhile", function()
         local src = assert(stream.fileSource(path, 0, 10))
         local f = assert(io.open(path, "wb"))
         f:write("0123")
         f:close()
         assert.are.equal("0123", src.read(100))
         local r, msg = src.read(100)
         assert.is_nil(r)
         assert.are.equal(path .. ": file shorter than expected", msg)
      end)

      it("says when the file is gone at the first read", function()
         local src = assert(stream.fileSource(path))
         os.remove(path)
         local r, msg = src.read(4)
         assert.is_nil(r)
         assert.is_string(msg)
      end)

      it("writes through a file sink", function()
         local out = tmpName()
         local sink, close = assert(stream.fileSink(out))
         sink("ab"); sink("cd")
         assert.is_true(close())
         local f = assert(io.open(out, "rb"))
         assert.are.equal("abcd", f:read("a"))
         f:close()
         os.remove(out)
      end)
   end)

   it("reports a missing file as a local NotFound", function()
      local r, msg, info = stream.fileSource("/no/such/dir/file.bin")
      assert.is_nil(r)
      assert.is_string(msg)
      assert.are.equal("local", info.provider)
      assert.are.equal("NotFound", info.kind)
      assert.are.equal("ReadError", info.code)
   end)

   it("reports a file without seek by its name", function()
      -- like a FIFO or a device: open works, seek does not; io.open is
      -- replaced, so that this runs the same on every system
      local realOpen = io.open
      local closed = 0
      for _, err in ipairs({ "Illegal seek", false }) do
         -- luacheck: push ignore 122
         io.open = function()
            return {
               seek = function() return nil, err or nil end,
               close = function() closed = closed + 1 end,
            }
         end
         local ok, size, msg = pcall(stream.fileSize, "pipe")
         io.open = realOpen
         -- luacheck: pop
         assert(ok, size)
         assert.is_nil(size)
         assert.are.equal("pipe: " .. (err or "cannot get the size"), msg)
      end
      assert.are.equal(2, closed)
      -- an upload of such a file fails as a local ReadError
      io.open = function()  -- luacheck: ignore 122
         return { seek = function() return nil, "Illegal seek" end,
                  close = function() end }
      end
      local ok, src, msg, info = pcall(stream.fileSource, "pipe")
      io.open = realOpen  -- luacheck: ignore 122
      assert(ok, src)
      assert.is_nil(src)
      assert.are.equal("pipe: Illegal seek", msg)
      assert.are.equal("local", info.provider)
      assert.are.equal("ReadError", info.code)
   end)

   it("reports a file sink that cannot be opened", function()
      local sink, msg, info = stream.fileSink("/no/such/dir/file.bin")
      assert.is_nil(sink)
      assert.is_string(msg)
      assert.are.equal("NotFound", info.kind)
      assert.are.equal("WriteError", info.code)
   end)

   it("reports a write that fails by the cause", function()
      -- a file whose writes are refused
      local realOpen = io.open
      local closed = false
      -- luacheck: push ignore 122
      io.open = function()
         return {
            write = function() return nil, "Permission denied" end,
            close = function() closed = true; return true end,
         }
      end
      local ok, sink, close = pcall(stream.fileSink, "any.bin")
      io.open = realOpen
      -- luacheck: pop
      assert(ok, sink)
      local r, msg, info = sink("data")
      assert.is_true(close())
      assert.is_true(closed)
      assert.is_nil(r)
      assert.are.equal("any.bin: Permission denied", msg)
      assert.are.equal("local", info.provider)
      assert.are.equal("AccessDenied", info.kind)
      assert.are.equal("WriteError", info.code)
   end)

   it("reports a file sink whose close fails", function()
      local realOpen = io.open
      -- luacheck: push ignore 122
      io.open = function()
         return { write = function() return true end,
                  close = function() return nil, "No space left" end }
      end
      local ok, sink, close = pcall(stream.fileSink, "any.bin")
      io.open = realOpen
      -- luacheck: pop
      assert(ok, sink)
      sink("data")
      local r, msg = close()
      assert.is_nil(r)
      assert.are.equal("No space left", msg)
   end)

   it("has no size for a directory", function()
      -- Windows does not open it; elsewhere it opens, but reading fails
      local size, msg = stream.fileSize(".")
      assert.is_nil(size)
      assert.is_string(msg)
   end)

   it("collects with a limit", function()
      local sink, result = stream.collector(5)
      assert.is_nil(sink("abc"))
      assert.are.equal("abc", result())
      local r, msg, info = sink("def")
      assert.is_nil(r)
      assert.is_string(msg)
      assert.are.equal("TooLarge", info.code)
   end)

   describe("progress", function()
      it("adds up parts and throttles", function()
         local calls = {}
         local t = stream.progress(function(done, total)
               calls[#calls + 1] = { done, total }
         end, 100, 1000)
         local p1 = t:part(0)
         assert.is_true(p1(10, 50))
         assert.is_true(p1(20, 50))     -- throttled
         assert.is_true(t:at(50))
         local p2 = t:part(50)
         assert.is_true(p2(10, 50))     -- throttled
         assert.is_true(t:at(100))      -- the end always comes through
         assert.are.same({ { 10, 100 }, { 100, 100 } }, calls)
      end)

      it("remembers an abort", function()
         local t = stream.progress(function() return false end, 10, 0)
         local p = t:part(0)
         assert.is_false(p(1, 10))
         assert.is_true(t.aborted)
         assert.is_false(p(2, 10))
         assert.is_false(t:at(10))
      end)

      it("passes the total of single transfers through", function()
         local seen
         local t = stream.progress(function(done, total)
               seen = { done, total }
         end, nil, 0)
         t:part(0)(5, 20)
         assert.are.same({ 5, 20 }, seen)
      end)

      it("waits until the total is known", function()
         local calls = {}
         local t = stream.progress(function(done, total)
               calls[#calls + 1] = { done, total }
         end, nil, 0)
         local p = t:part(0)
         assert.is_true(p(0, 0))        -- curl before the headers
         assert.are.same({}, calls)
         assert.is_true(p(10, 30))
         assert.is_true(p(30, 30))
         assert.is_true(t:at(30))       -- the last byte only once
         assert.are.same({ { 10, 30 }, { 30, 30 } }, calls)
      end)

      it("reports an empty transfer at the end", function()
         local calls = {}
         local t = stream.progress(function(done, total)
               calls[#calls + 1] = { done, total }
         end, nil, 0)
         assert.is_true(t:part(0)(0, 0))
         assert.is_true(t:at(0))
         assert.are.same({ { 0, 0 } }, calls)
      end)

      it("never goes back, e.g. after a start over", function()
         local calls = {}
         local t = stream.progress(function(done, total)
               calls[#calls + 1] = { done, total }
         end, nil, 0)
         t.total = 10                   -- known from the first response
         assert.is_true(t:part(0)(6, 10))
         local again = t:part(0)        -- the download starts over
         assert.is_true(again(3, 10))   -- not reported
         assert.is_true(again(6, 10))   -- not reported either
         assert.is_true(again(8, 10))
         assert.is_true(t:at(10))
         assert.are.same({ { 6, 10 }, { 8, 10 }, { 10, 10 } }, calls)
      end)

      it("works without a function", function()
         local t = stream.progress(nil, 10)
         assert.is_true(t:part(0)(5, 10))
         assert.is_true(t:at(10))
      end)
   end)
end)
