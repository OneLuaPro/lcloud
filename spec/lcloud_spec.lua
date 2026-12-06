-- The public API against the in-memory backend.

local lcloud = require("lcloud")
local memory = require("spec.support.memory")

-- register the in-memory backend under two providers, to test copies
-- across providers
lcloud.backends.memory = "spec.support.memory"
lcloud.backends.memory2 = "spec.support.memory"
lcloud.schemes.mem = "memory"
lcloud.schemes.mem2 = "memory2"

local files = require("spec.support.files")
local tmpFile, readFile = files.tmpFile, files.readFile

describe("lcloud", function()
   local fs, b

   before_each(function()
      fs = lcloud.new({ chunkSize = 4 })
      assert.is_true(fs:auth("memory", { buckets = { "b" },
                                         presign = true }))
      b = fs.backends.memory
   end)

   describe("auth", function()
      it("refuses unknown providers and bad cfg", function()
         assert.has_error(function() fs:auth("ftp") end)
         assert.has_error(function() fs:auth("memory", "key") end)
      end)

      it("needs auth before use", function()
         local fresh = lcloud.new()
         assert.has_error(function() fresh:exists("mem://b/x") end)
         assert.has_error(function() fs:exists("ftp://b/x") end)
         assert.has_error(function() fs:exists("relative/path") end)
      end)

      it("checks the backend interface", function()
         package.loaded["spec.support.broken"] = {
            new = function() return { limits = {} } end }
         lcloud.backends.broken = "spec.support.broken"
         assert.has_error(function() fs:auth("broken") end)
         lcloud.backends.broken = nil
      end)

      it("passes failures of the backend on", function()
         package.loaded["spec.support.failing"] = {
            new = function()
               return nil, "no key", { provider = "failing", kind = "Auth" }
            end }
         lcloud.backends.failing = "spec.support.failing"
         local ok, msg, info = fs:auth("failing")
         assert.is_nil(ok)
         assert.are.equal("no key", msg)
         assert.are.equal("Auth", info.kind)
         lcloud.backends.failing = nil
      end)

      it("refuses bad options", function()
         assert.has_error(function() lcloud.new("fast") end)
         assert.has_error(function() fs:ls("mem://b/", "deep") end)
      end)
   end)

   describe("write, read and stat", function()
      it("round-trips a string", function()
         assert.is_true(fs:write("mem://b/a.txt", "hello"))
         assert.are.equal("hello", fs:read("mem://b/a.txt"))
         assert.are.equal("ell", fs:read("mem://b/a.txt",
                                         { offset = 1, length = 3 }))
         assert.are.equal("llo", fs:read("mem://b/a.txt", { offset = 2 }))
         assert.are.equal("", fs:read("mem://b/a.txt", { length = 0 }))
         local st = assert(fs:stat("mem://b/a.txt"))
         assert.are.equal(5, st.size)
         assert.are.equal("file", st.mode)
         assert.are.equal("text/plain", st.contentType)
      end)

      it("limits what read returns", function()
         assert.is_true(fs:write("mem://b/big", string.rep("x", 100)))
         local r, msg, info = fs:read("mem://b/big", { maxBytes = 10 })
         assert.is_nil(r)
         assert.is_string(msg)
         assert.are.equal("TooLarge", info.code)
      end)

      it("writes large strings in parts", function()
         local data = string.rep("abc", 5)    -- 15 bytes, 4 per part
         assert.is_true(fs:write("mem://b/parts.bin", data))
         assert.are.equal(data, fs:read("mem://b/parts.bin"))
         local parts = 0
         for _, c in ipairs(b.calls) do
            if c == "mpPart" then parts = parts + 1 end
         end
         assert.are.equal(4, parts)
         assert.are.equal(0, memory.openUploads(b))
      end)

      it("reports missing objects", function()
         local r, msg, info = fs:read("mem://b/none")
         assert.is_nil(r)
         assert.is_string(msg)
         assert.are.equal("NotFound", info.kind)
         r, msg, info = fs:stat("mem://b/none")
         assert.is_nil(r)
         assert.is_string(msg)
         assert.are.equal("NotFound", info.kind)
         assert.has_error(function() fs:write("mem://b/dir/", "x") end)
         assert.has_error(function() fs:read("mem://b/dir/") end)
         assert.has_error(function() fs:read("mem://b") end)
         assert.has_error(function() fs:write("mem://b/x", 42) end)
      end)
   end)

   describe("exists, stat and ls on directories", function()
      before_each(function()
         for _, k in ipairs({ "d/a.csv", "d/b.csv", "d/sub/c.csv",
                              "d/sub/deep/e.txt", "top.txt" }) do
            assert(fs:write("mem://b/" .. k, k))
         end
      end)

      it("knows objects, prefixes and buckets", function()
         assert.is_true(fs:exists("mem://b/top.txt"))
         assert.is_true(fs:exists("mem://b/d"))
         assert.is_true(fs:exists("mem://b/d/"))
         assert.is_false(fs:exists("mem://b/nope"))
         assert.is_true(fs:exists("mem://b"))
         assert.is_false(fs:exists("mem://nobucket"))
         assert.are.equal("directory", fs:stat("mem://b/d").mode)
         assert.are.equal("directory", fs:stat("mem://b").mode)
      end)

      it("lists one level", function()
         local list = assert(fs:ls("mem://b/d"))
         local names = {}
         for _, e in ipairs(list) do
            names[#names + 1] = e.name .. ":" .. e.mode
         end
         assert.are.same({ "a.csv:file", "b.csv:file", "sub:directory" },
                         names)
         assert.are.equal("mem://b/d/a.csv", list[1].uri)
         assert.are.equal(7, list[1].size)
      end)

      it("lists recursively", function()
         local list = assert(fs:ls("mem://b/d/", { recursive = true }))
         assert.are.equal(4, #list)
         assert.are.equal("mem://b/d/sub/deep/e.txt", list[4].uri)
      end)

      it("globs", function()
         local found = {}
         for uri in assert(fs:glob("mem://b/d/**/*.csv")) do
            found[#found + 1] = uri
         end
         assert.are.same({ "mem://b/d/a.csv", "mem://b/d/b.csv",
                           "mem://b/d/sub/c.csv" }, found)
         found = {}
         for uri, e in assert(fs:glob("mem://b/d/*.csv")) do
            found[#found + 1] = uri
            assert.are.equal("file", e.mode)
         end
         assert.are.same({ "mem://b/d/a.csv", "mem://b/d/b.csv" }, found)
         found = {}
         for uri in assert(fs:glob("mem://b/d/[!a].csv")) do
            found[#found + 1] = uri
         end
         assert.are.same({ "mem://b/d/b.csv" }, found)
      end)

      it("removes recursively, and only when asked", function()
         assert.has_error(function() fs:rm("mem://b/d/") end)
         assert.is_true(fs:rm("mem://b/top.txt"))
         assert.is_true(fs:rm("mem://b/top.txt"))
         assert.is_true(fs:rm("mem://b/d", { recursive = true }))
         assert.are.same({}, fs:ls("mem://b/", { recursive = true }))
      end)
   end)

   describe("real folders (hierarchical namespace)", function()
      local hfs

      local function setupFs(deleteTree)
         hfs = lcloud.new()
         assert.is_true(hfs:auth("memory", { buckets = { "h" },
                                             folders = true,
                                             deleteTree = deleteTree }))
         for _, k in ipairs({ "a/b/c.txt", "a/b/d/e.txt", "a/f.txt" }) do
            assert(hfs:write("mem://h/" .. k, k))
         end
         assert(hfs:write("mem://h/empty/x.txt", "x"))
         assert(hfs:rm("mem://h/empty/x.txt"))   -- leaves folder "empty"
      end

      it("hides folders in listings and stats them as directories",
         function()
            setupFs(true)
            local list = assert(hfs:ls("mem://h/a", { recursive = true }))
            local keys = {}
            for _, e in ipairs(list) do keys[#keys + 1] = e.key end
            assert.are.same({ "a/b/c.txt", "a/b/d/e.txt", "a/f.txt" }, keys)
            local st = assert(hfs:stat("mem://h/a/b"))
            assert.are.equal("directory", st.mode)
            assert.are.equal("directory", hfs:stat("mem://h/empty").mode)
            assert.is_true(hfs:exists("mem://h/a/b"))
            assert.is_true(hfs:exists("mem://h/empty"))
            assert.is_true(hfs:exists("mem://h/a/"))
         end)

      it("removes a tree with deleteTree, folders included", function()
         setupFs(true)
         assert.is_true(hfs:rm("mem://h/a", { recursive = true }))
         local hb = hfs.backends.memory
         assert.is_nil(hb.store.buckets.h["a"])
         assert.is_nil(hb.store.buckets.h["a/b"])
         assert.is_false(hfs:exists("mem://h/a"))
         local trees = 0
         for _, c in ipairs(hb.calls) do
            if c == "deleteTree" then trees = trees + 1 end
         end
         assert.are.equal(1, trees)
      end)

      it("deletes children first without deleteTree, but cannot see "
            .. "folders", function()
         setupFs(false)
         local hb = hfs.backends.memory
         local order = {}
         local delete = hb.delete
         hb.delete = function(self, bucket, key)
            order[#order + 1] = key
            return delete(self, bucket, key)
         end
         -- the hidden folders a/b and a/b/d stay, so a cannot go: a
         -- backend with real folders must offer deleteTree
         local r, _, info = hfs:rm("mem://h/a", { recursive = true })
         assert.is_nil(r)
         assert.are.equal("Conflict", info.kind)
         assert.are.same({ "a/f.txt", "a/b/d/e.txt", "a/b/c.txt", "a" },
                         order)
      end)

      it("reports a folder that is not empty", function()
         setupFs(true)
         local r, _, info = hfs:rm("mem://h/a/b")
         assert.is_nil(r)
         assert.are.equal("Conflict", info.kind)
      end)
   end)

   describe("glob patterns", function()
      local m = lcloud.globMatch
      it("match like a shell", function()
         assert.is_true(m("*.csv", "a.csv"))
         assert.is_false(m("*.csv", "d/a.csv"))
         assert.is_true(m("**/*.csv", "a.csv"))
         assert.is_true(m("**/*.csv", "d/e/a.csv"))
         assert.is_true(m("d/**", "d/e/f"))
         assert.is_true(m("a?c", "abc"))
         assert.is_false(m("a?c", "a/c"))
         assert.is_true(m("[a-c]x", "bx"))
         assert.is_false(m("[a-c]x", "dx"))
         assert.is_true(m("[^a]x", "bx"))
         assert.is_true(m("a.b", "a.b"))
         assert.is_false(m("a.b", "axb"))
         assert.is_true(m("50%*", "50%off"))
      end)
   end)

   describe("upload and download", function()
      it("round-trips a file", function()
         local src = tmpFile("0123456789")
         assert.is_true(fs:upload(src, "mem://b/up/"))
         local name = src:match("([^/\\]+)$")
         assert.are.equal("0123456789", fs:read("mem://b/up/" .. name))
         local dst = tmpFile()
         assert.is_true(fs:download("mem://b/up/" .. name, dst))
         assert.are.equal("0123456789", readFile(dst))
         os.remove(src); os.remove(dst)
      end)

      it("reports progress across parts and aborts", function()
         local src = tmpFile(string.rep("z", 10))
         local seen = {}
         assert.is_true(fs:upload(src, "mem://b/p.bin", {
                                     progress = function(done, total)
                                        seen[#seen + 1] = done .. "/" .. total
                                     end }))
         assert.are.equal("10/10", seen[#seen])

         local r, msg, info = fs:upload(src, "mem://b/q.bin", {
                                           progress = function(done)
                                              return done < 4
                                           end })
         assert.is_nil(r)
         assert.are.equal("aborted", msg)
         assert.are.equal("Aborted", info.kind)
         assert.are.equal(0, memory.openUploads(b))
         assert.is_false(fs:exists("mem://b/q.bin"))
         os.remove(src)
      end)

      it("keeps the old file when a download fails", function()
         local dst = tmpFile("old")
         local r, _, info = fs:download("mem://b/missing", dst)
         assert.is_nil(r)
         assert.are.equal("NotFound", info.kind)
         assert.are.equal("old", readFile(dst))
         assert.is_nil(readFile(dst .. ".lcloud-part"))
         os.remove(dst)
      end)

      it("reports a missing local file", function()
         local r, _, info = fs:upload("/no/such/file", "mem://b/x")
         assert.is_nil(r)
         assert.are.equal("local", info.provider)
         assert.are.equal("NotFound", info.kind)
      end)
   end)

   describe("copy", function()
      it("copies on the server within a provider", function()
         assert(fs:write("mem://b/c1", "data"))
         assert.is_true(fs:copy("mem://b/c1", "mem://b/dir/"))
         assert.are.equal("data", fs:read("mem://b/dir/c1"))
         local copies = 0
         for _, c in ipairs(b.calls) do
            if c == "copy" then copies = copies + 1 end
         end
         assert.are.equal(1, copies)
      end)

      it("copies across providers through the client", function()
         assert.is_true(fs:auth("memory2", { provider = "memory2",
                                             buckets = { "o" } }))
         assert(fs:write("mem://b/c1", "across"))
         assert.is_true(fs:copy("mem://b/c1", "mem2://o/c2"))
         assert.are.equal("across", fs:read("mem2://o/c2"))
      end)
   end)

   describe("presign", function()
      it("checks options and passes them on", function()
         assert.are.equal("memory://b/x?method=PUT&expires=60",
                          fs:presign("mem://b/x",
                                     { method = "put", expires = 60 }))
         assert.has_error(function()
               fs:presign("mem://b/x", { method = "DELETE" })
         end)
         assert.has_error(function()
               fs:presign("mem://b/x", { expires = -1 })
         end)
      end)
   end)

   describe("CloudPath", function()
      it("calls the fs methods", function()
         local base = fs:path("mem://b/export/")
         local file = base / "data.txt"
         assert.is_true(file:write("cloud"))
         assert.is_true(file:exists())
         assert.are.equal("cloud", file:read())
         assert.are.equal(5, file:stat().size)
         assert.are.equal(1, #base:ls())
         local n = 0
         for _ in base:glob("*.txt") do n = n + 1 end
         assert.are.equal(1, n)
         assert.is_true(file:copyTo(base / "copy.txt"))
         local dst = tmpFile()
         assert.is_true(file:downloadTo(dst))
         assert.is_true((base / "again.txt"):uploadFrom(dst))
         assert.is_string(file:presign())
         assert.is_true(file:rm())
         assert.is_false(file:exists())
         os.remove(dst)
      end)
   end)
end)
