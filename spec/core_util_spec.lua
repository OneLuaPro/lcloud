local util = require("lcloud.core.util")

describe("core.util", function()
   it("encodes URIs as AWS and Azure sign them", function()
      assert.are.equal("dir/a%20b%2B%C3%A4~.txt",
                       util.uriEncode("dir/a b+ä~.txt", true))
      assert.are.equal("dir%2Fa", util.uriEncode("dir/a"))
      assert.are.equal("A-Z_a.z~09", util.uriEncode("A-Z_a.z~09"))
      assert.are.equal("dir/a b+ä", util.uriDecode("dir/a%20b%2B%C3%A4"))
   end)

   it("encodes and trims the same in any locale", function()
      -- in a single-byte locale %w and %s may take bytes above 127,
      -- e.g. 0xE4 ("\195\164" in UTF-8) or 0xA0 (no-break space);
      -- signatures must not change with the locale
      local s3 = require("lcloud.backend.s3")
      local old = os.setlocale()
      local set
      for _, l in ipairs({ "de_DE.ISO-8859-1", "de_DE.iso88591",
                           "German_Germany.1252" }) do
         set = os.setlocale(l)
         if set then break end
      end
      if not set then
         -- in the C locale the test would prove nothing
         pending("no single-byte locale such as de_DE.ISO-8859-1")
         return
      end
      local ok, err = pcall(function()
            for c = 128, 255 do
               local ch = string.char(c)
               assert.are.equal(string.format("%%%02X", c),
                                util.uriEncode(ch))
               assert.are.equal(ch .. " x " .. ch,
                                s3.trimHeader(" " .. ch .. " x " .. ch))
            end
            assert.are.equal("a b", s3.trimHeader(" \ta \t b\t "))
      end)
      os.setlocale(old)
      assert(ok, err)
   end)

   it("names files next to a target without taking existing ones",
      function()
         local crypto = require("lcloud.core.crypto")
         local files = require("spec.support.files")
         local path = files.tmpFile()
         local taken = path .. ".000000000000.lcloud-old"
         local f = assert(io.open(taken, "wb"))
         f:write("foreign")
         f:close()
         -- the first random name is the one that exists
         local random, n = crypto.random, 0
         crypto.random = function(k)
            n = n + 1
            return string.rep(n == 1 and "\0" or "\1", k)
         end
         local ok, name = pcall(util.siblingName, path, ".lcloud-old")
         crypto.random = random
         assert(ok, name)
         assert.are.equal(path .. ".010101010101.lcloud-old", name)
         assert.is_nil(io.open(name, "rb"))
         assert.are.equal("foreign", files.readFile(taken))
         os.remove(taken)
         -- two calls give two names
         assert.are_not.equal(util.siblingName(path, ".lcloud-part"),
                              util.siblingName(path, ".lcloud-part"))
   end)

   it("names temporary files with randomness of its own", function()
      -- scripts with the same seed must not get the same names
      math.randomseed(1)
      local a = util.tmpName()
      math.randomseed(1)
      local b = util.tmpName()
      -- a fresh random seed again (Lua 5.4 and later), not one that
      -- repeats within a second
      math.randomseed()
      assert.are_not.equal(a, b)
      assert.is_truthy(a:find("lcloud%-%d+%-%x+%.tmp$"), a)
   end)

   it("builds sorted query strings", function()
      assert.are.equal("lifecycle=", util.queryString({ lifecycle = "" }))
      assert.are.equal("max-keys=2&prefix=J",
                       util.queryString({ prefix = "J", ["max-keys"] = 2 }))
      assert.are.equal("a=&b=x%2Fy",
                       util.queryString({ b = "x/y", a = true }))
      assert.are.equal("", util.queryString({}))
   end)

   it("formats times in UTC", function()
      local t = util.timegm(2013, 5, 24)
      assert.are.equal(1369353600, t)
      assert.are.equal("20130524T000000Z", util.amzDate(t))
      assert.are.equal("2013-05-24T00:00:00Z", util.isoDate(t))
      local t2 = util.timegm(2025, 12, 5, 12, 0, 0)
      assert.are.equal("Fri, 05 Dec 2025 12:00:00 GMT", util.httpDate(t2))
   end)

   it("reads version, size and first byte of a GET response",
      function()
         assert.are.same({ version = "abc", size = 100, first = 0 },
                         util.getMeta(200, { etag = '"abc"',
                                             ["content-length"] = "100" }))
         assert.are.same({ version = "0x8D", size = 100, first = 10 },
                         util.getMeta(206, {
                                         etag = '"0x8D"',
                                         ["content-length"] = "90",
                                         ["content-range"] =
                                            "bytes 10-99/100" }))
         -- a weak or missing ETag gives no version; an unknown total
         -- no size
         assert.are.same({ size = 5, first = 0 },
                         util.getMeta(200, { etag = 'W/"abc"',
                                             ["content-length"] = "5" }))
         assert.are.same({ first = 10 },
                         util.getMeta(206, { ["content-range"] =
                                                "bytes 10-99/*" }))
         assert.are.same({ first = 0 }, util.getMeta(200, {}))
   end)

   it("parses HTTP and ISO dates", function()
      local t = util.timegm(2025, 12, 5, 12, 0, 0)
      assert.are.equal(t, util.parseHttpDate("Fri, 05 Dec 2025 12:00:00 GMT"))
      assert.are.equal(t, util.parseIsoDate("2025-12-05T12:00:00Z"))
      assert.are.equal(t, util.parseIsoDate("2025-12-05T12:00:00.123Z"))
      assert.are.equal(t, util.parseIsoDate("2025-12-05T13:00:00+01:00"))
      assert.is_nil(util.parseIsoDate("yesterday"))
      assert.is_nil(util.parseHttpDate("soon"))
      -- RFC 850 and asctime-like forms, two-digit years
      assert.are.equal(t, util.parseHttpDate("Friday, 05-Dec-25 12:00:00"
                                                .. " GMT"))
      assert.are.equal(util.timegm(1999, 12, 5, 12, 0, 0),
                       util.parseHttpDate("Sunday, 05-Dec-99 12:00:00 GMT"))
      assert.is_nil(util.parseHttpDate("Fri, 05 Foo 2025 12:00:00 GMT"))
      -- offsets west of UTC, without a colon; garbage at the end
      assert.are.equal(t, util.parseIsoDate("2025-12-05T07:00:00-05:00"))
      assert.are.equal(t, util.parseIsoDate("2025-12-05T07:00:00-0500"))
      assert.is_nil(util.parseIsoDate("2025-12-05T12:00:00Zjunk"))
      assert.is_nil(util.parseIsoDate("2025-12-05T12:00:00+1"))
   end)

   it("agrees with os.time for UTC dates", function()
      local now = os.time()
      local d = os.date("!*t", now)
      assert.are.equal(now, util.timegm(d.year, d.month, d.day, d.hour,
                                        d.min, d.sec))
      assert.are.equal(0, util.timegm(1970, 1, 1))
      assert.are.equal(951782400, util.timegm(2000, 2, 29))
   end)

   it("has a clock and sleeps", function()
      local t0 = util.now()
      util.sleep(0.05)
      local slept = util.now() - t0
      assert.is_true(slept >= 0.04, slept)
      t0 = util.now()
      util.sleep(0)
      util.sleep(-1)
      assert.is_true(util.now() - t0 < 0.04)
   end)

   it("reads the environment, an empty value as unset", function()
      local env = { SET = "value", EMPTY = "" }
      local getenv = stub(os, "getenv", function(name) return env[name] end)
      local set, empty, unset = util.var("SET"), util.var("EMPTY"),
         util.var("UNSET")
      getenv:revert()
      assert.are.equal("value", set)
      assert.is_nil(empty)
      assert.is_nil(unset)
   end)

   describe("temporary files", function()
      -- Windows only names the file in TEMP; elsewhere the file is made
      -- in TMPDIR with mode 0600
      local windows = package.config:sub(1, 1) == "\\"
      local okLuv, luv = pcall(require, "luv")
      local env, dir

      before_each(function()
         env = {}
         if okLuv then
            -- the temporary directory of the system, by its own rules
            dir = assert(luv.fs_mkdtemp(luv.os_tmpdir()
                                           .. "/lcloud-spec-XXXXXX"))
         end
         stub(util, "var", function(name) return env[name] end)
      end)

      after_each(function()
         util.var:revert()
         if dir then
            for name in luv.fs_scandir_next, luv.fs_scandir(dir) do
               os.remove(dir .. "/" .. name)
            end
            luv.fs_rmdir(dir)
            dir = nil
         end
      end)

      if not okLuv then
         pending("needs luv")
         return
      end

      local function isIn(d, name)
         return name:sub(1, #d + #"/lcloud-") == d .. "/lcloud-"
      end

      it("picks the directory by the rules of the system", function()
         local first, second = "TEMP", "TMP"
         if not windows then first, second = "TMPDIR", "TEMP" end
         env.TMPDIR, env.TEMP, env.TMP = "/no/such/a", "/no/such/b",
            "/no/such/c"
         env[first] = dir
         local a = assert(util.tmpFile())
         local b = assert(util.tmpFile())
         assert.are_not.equal(a, b)
         assert.is_true(isIn(dir, a), a)
         -- the next variable counts when the first is unset
         env[first] = nil
         env[second] = dir
         assert.is_true(isIn(dir, assert(util.tmpFile())))
         -- Windows does not make the file, the others do
         assert.are.equal(not windows, luv.fs_stat(a) ~= nil)
      end)

      it("makes a private file outside Windows", function()
         if windows then
            pending("Linux only")
            return
         end
         env.TMPDIR = dir
         local a = assert(util.tmpFile())
         local st = assert(luv.fs_stat(a))
         assert.are.equal("file", st.type)
         assert.are.equal(0, st.size)
         assert.are.equal(tonumber("600", 8), st.mode & tonumber("777", 8))
      end)

      it("fails in a directory that does not exist", function()
         local missing = dir .. "/no/such/dir"
         env.TMPDIR, env.TEMP, env.TMP = missing, missing, missing
         local name, msg = util.tmpFile()
         if windows then
            -- the name comes back; opening it fails
            assert.is_true(isIn(missing, name))
            assert.is_nil(io.open(name, "wb"))
         else
            assert.is_nil(name)
            assert.is_string(msg)
         end
      end)

      it("works with a luv that has no fs_mkstemp", function()
         -- luv before libuv 1.34; the rest of luv stays usable
         local old = {}
         for k, v in pairs(luv) do old[k] = v end
         old.fs_mkstemp = nil
         local realUtil = package.loaded["lcloud.core.util"]
         package.loaded["lcloud.core.util"] = nil
         package.loaded.luv = old
         local ok, plain = pcall(require, "lcloud.core.util")
         package.loaded.luv = luv
         package.loaded["lcloud.core.util"] = realUtil
         assert(ok, plain)
         plain.var = function(name) return env[name] end
         env.TMPDIR, env.TEMP = dir, dir
         local name = assert(plain.tmpFile())
         if windows then
            -- Windows never used fs_mkstemp: a name in TEMP
            assert.is_true(isIn(dir, name))
            return
         end
         -- os.tmpname makes the file in /tmp, not in TMPDIR
         local st = luv.fs_stat(name)
         os.remove(name)
         assert.are.equal("/tmp/", name:sub(1, 5))
         assert.are.equal("file", st and st.type)
      end)

      it("works without luv", function()
         local realUtil = package.loaded["lcloud.core.util"]
         package.loaded["lcloud.core.util"] = nil
         package.loaded.luv = nil
         package.preload.luv = function() error("no luv here") end
         local ok, plain = pcall(require, "lcloud.core.util")
         package.preload.luv = nil
         package.loaded.luv = luv
         package.loaded["lcloud.core.util"] = realUtil
         assert(ok, plain)
         if windows then
            -- the same as with luv: a name in TEMP
            plain.var = function(name) return env[name] end
            env.TEMP = dir
            assert.is_true(isIn(dir, assert(plain.tmpFile())))
            return
         end
         -- os.tmpname makes the file in /tmp, with mode 0600
         local name = assert(plain.tmpFile())
         local st = luv.fs_stat(name)
         os.remove(name)
         assert.are.equal("/tmp/", name:sub(1, 5))
         assert.are.equal("file", st and st.type)
         assert.are.equal(tonumber("600", 8), st.mode & tonumber("777", 8))
      end)
   end)
end)
