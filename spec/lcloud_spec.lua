-- The public API against the in-memory backend.

local lcloud = require("lcloud")
local memory = require("spec.support.memory")

local files = require("spec.support.files")
local tmpFile, readFile = files.tmpFile, files.readFile
local util = require("lcloud.core.util")

describe("lcloud", function()
   local fs, b
   -- the part and old files a test made; see leftovers
   local made, siblingName

   -- the in-memory backend under two providers, to test copies across
   -- providers; gone again after this file
   setup(function()
      lcloud.backends.memory = "spec.support.memory"
      lcloud.backends.memory2 = "spec.support.memory"
      lcloud.schemes.mem = "memory"
      lcloud.schemes.mem2 = "memory2"
   end)

   teardown(function()
      lcloud.backends.memory, lcloud.backends.memory2 = nil, nil
      lcloud.schemes.mem, lcloud.schemes.mem2 = nil, nil
   end)

   before_each(function()
      fs = lcloud.new({ chunkSize = 4 })
      assert.is_true(fs:auth("memory", { buckets = { "b" },
                                         presign = true }))
      b = fs.backends.memory
      made, siblingName = {}, util.siblingName
      util.siblingName = function(...)
         local name = siblingName(...)
         made[#made + 1] = name
         return name
      end
   end)

   after_each(function()
      util.siblingName = siblingName
      files.removeAll()
   end)

   -- the part and old files of the test that are still there
   local function leftovers()
      local out = {}
      for _, name in ipairs(made) do
         if readFile(name) then out[#out + 1] = name end
      end
      return out
   end

   describe("auth", function()
      it("refuses unknown providers and bad cfg", function()
         assert.has_error(function() fs:auth("ftp") end,
                          "unknown provider 'ftp'")
         assert.has_error(function() fs:auth("memory", "key") end,
                          "auth: cfg must be a table")
      end)

      it("needs auth before use", function()
         local fresh = lcloud.new()
         assert.has_error(function() fresh:exists("mem://b/x") end,
                          "no credentials for 'memory'; call"
                             .. " fs:auth('memory') first")
         assert.has_error(function() fs:exists("ftp://b/x") end,
                          "unknown scheme 'ftp'")
         assert.has_error(function() fs:exists("relative/path") end,
                          "not a cloud URI: 'relative/path'")
      end)

      it("checks the backend interface", function()
         -- a backend with all methods, and each time one thing missing
         local function full()
            local be = { limits = { minPart = 1, maxPart = 2,
                                    maxParts = 3, maxSinglePut = 4 } }
            for _, m in ipairs({ "head", "get", "put", "delete", "list",
                                 "copy", "mpCreate", "mpPart",
                                 "mpComplete", "mpAbort", "presign" }) do
               be[m] = function() end
            end
            return be
         end
         local fake
         package.loaded["spec.support.broken"] = {
            new = function() return fake end }
         lcloud.backends.broken = "spec.support.broken"
         local ok, err = pcall(function()
               fake = full()
               assert.is_true(fs:auth("broken"))
               for _, m in ipairs({ "head", "mpAbort", "presign" }) do
                  fake = full()
                  fake[m] = nil
                  assert.has_error(function() fs:auth("broken") end,
                                   "backend 'broken' lacks " .. m)
               end
               for _, f in ipairs({ "minPart", "maxSinglePut" }) do
                  fake = full()
                  fake.limits[f] = "1"
                  assert.has_error(function() fs:auth("broken") end,
                                   "backend 'broken' lacks limits." .. f)
               end
               fake = full()
               fake.limits = nil
               assert.has_error(function() fs:auth("broken") end,
                                "backend 'broken' lacks limits.minPart")
         end)
         lcloud.backends.broken = nil
         package.loaded["spec.support.broken"] = nil
         assert(ok, err)
      end)

      it("says when a backend module cannot be loaded", function()
         lcloud.backends.missing = "spec.support.no_such_backend"
         finally(function() lcloud.backends.missing = nil end)
         local ok, err = pcall(function() fs:auth("missing") end)
         assert.is_false(ok)
         assert.truthy(tostring(err):find(
                          "lcloud_spec.lua:%d+: backend for 'missing' is"
                             .. " not available: "), err)
      end)

      it("replaces the credentials on a second auth", function()
         assert(fs:write("mem://b/x", "x"))
         assert.is_true(fs:auth("memory", { buckets = { "c" } }))
         assert.are_not.equal(b, fs.backends.memory)
         assert.is_false(fs:exists("mem://c/x"))
         local r, _, info = fs:read("mem://b/x")
         assert.is_nil(r)
         assert.are.equal("NotFound", info.kind)
      end)

      it("passes failures of the backend on", function()
         package.loaded["spec.support.failing"] = {
            new = function()
               return nil, "no key", { provider = "failing", kind = "Auth" }
            end }
         lcloud.backends.failing = "spec.support.failing"
         finally(function()
               lcloud.backends.failing = nil
               package.loaded["spec.support.failing"] = nil
         end)
         local ok, msg, info = fs:auth("failing")
         assert.is_nil(ok)
         assert.are.equal("no key", msg)
         assert.are.equal("Auth", info.kind)
      end)
   end)

   describe("misuse found by a backend", function()
      it("reports a bucket name the backend refuses at the caller",
         function()
            assert(fs:auth("s3", { keyId = "AKID", secret = "x" }))
            local tmp = tmpFile("x")
            local bad = "s3://evil.example#/k"
            -- no tail calls, which would hide the caller
            for i, fn in ipairs({
                  function() fs:read(bad) end,
                  function() fs:write(bad, "x") end,
                  function() fs:upload(tmp, bad) end,
                  function() fs:download(bad, tmp) end,
                  function() fs:exists(bad) end,
                  function() fs:copy("mem://b/x", bad) end,
                  function() fs:presign(bad) end,
                  function() fs:path(bad):stat() end }) do
               local ok, err = pcall(fn)
               assert.is_false(ok, "call " .. i)
               assert.truthy(tostring(err):find("bucket name", 1, true),
                             err)
               assert.truthy(tostring(err):find("lcloud_spec", 1, true),
                             err)
            end
            os.remove(tmp)
      end)

      it("reports misuse found by a backend at the caller", function()
         local err = select(2, pcall(function()
               fs:auth("s3", { keyId = "AKID", secret = "x", region = 5 })
         end))
         assert.truthy(tostring(err):find("lcloud_spec", 1, true), err)
         assert.truthy(tostring(err):find("region", 1, true), err)
         -- GCS hands its cfg on to the S3 backend
         for _, cfg in ipairs({
               { keyId = 5, secret = "x" },
               { keyId = "GOOG1", secret = "x", endpoint = "nope" },
               { keyId = "GOOG1", secret = "x", urlStyle = "dns" } }) do
            err = select(2, pcall(function() fs:auth("gcs", cfg) end))
            assert.truthy(tostring(err):find("lcloud_spec", 1, true), err)
            assert.truthy(tostring(err):find("gcs: ", 1, true), err)
         end
         -- an internal error of a backend keeps its position
         package.loaded["spec.support.buggy"] = {
            new = function() error("internal bug") end }
         lcloud.backends.buggy = "spec.support.buggy"
         err = select(2, pcall(function() fs:auth("buggy") end))
         lcloud.backends.buggy = nil
         assert.truthy(tostring(err):find("lcloud_spec.lua:%d+: internal"),
                       err)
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
         assert.are.equal("Invalid", info.kind)
         assert.are.equal("TooLarge", info.code)
         -- the limit of lcloud.new
         local small = lcloud.new({ maxReadBytes = 50 })
         assert(small:auth("memory", { buckets = { "b" } }))
         assert(small:write("mem://b/big", string.rep("x", 100)))
         r, msg, info = small:read("mem://b/big")
         assert.is_nil(r, msg)
         assert.are.equal("TooLarge", info.code)
         assert.are.equal(50, #small:read("mem://b/big", { length = 50 }))
      end)

      it("guesses the content type by the suffix", function()
         for name, ctype in pairs({
               ["a.CSV"] = "text/csv", ["a.json"] = "application/json",
               ["d.v/a.parquet"] = "application/vnd.apache.parquet",
               ["a.unknown"] = "application/octet-stream",
               ["noSuffix"] = "application/octet-stream",
               ["a."] = "application/octet-stream" }) do
            assert(fs:write("mem://b/" .. name, "x"))
            assert.are.equal(ctype, fs:stat("mem://b/" .. name).contentType,
                             name)
         end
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

      it("checks offset and length itself", function()
         assert(fs:auth("s3", { keyId = "AKID", secret = "x" }))
         for _, o in ipairs({ { offset = -1 }, { length = -1 },
                              { offset = 1.5 }, { length = "2" },
                              { maxBytes = -1 } }) do
            local ok, err = pcall(function() fs:read("s3://b/k", o) end)
            assert.is_false(ok)
            assert.truthy(tostring(err):find("lcloud_spec", 1, true), err)
         end
      end)

      it("reads zero bytes with a HEAD", function()
         assert(fs:write("mem://b/z.txt", "data"))
         b.calls = {}
         assert.are.equal("", fs:read("mem://b/z.txt", { length = 0 }))
         assert.are.same({ "head" }, b.calls)
         local data, _, info = fs:read("mem://b/missing", { length = 0 })
         assert.is_nil(data)
         assert.are.equal("NotFound", info.kind)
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
      end)

      it("refuses a URI without an object and data that is no string",
         function()
            assert.has_error(function() fs:write("mem://b/dir/", "x") end,
                             "write: URI names no object")
            assert.has_error(function() fs:read("mem://b/dir/") end,
                             "read: URI names no object")
            assert.has_error(function() fs:read("mem://b") end,
                             "read: URI names no object")
            assert.has_error(function() fs:write("mem://b/x", 42) end,
                             "write: data must be a string")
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
         local other = lcloud.new()
         assert(other:auth("memory", { buckets = { "empty" } }))
         assert.is_true(other:exists("mem://empty"))
         assert.is_true(other:exists("mem://empty/"))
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
         -- a directory keeps its trailing slash
         assert.are.equal("mem://b/d/sub/", list[3].uri)
         assert.are.equal("d/sub/", list[3].key)
         assert.are.equal("sub", list[3].name)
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

      it("skips placeholder objects in recursive ls and glob", function()
         assert(b:put("b", "d/sub/", "", {}))
         local list = assert(fs:ls("mem://b/d/", { recursive = true }))
         assert.are.equal(4, #list)
         for _, e in ipairs(list) do
            assert.are_not.equal("/", e.key:sub(-1))
         end
         for uri in assert(fs:glob("mem://b/d/**")) do
            assert.are_not.equal("/", uri:sub(-1))
            assert.are_not.equal("mem://b/d/sub", uri)
         end
         -- rm still removes them
         assert(fs:rm("mem://b/d/", { recursive = true }))
         assert.is_nil(b.store.buckets.b["d/sub/"])
      end)

      it("removes recursively, and only when asked", function()
         assert.has_error(function() fs:rm("mem://b/d/") end,
                          "rm: 'mem://b/d/' is a directory; pass"
                             .. " recursive = true")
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

      it("finds an empty folder also with a trailing slash", function()
         setupFs(true)
         assert.is_true(hfs:exists("mem://h/empty/"))
         local st = assert(hfs:stat("mem://h/empty/"))
         assert.are.equal("directory", st.mode)
         assert.is_false(hfs:exists("mem://h/none/"))
         assert.is_false(hfs:exists("mem://h/a/f.txt/"))
         local r, _, info = hfs:stat("mem://h/none/")
         assert.is_nil(r)
         assert.are.equal("NotFound", info.kind)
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

      it("take [ without ] literally and ** for no level", function()
         assert.is_true(m("a[b", "a[b"))
         assert.is_false(m("a[b", "ab"))
         assert.is_true(m("[!a]x", "bx"))
         assert.is_false(m("[!a]x", "ax"))
         assert.is_false(m("[a-c]", "/"))
         assert.is_true(m("a/**/b", "a/b"))
         assert.is_true(m("a/**/b", "a/x/y/b"))
         assert.is_false(m("a/**/b", "a/xb"))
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
         assert.are.equal(1, #made)
         assert.are.same({}, leftovers())
         os.remove(dst)
      end)

      it("leaves an existing directory alone", function()
         -- two ways to the same end: on Windows the directory does not
         -- open and the rename of the part file onto it fails;
         -- elsewhere it opens, but reading from it fails. Both give
         -- WriteError
         local okLuv, luv = pcall(require, "luv")
         if not okLuv then
            pending("needs luv for mkdir")
            return
         end
         assert(fs:write("mem://b/r.txt", "new"))
         local dir = tmpFile()
         assert(luv.fs_mkdir(dir, tonumber("755", 8)))
         local r, _, info = fs:download("mem://b/r.txt", dir)
         local isDir = luv.fs_stat(dir)
         local old
         for _, name in ipairs(made) do
            if luv.fs_stat(name) then
               old = name
               luv.fs_rmdir(name)
            end
         end
         luv.fs_rmdir(dir)
         assert.is_nil(r)
         assert.are.equal("local", info.provider)
         assert.are.equal("WriteError", info.code)
         assert.are.equal("directory", isDir and isDir.type)
         assert.is_nil(old)
      end)

      it("keeps the old file when the rename fails", function()
         assert(fs:write("mem://b/r.txt", "new"))
         local dst = tmpFile("old")
         -- luacheck: push ignore 122
         -- only the move of the new data onto the target fails
         local rename = os.rename
         os.rename = function(a, c)
            if a:find("%.lcloud%-part$") then
               return nil, "rename denied"
            end
            return rename(a, c)
         end
         local ok, r, msg, info = pcall(fs.download, fs, "mem://b/r.txt",
                                        dst)
         os.rename = rename
         -- luacheck: pop
         assert.is_true(ok, r)
         assert.is_nil(r)
         assert.are.equal("rename denied", msg)
         assert.are.equal("local", info.provider)
         assert.are.equal("WriteError", info.code)
         assert.are.equal("old", readFile(dst))
         assert.are.same({}, leftovers())
         -- without a failure, the new file replaces the old one
         assert.is_true(fs:download("mem://b/r.txt", dst))
         assert.are.equal("new", readFile(dst))
         assert.are.same({}, leftovers())
         os.remove(dst)
      end)

      it("replaces a file in one rename outside Windows", function()
         -- on Windows the old file is moved aside first
         local windows = package.config:sub(1, 1) == "\\"
         assert(fs:write("mem://b/r.txt", "new"))
         local dst = tmpFile("old")
         -- luacheck: push ignore 122
         local rename = os.rename
         local moves = {}
         -- the suffixes, without their random part
         local function suffix(p)
            return (p:sub(#dst + 1):gsub("^%.%x+%.", "."))
         end
         os.rename = function(a, c)
            moves[#moves + 1] = suffix(a) .. ">" .. suffix(c)
            return rename(a, c)
         end
         local ok, r, msg = pcall(fs.download, fs, "mem://b/r.txt", dst)
         os.rename = rename
         -- luacheck: pop
         assert.is_true(ok, r)
         assert.is_true(r, msg)
         assert.are.equal("new", readFile(dst))
         assert.are.same({}, leftovers())
         if windows then
            assert.are.same({ ">.lcloud-old", ".lcloud-part>" }, moves)
         else
            assert.are.same({ ".lcloud-part>" }, moves)
         end
         os.remove(dst)
      end)

      it("reports a target that cannot be replaced", function()
         assert(fs:write("mem://b/r.txt", "new"))
         local dst = tmpFile("old")
         -- luacheck: push ignore 122
         local rename = os.rename
         os.rename = function() return nil, "rename denied" end
         local ok, r, msg, info = pcall(fs.download, fs, "mem://b/r.txt",
                                        dst)
         os.rename = rename
         -- luacheck: pop
         assert.is_true(ok, r)
         assert.is_nil(r)
         assert.are.equal("rename denied", msg)
         assert.are.equal("local", info.provider)
         assert.are.equal("WriteError", info.code)
         assert.are.equal("old", readFile(dst))
         assert.are.same({}, leftovers())
         os.remove(dst)
      end)

      it("reports a file that cannot be closed", function()
         assert(fs:write("mem://b/r.txt", "new"))
         local dst = tmpFile()
         local stream = require("lcloud.core.stream")
         local fileSink = stream.fileSink
         stream.fileSink = function(path)
            local sink, close = fileSink(path)
            return sink, function()
               close()
               return nil, "disk full"
            end
         end
         local ok, r, msg, info = pcall(fs.download, fs, "mem://b/r.txt",
                                        dst)
         stream.fileSink = fileSink
         assert.is_true(ok, r)
         assert.is_nil(r)
         assert.are.equal("disk full", msg)
         assert.are.equal("local", info.provider)
         assert.are.equal("WriteError", info.code)
         assert.is_nil(readFile(dst))
         assert.are.equal(1, #made)
         assert.are.same({}, leftovers())
      end)

      it("names the old file when it cannot be put back", function()
         -- the way of Windows, on any system: the target is moved
         -- aside, the new data cannot take its place, and the target
         -- cannot go back
         assert(fs:write("mem://b/r.txt", "new"))
         local dst = tmpFile("old")
         -- luacheck: push ignore 122
         local rename, windows = os.rename, util.windows
         os.rename = function(a, c)
            if c == dst then return nil, "rename denied" end
            return rename(a, c)
         end
         util.windows = true
         local ok, r, msg, info = pcall(fs.download, fs, "mem://b/r.txt",
                                        dst)
         os.rename, util.windows = rename, windows
         -- luacheck: pop
         assert.is_true(ok, r)
         assert.is_nil(r)
         local old = info.oldFile
         assert.is_string(old)
         assert.truthy(old:find("%.lcloud%-old$"), old)
         assert.are.equal("rename denied; the old file is kept as " .. old,
                          msg)
         assert.are.equal("WriteError", info.code)
         assert.are.equal("old", readFile(old))
         assert.is_nil(readFile(dst))
         -- only the old file is left
         assert.are.same({ old }, leftovers())
         os.remove(old)
      end)

      it("leaves part and old files of others alone", function()
         -- names that another download might use: the old fixed ones
         -- and, for the next download, the random ones
         assert(fs:write("mem://b/r.txt", "new"))
         local dst = tmpFile("old")
         local foreign = { dst .. ".lcloud-part", dst .. ".lcloud-old" }
         for _, name in ipairs(foreign) do
            local f = assert(io.open(name, "wb"))
            f:write("foreign")
            f:close()
         end
         assert.is_true(fs:download("mem://b/r.txt", dst))
         assert.are.equal("new", readFile(dst))
         for _, name in ipairs(foreign) do
            assert.are.equal("foreign", readFile(name), name)
            os.remove(name)
         end
         -- each download gets a name of its own next to the target
         assert.is_true(fs:download("mem://b/r.txt", dst))
         assert.are_not.equal(made[1], made[#made])
         for _, name in ipairs(made) do
            assert.are.equal(dst, name:sub(1, #dst))
            local suffix = name:sub(#dst + 1):match("^%.%x+(%..*)$")
            assert.truthy(suffix == ".lcloud-part"
                             or suffix == ".lcloud-old", name)
         end
         assert.are.same({}, leftovers())
         os.remove(dst)
      end)

      it("reports a missing local file", function()
         local r, _, info = fs:upload("/no/such/file", "mem://b/x")
         assert.is_nil(r)
         assert.are.equal("local", info.provider)
         assert.are.equal("NotFound", info.kind)
         assert.are.equal("ReadError", info.code)
      end)

      it("downloads into a directory under the name of the object",
         function()
            assert(fs:write("mem://b/sub/name.txt", "named"))
            local dir = tmpFile():match("^(.*)[/\\]")
            local target = dir .. "/name.txt"
            finally(function() os.remove(target) end)
            -- "\\" separates only on Windows
            local seps = { "/" }
            if package.config:sub(1, 1) == "\\" then seps[2] = "\\" end
            for _, sep in ipairs(seps) do
               os.remove(target)
               assert.is_true(fs:download("mem://b/sub/name.txt",
                                          dir .. sep))
               assert.are.equal("named", readFile(target), sep)
            end
      end)

      it("wants a local path as a string", function()
         assert(fs:write("mem://b/s.txt", "x"))
         assert.has_error(function() fs:upload(42, "mem://b/u.txt") end,
                          "upload: local path must be a string")
         assert.has_error(function() fs:download("mem://b/s.txt", {}) end,
                          "download: local path must be a string")
         assert.has_error(function()
               fs:download("mem://b/dir/", tmpFile())
         end, "download: URI names no object")
      end)
   end)

   describe("copy", function()
      it("needs an object as the source", function()
         assert.has_error(function()
               fs:copy("mem://b/dir/", "mem://b/x")
         end, "copy: source names no object")
      end)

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

      it("keeps content type and metadata across providers", function()
         assert.is_true(fs:auth("memory2", { provider = "memory2",
                                             buckets = { "o" } }))
         assert(fs:write("mem://b/a.dat", "data", {
                           contentType = "text/x-test",
                           metadata = { origin = "spec" } }))
         local seen = {}
         assert.is_true(fs:copy("mem://b/a.dat", "mem2://o/", {
                                   progress = function(done, total)
                                      seen[#seen + 1] = done .. "/" .. total
                                   end }))
         local st = assert(fs:stat("mem2://o/a.dat"))
         assert.are.equal("text/x-test", st.contentType)
         assert.are.equal("spec", st.metadata.origin)
         assert.are.equal("4/4", seen[#seen])
         local r, _, info = fs:copy("mem://b/none", "mem2://o/")
         assert.is_nil(r)
         assert.are.equal("NotFound", info.kind)
      end)

      describe("through a temporary file", function()
         local okLuv, luv = pcall(require, "luv")
         local env, dir

         -- the names in the temporary directory
         local function left()
            local names = {}
            for name in luv.fs_scandir_next, luv.fs_scandir(dir) do
               names[#names + 1] = name
            end
            return names
         end

         before_each(function()
            if not okLuv then return end
            -- the temporary directory of the system, by its own rules
            dir = assert(luv.fs_mkdtemp(luv.os_tmpdir()
                                           .. "/lcloud-spec-XXXXXX"))
            env = { TMPDIR = dir, TEMP = dir, TMP = dir }
            stub(util, "var", function(name) return env[name] end)
            assert.is_true(fs:auth("memory2", { provider = "memory2",
                                                buckets = { "o" } }))
            assert(fs:write("mem://b/t.txt", "data"))
         end)

         after_each(function()
            if not okLuv then return end
            util.var:revert()
            for _, name in ipairs(left()) do os.remove(dir .. "/" .. name) end
            luv.fs_rmdir(dir)
         end)

         if not okLuv then
            pending("needs luv")
            return
         end

         it("leaves nothing behind", function()
            assert.is_true(fs:copy("mem://b/t.txt", "mem2://o/"))
            assert.are.same({}, left())
            -- a failure of the upload: the bucket is missing
            local r, _, info = fs:copy("mem://b/t.txt", "mem2://none/")
            assert.is_nil(r)
            assert.are.equal("NotFound", info.kind)
            assert.are.same({}, left())
         end)

         it("leaves nothing behind after an abort", function()
            -- in the download
            local r, _, info = fs:copy("mem://b/t.txt", "mem2://o/", {
                                          progress = function()
                                             return false
                                          end })
            assert.is_nil(r)
            assert.are.equal("Aborted", info.kind)
            assert.are.same({}, left())
            -- in the upload, after the last byte of the download
            local calls = 0
            r, _, info = fs:copy("mem://b/t.txt", "mem2://o/", {
                                    progress = function()
                                       calls = calls + 1
                                       return calls < 2
                                    end })
            assert.is_nil(r)
            assert.are.equal("Aborted", info.kind)
            assert.are.equal(2, calls)
            assert.is_nil(fs:read("mem2://o/t.txt"))
            assert.are.same({}, left())
         end)

         it("leaves nothing behind when an error is raised", function()
            fs.backends.memory2.put = function() error("boom") end
            assert.has_error(function()
                  fs:copy("mem://b/t.txt", "mem2://o/")
            end, "boom")
            assert.are.same({}, left())
         end)

         it("reports a temporary file that cannot be made", function()
            -- outside Windows making the file fails, on Windows opening
            -- it; the failure is the same
            local missing = dir .. "/no/such/dir"
            env.TMPDIR, env.TEMP, env.TMP = missing, missing, missing
            local r, _, info = fs:copy("mem://b/t.txt", "mem2://o/")
            assert.is_nil(r)
            assert.are.equal("local", info.provider)
            assert.are.equal("NotFound", info.kind)
            assert.are.equal("WriteError", info.code)
            assert.is_nil(fs:read("mem2://o/t.txt"))
            assert.are.same({}, left())
         end)
      end)
   end)

   describe("presign", function()
      it("checks options and passes them on", function()
         assert.are.equal("memory://b/x?method=PUT&expires=60",
                          fs:presign("mem://b/x",
                                     { method = "put", expires = 60 }))
         assert.has_error(function()
               fs:presign("mem://b/x", { method = "DELETE" })
         end, "presign: method must be GET or PUT")
         assert.has_error(function()
               fs:presign("mem://b/x", { expires = -1 })
         end, "presign: expires must be at least 1 second")
         assert.has_error(function()
               fs:presign("mem://b/x", { expires = 0.5 })
         end, "presign: expires must be at least 1 second")
         -- values that no date can hold are misuse, not a raw error
         for _, e in ipairs({ math.huge, 2 ^ 63, math.maxinteger,
                              1e15 }) do
            local ok, err = pcall(function()
                  fs:presign("mem://b/x", { expires = e })
            end)
            assert.is_false(ok)
            assert.truthy(tostring(err):find("lcloud_spec.lua:%d+: "
                                                .. "presign: expires"), err)
         end
         assert.are.equal("memory://b/x?method=GET&expires=1",
                          fs:presign("mem://b/x", { expires = 1.9 }))
      end)

      it("signs GET for an hour by default, objects only", function()
         assert.are.equal("memory://b/x?method=GET&expires=3600",
                          fs:presign("mem://b/x"))
         assert.has_error(function() fs:presign("mem://b/dir/") end,
                          "presign: URI names no object")
      end)

      it("passes NotSupported of the backend on", function()
         local plain = lcloud.new()
         assert(plain:auth("memory", { buckets = { "b" } }))
         local url, msg, info = plain:presign("mem://b/x")
         assert.is_nil(url)
         assert.is_string(msg)
         assert.are.equal("NotSupported", info.kind)
      end)
   end)

   describe("CloudPath", function()
      local base, file

      before_each(function()
         base = fs:path("mem://b/export/")
         file = base / "data.txt"
         assert.is_true(file:write("cloud"))
      end)

      it("writes, reads and stats", function()
         assert.is_true(file:exists())
         assert.are.equal("cloud", file:read())
         assert.are.equal(5, file:stat().size)
      end)

      it("lists and globs", function()
         assert.are.equal(1, #base:ls())
         local n = 0
         for _ in base:glob("*.txt") do n = n + 1 end
         assert.are.equal(1, n)
      end)

      it("copies, downloads and uploads", function()
         assert.is_true(file:copyTo(base / "copy.txt"))
         assert.are.equal("cloud", fs:read("mem://b/export/copy.txt"))
         local dst = tmpFile()
         assert.is_true(file:downloadTo(dst))
         assert.are.equal("cloud", readFile(dst))
         assert.is_true((base / "again.txt"):uploadFrom(dst))
         assert.are.equal("cloud", fs:read("mem://b/export/again.txt"))
      end)

      it("presigns and removes", function()
         assert.are.equal("memory://b/export/data.txt?method=GET"
                             .. "&expires=3600", file:presign())
         assert.is_true(file:rm())
         assert.is_false(file:exists())
      end)

      it("treats a path with a trailing slash as a directory", function()
         local src = tmpFile("a,b\n")
         local name = src:match("([^/\\]+)$")
         local dir = fs:path("mem://b/dir/")
         assert.is_true(dir:uploadFrom(src))
         assert.is_true(fs:exists("mem://b/dir/" .. name))
         assert.is_false(fs:exists("mem://b/dir/dir"))
         assert.are.equal("directory", fs:stat("mem://b/dir").mode)
         assert(fs:write("mem://b/src.txt", "x"))
         assert.is_true(fs:path("mem://b/src.txt"):copyTo(
                           fs:path("mem://b/target/")))
         assert.is_true(fs:exists("mem://b/target/src.txt"))
         assert.has_error(function() dir:rm() end,
                          "rm: 'mem://b/dir/' is a directory; pass"
                             .. " recursive = true")
         assert.has_error(function() dir:read() end,
                          "read: URI names no object")
         local n = 0
         for _ in dir:glob("*") do n = n + 1 end
         assert.are.equal(1, n)
         assert.is_true(dir:rm({ recursive = true }))
         assert.is_false(fs:exists("mem://b/dir/" .. name))
         os.remove(src)
      end)
   end)

   describe("an error raised in a progress function", function()
      local function boom(done)
         if done > 0 then error("boom", 0) end
      end

      it("aborts a multipart upload and closes the file", function()
         local src = tmpFile(string.rep("u", 10))
         assert.has_error(function()
               fs:upload(src, "mem://b/m.bin", { progress = boom })
         end, "boom")
         assert.are.equal(0, memory.openUploads(b))
         assert.are.equal("mpAbort", b.calls[#b.calls])
         assert.is_false(fs:exists("mem://b/m.bin"))
         -- the file is closed, so it can go (Windows refuses otherwise)
         assert.is_true(os.remove(src))
      end)

      it("leaves no part file after a download", function()
         assert(fs:write("mem://b/d.txt", "new data"))
         local dst = tmpFile("old")
         assert.has_error(function()
               fs:download("mem://b/d.txt", dst, { progress = boom })
         end, "boom")
         assert.are.equal(1, #made)
         assert.are.same({}, leftovers())
         assert.are.equal("old", readFile(dst))
         os.remove(dst)
      end)

      it("reaches the caller of read", function()
         assert(fs:write("mem://b/r.txt", "data"))
         assert.has_error(function()
               fs:read("mem://b/r.txt", { progress = boom })
         end, "boom")
         assert.are.equal("data", fs:read("mem://b/r.txt"))
      end)
   end)

   describe("a download that breaks off", function()
      local data = "0123456789"

      -- an fs with `retries` and the memory backend under `b`
      local function withRetries(n)
         fs = lcloud.new({ retries = n })
         assert.is_true(fs:auth("memory", { buckets = { "b" } }))
         b = fs.backends.memory
      end

      local function gets()
         local n = 0
         for _, c in ipairs(b.calls) do
            if c == "get" then n = n + 1 end
         end
         return n
      end

      before_each(function()
         assert(fs:write("mem://b/x", data))
         b.calls = {}
      end)

      it("resumes from the next byte", function()
         b:cut(4)
         b:cut(3)
         local dst = tmpFile("old")
         assert.is_true(fs:download("mem://b/x", dst))
         assert.are.equal(data, readFile(dst))
         assert.are.equal(3, gets())
         assert.are.same({}, leftovers())
         os.remove(dst)
      end)

      it("gets the budget back after enough progress", function()
         -- each break comes after 8 MiB, the most bytes a break may
         -- cost before the budget is whole again
         withRetries(1)
         local big = string.rep("x", 3 * 8 * 1024 * 1024 + 10)
         assert(fs:write("mem://b/big", big))
         for _ = 1, 3 do b:cut(8 * 1024 * 1024) end
         local got = assert(fs:read("mem://b/big",
                                    { maxBytes = #big }))
         assert.is_true(got == big)
      end)

      it("gives up after retries resumes without progress", function()
         withRetries(2)
         assert(fs:write("mem://b/x", data))
         for _ = 1, 3 do b:cut(1) end
         local dst = tmpFile("old")
         local r, msg, info = fs:download("mem://b/x", dst)
         assert.is_nil(r)
         assert.are.equal("transfer closed with outstanding read data"
                             .. " remaining", msg)
         assert.are.equal("Transport", info.kind)
         assert.are.equal(2, info.resumes)
         assert.are.equal("old", readFile(dst))
         assert.are.same({}, leftovers())
         os.remove(dst)
      end)

      it("does not resume with retries = 0", function()
         withRetries(0)
         assert(fs:write("mem://b/x", data))
         b:cut(5)
         local r, _, info = fs:read("mem://b/x")
         assert.is_nil(r)
         assert.are.equal("PARTIAL_FILE", info.code)
         assert.is_nil(info.resumes)
      end)

      it("starts over once when the object changed", function()
         b:cut(6, function() assert(b:put("b", "x", "abcdefghij", {})) end)
         local calls = {}
         local got = assert(fs:read("mem://b/x", {
                                       progress = function(done, total)
                                          calls[#calls + 1] = { done,
                                                                total }
                                       end }))
         assert.are.equal("abcdefghij", got)
         -- the break, the resume (412), the new start; done never
         -- goes back, and the total stays the size
         assert.are.equal(3, gets())
         assert.are.same({ { 6, 10 }, { 10, 10 } }, calls)
      end)

      it("fails when the object changes once more", function()
         -- enough budget for more: only the rule of one start over
         -- ends it
         withRetries(5)
         assert(fs:write("mem://b/x", data))
         b:cut(6, function() assert(b:put("b", "x", "abcdefghij", {})) end)
         b:cut(2, function() assert(b:put("b", "x", "ABCDEFGHIJ", {})) end)
         local dst = tmpFile("old")
         local r, msg, info = fs:download("mem://b/x", dst)
         assert.is_nil(r)
         assert.truthy(msg:find("^object changed during download: "))
         assert.are.equal("Conflict", info.kind)
         assert.are.equal(412, info.status)
         assert.are.equal(2, info.resumes)
         assert.are.equal("old", readFile(dst))
         assert.are.same({}, leftovers())
         os.remove(dst)
      end)

      it("does not resume without a version", function()
         fs = lcloud.new()
         assert.is_true(fs:auth("memory", { buckets = { "b" },
                                            noVersion = true }))
         b = fs.backends.memory
         assert(fs:write("mem://b/x", data))
         b:cut(5)
         local r, _, info = fs:read("mem://b/x")
         assert.is_nil(r)
         assert.are.equal("Transport", info.kind)
         assert.are.equal(1, gets())
      end)

      it("is done when the break comes after the last byte", function()
         b:cut(10)
         assert.are.equal(data, fs:read("mem://b/x"))
         assert.are.equal(1, gets())
      end)

      it("resumes a read of a range", function()
         b:cut(2)
         b:cut(1)
         assert.are.equal("23456", fs:read("mem://b/x",
                                           { offset = 2, length = 5 }))
         assert.are.equal(3, gets())
         -- maxBytes counts the bytes of all requests
         b:cut(6)
         local r, _, info = fs:read("mem://b/x", { maxBytes = 8 })
         assert.is_nil(r)
         assert.are.equal("TooLarge", info.code)
      end)

      it("resumes the download of a copy between providers", function()
         assert.is_true(fs:auth("memory2", { provider = "memory2",
                                             buckets = { "o" } }))
         b:cut(3)
         assert.is_true(fs:copy("mem://b/x", "mem2://o/x"))
         assert.are.equal(data, fs:read("mem2://o/x"))
         assert.are.equal(2, gets())
      end)

      it("passes an error of progress on while it resumes", function()
         -- the wait lets the tracker call progress again at once
         b:cut(4, function() util.sleep(0.15) end)
         local dst = tmpFile("old")
         assert.has_error(function()
               fs:download("mem://b/x", dst, {
                              progress = function(done)
                                 if done > 4 then error("boom", 0) end
                              end })
         end, "boom")
         assert.are.equal(2, gets())
         assert.are.equal("old", readFile(dst))
         assert.are.same({}, leftovers())
         os.remove(dst)
      end)
   end)

   describe("options", function()
      it("refuses bad options", function()
         assert.has_error(function() lcloud.new("fast") end,
                          "lcloud.new: options must be a table")
         assert.has_error(function() fs:ls("mem://b/", "deep") end,
                          "ls: options must be a table")
      end)

      it("refuses unknown fields in opts", function()
         local tmp = tmpFile()
         assert(fs:write("mem://b/o.txt", "x"))
         local calls = {
            function() lcloud.new({ timout = 5 }) end,
            function() fs:write("mem://b/o.txt", "x", { contentTyp = "t" })
            end,
            function() fs:read("mem://b/o.txt", { lenght = 1 }) end,
            function() fs:ls("mem://b/", { recursiv = true }) end,
            function() fs:download("mem://b/o.txt", tmp, { progres = 1 })
            end,
            function() fs:upload(tmp, "mem://b/u.txt", { chunksize = 5 })
            end,
            function() fs:copy("mem://b/o.txt", "mem://b/p", { x = 1 }) end,
            function() fs:presign("mem://b/o.txt", { expire = 60 }) end,
            function() fs:rm("mem://b/o.txt", { recursiv = true }) end,
            function() fs:path("mem://b/o.txt"):read({ lenght = 1 }) end,
         }
         for i, fn in ipairs(calls) do
            local ok, err = pcall(fn)
            assert.is_false(ok, "call " .. i)
            assert.truthy(tostring(err):find("unknown option", 1, true),
                          err)
            -- the error points at this file, not into lcloud
            assert.truthy(tostring(err):find("lcloud_spec", 1, true), err)
         end
         os.remove(tmp)
      end)

      it("checks the options of lcloud.new", function()
         assert.are.equal(60, lcloud.defaults.timeout)
         assert.are.equal(3, lcloud.defaults.retries)
         local fresh = lcloud.new()
         assert.are.equal(60, fresh.opts.timeout)
         assert.are.equal(3, fresh.opts.retries)
         fresh = lcloud.new({ timeout = 5, retries = 0, chunkSize = 8e6 })
         assert.are.equal(5, fresh.opts.timeout)
         assert.are.equal(0, fresh.opts.retries)
         assert.are.equal(8000000, fresh.chunkSize)
         local function typed(name, want, got)
            return string.format("lcloud.new: option '%s' must be a %s,"
                                    .. " not a %s", name, want, got)
         end
         local function count(name, min)
            return string.format("lcloud.new: %s must be a whole number"
                                    .. " >= %d", name, min)
         end
         for _, case in ipairs({
               { { chunkSize = "8M" }, typed("chunkSize", "number",
                                             "string") },
               { { chunkSize = 0 }, count("chunkSize", 1) },
               { { timeout = "60" }, typed("timeout", "number", "string") },
               { { timeout = 0 }, count("timeout", 1) },
               { { timeout = 0.5 }, count("timeout", 1) },
               { { retries = -1 }, count("retries", 0) },
               { { retries = 1.5 }, count("retries", 0) },
               { { maxReadBytes = {} }, typed("maxReadBytes", "number",
                                              "table") },
               { { proxy = 1 }, typed("proxy", "string", "number") },
               { { caInfo = true }, typed("caInfo", "string", "boolean") },
         }) do
            assert.has_error(function() lcloud.new(case[1]) end, case[2])
         end
      end)

      it("hands caInfo to the HTTP client of every backend", function()
         local ca = "/etc/my-ca.pem"
         local fresh = lcloud.new({ caInfo = ca })
         assert(fresh:auth("s3", { keyId = "AKID", secret = "x" }))
         assert(fresh:auth("gcs", { keyId = "GOOG", secret = "x" }))
         assert(fresh:auth("azure", { accountName = "acct",
                                      accountKey = "a2V5" }))
         for _, p in ipairs({ "s3", "gcs", "azure" }) do
            assert.are.equal(ca, fresh.backends[p].http.caInfo, p)
         end
      end)

      it("must have the right types", function()
         assert(fs:write("mem://b/o.txt", "x"))
         local tmp = tmpFile("x")
         local calls = {
            function() fs:read("mem://b/o.txt", { progress = true }) end,
            function() fs:read("mem://b/o.txt", { offset = "1" }) end,
            function() fs:write("mem://b/o.txt", "x", { metadata = "m" })
            end,
            function() fs:write("mem://b/o.txt", "x", { contentType = 5 })
            end,
            function() fs:write("mem://b/o.txt", "x", { chunkSize = 4.5 })
            end,
            function() fs:upload(tmp, "mem://b/u", { chunkSize = 0 }) end,
            function() fs:upload(tmp, "mem://b/u", { metadata = { 1 } })
            end,
            function()
               fs:upload(tmp, "mem://b/u", { metadata = { a = {} } })
            end,
            function() fs:ls("mem://b/", { recursive = 1 }) end,
            function() fs:rm("mem://b/o.txt", { recursive = "yes" }) end,
            function() fs:presign("mem://b/o.txt", { method = 5 }) end,
            function() fs:copy("mem://b/o.txt", "mem://b/p",
                               { progress = {} }) end,
            function() fs:download("mem://b/o.txt", tmp,
                                   { progress = "print" }) end,
         }
         for i, fn in ipairs(calls) do
            local ok, err = pcall(fn)
            assert.is_false(ok, "call " .. i)
            assert.truthy(tostring(err):find("must be", 1, true), err)
            assert.truthy(tostring(err):find("lcloud_spec", 1, true), err)
         end
         -- numbers are fine as metadata values
         assert.is_true(fs:write("mem://b/n.txt", "x",
                                 { metadata = { n = 5 } }))
         os.remove(tmp)
      end)

      it("must not break header lines", function()
         for _, o in ipairs({ { contentType = "text/plain\r\nX-A: b" },
                              { metadata = { a = "1\nX-A: b" } },
                              { metadata = { ["a\r\nX-A"] = "b" } },
                              { metadata = { a = "1\0" } },
                              { metadata = { ["a b"] = "1" } },
                              { metadata = { ["a:"] = "1" } },
                              { metadata = { ["a\tb"] = "1" } } }) do
            local ok, err = pcall(fs.write, fs, "mem://b/h.txt", "x", o)
            assert.is_false(ok)
            assert.truthy(tostring(err):find("CR, LF or NUL", 1, true)
                             or tostring(err):find("metadata name", 1, true),
                          err)
            local fn = function() fs:write("mem://b/h.txt", "x", o) end
            err = select(2, pcall(fn))
            assert.truthy(tostring(err):find("lcloud_spec", 1, true), err)
         end
         assert.is_false(fs:exists("mem://b/h.txt"))
      end)
   end)

   describe("multipart uploads", function()
      it("cap a chunkSize above the largest part", function()
         -- parts of at most 1 KiB, objects in one piece up to 2 KiB
         local small = lcloud.new({ chunkSize = 1024 ^ 2 })
         assert(small:auth("memory", { buckets = { "b" }, limits = {
                                          maxPart = 1024,
                                          maxSinglePut = 2048 } }))
         local data = string.rep("p", 2500)
         assert.is_true(small:write("mem://b/big.bin", data))
         assert.are.equal(data, small:read("mem://b/big.bin"))
         local parts = 0
         for _, c in ipairs(small.backends.memory.calls) do
            if c == "mpPart" then parts = parts + 1 end
         end
         assert.are.equal(3, parts)
      end)

      it("tell when the abort fails too", function()
         b.mpAbort = function()
            return nil, "upload still open", { provider = "memory",
                                               kind = "Server" }
         end
         local r, msg, info = fs:write("mem://b/a.bin", "0123456789", {
                                          progress = function(done)
                                             return done < 4
                                          end })
         assert.is_nil(r)
         assert.are.equal("aborted; abort failed: upload still open", msg)
         assert.are.equal("Aborted", info.kind)
         assert.is_true(info.abortFailed)
         -- without a failure of the abort, there is no note
         b.mpAbort = nil
         r, msg, info = fs:write("mem://b/a.bin", "0123456789", {
                                    progress = function(done)
                                       return done < 4
                                    end })
         assert.is_nil(r)
         assert.are.equal("aborted", msg)
         assert.is_nil(info.abortFailed)
      end)
   end)

   describe("local files", function()
      it("refuses to upload a directory", function()
         -- Linux and macOS open a directory, Windows does not; both end
         -- in a local failure that names it
         local dir = tmpFile():match("^(.*)[/\\]")
         local r, msg, info = fs:upload(dir, "mem://b/dir.bin")
         assert.is_nil(r)
         assert.truthy(msg:find(dir, 1, true), msg)
         assert.are.equal("local", info.provider)
         assert.are.equal("ReadError", info.code)
         assert.are.equal(0, memory.openUploads(b))
      end)
   end)

   describe("keys", function()
      it("keep a backslash as a character", function()
         assert(fs:write("mem://b/x\\y", "bs"))
         assert.is_true(fs:copy("mem://b/x\\y", "mem://b/d/"))
         assert.are.equal("bs", fs:read("mem://b/d/x\\y"))
         local names = {}
         for _, e in ipairs(fs:ls("mem://b/d/")) do
            names[#names + 1] = e.name
         end
         assert.are.same({ "x\\y" }, names)
      end)

      it("may be given as CloudPath", function()
         local p = fs:path("mem://b/cp/a.txt")
         local d = fs:path("mem://b/cp/")
         assert.is_true(fs:write(p, "cp"))
         assert.is_true(fs:exists(p))
         assert.are.equal("cp", fs:read(p))
         assert.are.equal(2, fs:stat(p).size)
         assert.are.equal("mem://b/cp/a.txt", fs:ls(d)[1].uri)
         assert.are.equal("mem://b/cp/a.txt", fs:glob(d / "*.txt")())
         assert.is_true(fs:copy(p, d / "b.txt"))
         local tmp = tmpFile()
         assert.is_true(fs:download(d / "b.txt", tmp))
         assert.is_true(fs:upload(tmp, d))
         assert.is_string(fs:presign(p))
         assert.are.equal(p, fs:path(p))
         assert.is_true(fs:rm(d, { recursive = true }))
         assert.is_false(fs:exists(p))
         os.remove(tmp)
      end)
   end)

   -- how often the backend saw a method
   local function calls(be, name)
      local n = 0
      for _, c in ipairs(be.calls) do
         if c == name then n = n + 1 end
      end
      return n
   end

   -- a failure of the service with this kind, as the backend sent it
   local function failed(kind, r, msg, info)
      assert.is_nil(r)
      assert.are.equal("injected " .. kind, msg)
      assert.are.equal(kind, info.kind)
      assert.are.equal("memory", info.provider)
   end

   describe("failures of the service", function()
      before_each(function()
         assert(fs:write("mem://b/d/o.txt", "x"))
      end)

      it("reach the caller of exists, not as false", function()
         b:inject("head", "AccessDenied")
         failed("AccessDenied", fs:exists("mem://b/d/o.txt"))
         b:inject("list", "AccessDenied")
         failed("AccessDenied", fs:exists("mem://b/d/"))
         -- the HEAD of an empty real folder, after an empty listing
         b:inject("head", "Server")
         failed("Server", fs:exists("mem://b/e/"))
         -- a missing bucket is just not there
         assert.is_false(fs:exists("mem://none/x"))
      end)

      it("reach the caller of stat", function()
         b:inject("head", "AccessDenied")
         failed("AccessDenied", fs:stat("mem://b/d/o.txt"))
         b:inject("list", "Server")
         failed("Server", fs:stat("mem://b/d/"))
         b:inject("head", "Throttled")
         failed("Throttled", fs:stat("mem://b/e/"))
      end)

      it("reach the caller of ls and glob", function()
         b:inject("list", "AccessDenied")
         failed("AccessDenied", fs:ls("mem://b/d/"))
         b:inject("list", "Server")
         failed("Server", fs:glob("mem://b/d/*.txt"))
         b:inject("list", "Throttled")
         failed("Throttled", fs:ls("mem://b/d/", { recursive = true }))
      end)

      it("make ls and glob on a missing bucket fail as NotFound",
         function()
            local r, _, info = fs:ls("mem://none/")
            assert.is_nil(r)
            assert.are.equal("NotFound", info.kind)
            assert.are.equal("NoSuchBucket", info.code)
            r, _, info = fs:glob("mem://none/*.txt")
            assert.is_nil(r)
            assert.are.equal("NotFound", info.kind)
      end)

      it("reach the caller of rm", function()
         b:inject("delete", "AccessDenied")
         failed("AccessDenied", fs:rm("mem://b/d/o.txt"))
         assert.is_true(fs:exists("mem://b/d/o.txt"))
         -- recursive without deleteTree: the listing, then a delete
         b:inject("list", "Server")
         failed("Server", fs:rm("mem://b/d/", { recursive = true }))
         b:inject("delete", "Server")
         failed("Server", fs:rm("mem://b/d/", { recursive = true }))
         assert.is_true(fs:exists("mem://b/d/o.txt"))
         -- with deleteTree
         local t = lcloud.new()
         assert(t:auth("memory", { buckets = { "b" }, deleteTree = true }))
         local tb = t.backends.memory
         assert(t:write("mem://b/d/o.txt", "x"))
         tb:inject("deleteTree", "Server")
         failed("Server", t:rm("mem://b/d/", { recursive = true }))
         assert.is_true(t:exists("mem://b/d/o.txt"))
      end)
   end)

   describe("failures of a multipart upload", function()
      -- 10 bytes in parts of 4
      local data = "0123456789"

      it("make nothing when mpCreate fails", function()
         b:inject("mpCreate", "AccessDenied")
         failed("AccessDenied", fs:write("mem://b/m.bin", data))
         assert.are.equal(0, calls(b, "mpPart"))
         assert.are.equal(0, calls(b, "mpAbort"))
         assert.are.equal(0, memory.openUploads(b))
      end)

      it("abort the upload when a part fails", function()
         b:inject("mpPart", "Server", nil, 1)
         failed("Server", fs:write("mem://b/m.bin", data))
         assert.are.equal(2, calls(b, "mpPart"))
         assert.are.equal(1, calls(b, "mpAbort"))
         assert.are.equal(0, memory.openUploads(b))
         assert.is_false(fs:exists("mem://b/m.bin"))
      end)

      it("abort the upload when the completion fails", function()
         b:inject("mpComplete", "Conflict")
         failed("Conflict", fs:write("mem://b/m.bin", data))
         assert.are.equal(3, calls(b, "mpPart"))
         assert.are.equal(1, calls(b, "mpAbort"))
         assert.are.equal(0, memory.openUploads(b))
         assert.is_false(fs:exists("mem://b/m.bin"))
      end)

      it("abort the upload when a part of the file cannot be opened",
         function()
            local stream = require("lcloud.core.stream")
            local src = tmpFile(data)
            local fileSource = stream.fileSource
            stream.fileSource = function(path, offset, len)
               if offset > 0 then
                  return stream.localFailure(path .. ": gone", "ReadError")
               end
               return fileSource(path, offset, len)
            end
            local ok, r, msg, info = pcall(fs.upload, fs, src,
                                           "mem://b/m.bin")
            stream.fileSource = fileSource
            os.remove(src)
            assert.is_true(ok, r)
            assert.is_nil(r)
            assert.are.equal(src .. ": gone", msg)
            assert.are.equal("local", info.provider)
            assert.are.equal("ReadError", info.code)
            assert.are.equal(1, calls(b, "mpPart"))
            assert.are.equal(1, calls(b, "mpAbort"))
            assert.are.equal(0, memory.openUploads(b))
      end)
   end)

   describe("part sizes", function()
      -- an fs with the given limits and chunkSize
      local function sized(limits, chunkSize)
         local t = lcloud.new({ chunkSize = chunkSize })
         assert(t:auth("memory", { buckets = { "b" }, limits = limits }))
         return t, t.backends.memory
      end

      it("grow to whole MiB beyond maxParts", function()
         -- 2.5 MiB in at most 2 parts: 1.25 MiB, raised to 2 MiB
         local t, tb = sized({ maxParts = 2, maxPart = 4 * 1024 ^ 2,
                               maxSinglePut = 8 }, 4)
         local big = string.rep("m", math.floor(2.5 * 1024 ^ 2))
         assert.is_true(t:write("mem://b/big.bin", big))
         assert.are.equal(2, calls(tb, "mpPart"))
         assert.are.equal(big, t:read("mem://b/big.bin"))
      end)

      it("fail as TooLarge when even that exceeds maxPart", function()
         local t, tb = sized({ maxParts = 2, maxPart = 1024 ^ 2,
                               maxSinglePut = 8 }, 4)
         local r, msg, info = t:write("mem://b/big.bin",
                                      string.rep("m", 2.5 * 1024 ^ 2))
         assert.is_nil(r)
         assert.are.equal("object too large for the provider", msg)
         assert.are.equal("Invalid", info.kind)
         assert.are.equal("TooLarge", info.code)
         assert.are.equal("memory", info.provider)
         assert.are.equal(0, calls(tb, "mpCreate"))
      end)

      it("follow chunkSize per call, raised to minPart", function()
         local t, tb = sized({ minPart = 4, maxSinglePut = 8 }, 4)
         -- default 4: three parts; per call 5: two
         assert.is_true(t:write("mem://b/a.bin", "0123456789"))
         assert.are.equal(3, calls(tb, "mpPart"))
         local src = tmpFile("0123456789")
         assert.is_true(t:upload(src, "mem://b/b.bin", { chunkSize = 5 }))
         os.remove(src)
         assert.are.equal(5, calls(tb, "mpPart"))
         assert.are.equal("0123456789", t:read("mem://b/b.bin"))
         -- chunkSize 2 below minPart 4: parts of 4 again
         assert.is_true(t:write("mem://b/c.bin", "0123456789",
                                { chunkSize = 2 }))
         assert.are.equal(8, calls(tb, "mpPart"))
      end)
   end)
end)
