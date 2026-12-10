--- The contract every backend must keep, as busted tests.
--
-- A backend's spec runs it with its own settings:
--
--     require("spec.contract")({
--        name = "s3 against the fake S3",
--        provider = "s3",
--        new = function() return require("lcloud.backend.s3").new(cfg) end,
--        bucket = "lcloud-test",
--     })
--
-- The scenarios follow the probes: basic functions, listing with pages,
-- errors, presigned URLs, multipart upload and abort. Each object goes
-- below a fresh prefix, which is removed at the end. The multipart
-- scenarios upload `limits.minPart` plus a few bytes; for S3 that is
-- 5 MiB, so keep live runs sparse.
--
-- Settings: `name`, `provider` (expected `info.provider`), `new`
-- (returns the backend object), `bucket`, `prefix` (default
-- `lcloud_contract/<random>/`), `fetch` (false: do not fetch presigned
-- URLs over HTTP), `skip` (set of scenario names to skip:
-- `presign`, `multipart`, `copy`).
-- @module spec.contract

local busted = require("busted")
local assert = require("luassert")
local describe, it, pending = busted.describe, busted.it, busted.pending
local setup, teardown = busted.setup, busted.teardown

local crypto = require("lcloud.core.crypto")
local http = require("lcloud.core.http")
local stream = require("lcloud.core.stream")
local errors = require("lcloud.core.errors")

-- check the shape of a failure
local function assertFailure(provider, kind, r, msg, info)
   assert.is_nil(r)
   assert.is_string(msg)
   assert.is_table(info, "a failure needs an info table")
   assert.are.equal(provider, info.provider)
   assert.are.equal(kind, info.kind, msg)
   assert.is_boolean(info.retryable)
   assert.are.equal(errors.kinds[kind], info.retryable)
   if info.status ~= nil then assert.is_number(info.status) end
   if info.code ~= nil then assert.is_string(info.code) end
end

local function assertEtag(etag)
   assert.is_string(etag)
   assert.is_true(#etag > 0)
   assert.is_nil(etag:find('"', 1, true), "etag must not be quoted")
end

local function assertTime(t)
   assert.is_number(t)
   -- within a day of now: allows skewed clocks, catches local time or
   -- milliseconds
   assert.is_true(math.abs(t - os.time()) < 86400,
                  "modification must be UTC seconds: " .. tostring(t))
end

return function(cfg)
   local provider = cfg.provider
   local skip = cfg.skip or {}
   local bucket = cfg.bucket
   local b
   local prefix = cfg.prefix
      or ("lcloud_contract/" .. crypto.hex(crypto.random(6)) .. "/")

   local function k(name) return prefix .. name end

   local function itUnless(name, title, fn)
      if skip[name] then
         pending(title)
      else
         it(title, fn)
      end
   end

   describe("backend contract: " .. cfg.name, function()
      setup(function()
         b = cfg.new()
         assert.is_table(b, "new() must return the backend object")
      end)

      teardown(function()
         if not b then return end
         -- real folders (Azure HNS) only go with deleteTree
         if b.deleteTree and b:deleteTree(bucket, prefix) then return end
         local token
         repeat
            local r = b:list(bucket, prefix, { token = token })
            if not r then break end
            for _, item in ipairs(r.items) do b:delete(bucket, item.key) end
            token = r.next
         until not token
      end)

      it("has limits", function()
         local l = b.limits
         assert.is_table(l)
         for _, f in ipairs({ "minPart", "maxPart", "maxParts",
                              "maxSinglePut" }) do
            assert.is_number(l[f], "limits." .. f)
            assert.is_true(l[f] > 0)
         end
         assert.is_true(l.minPart <= l.maxPart)
         assert.is_true(l.maxSinglePut >= l.minPart)
      end)

      it("puts a string and reads its attributes", function()
         local r = assert(b:put(bucket, k("a.txt"), "hello", {
                                   contentType = "text/plain",
                                   metadata = { purpose = "contract" } }))
         assertEtag(r.etag)
         local st = assert(b:head(bucket, k("a.txt")))
         assert.are.equal(5, st.size)
         assertTime(st.modification)
         assertEtag(st.etag)
         assert.are.equal("text/plain", st.contentType)
         assert.is_table(st.metadata)
         assert.are.equal("contract", st.metadata.purpose)
      end)

      it("gets an object as a string, a range and into a sink", function()
         assert(b:put(bucket, k("g.txt"), "hello", {}))
         assert.are.equal("hello", b:get(bucket, k("g.txt")))
         assert.are.equal("ell",
                          b:get(bucket, k("g.txt"), { range = { 1, 3 } }))
         assert.are.equal("llo",
                          b:get(bucket, k("g.txt"), { range = { 2 } }))
         local sink, result = stream.collector()
         assert.is_true(b:get(bucket, k("g.txt"), { sink = sink }))
         assert.are.equal("hello", result())
      end)

      it("puts from a source", function()
         local data = string.rep("0123456789", 1000)
         assert(b:put(bucket, k("src.bin"), stream.stringSource(data), {}))
         assert.are.equal(data, b:get(bucket, k("src.bin")))
      end)

      it("reports a missing object as NotFound", function()
         assertFailure(provider, "NotFound", b:head(bucket, k("missing")))
         local wrote = false
         assertFailure(provider, "NotFound",
                       b:get(bucket, k("missing"), {
                                sink = function() wrote = true end }))
         assert.is_false(wrote, "an error document must not reach the sink")
      end)

      it("deletes, also a missing object", function()
         assert(b:put(bucket, k("d.txt"), "x", {}))
         assert.is_true(b:delete(bucket, k("d.txt")))
         assert.is_true(b:delete(bucket, k("d.txt")))
         assertFailure(provider, "NotFound", b:head(bucket, k("d.txt")))
      end)

      it("lists with pages and prefixes", function()
         for _, n in ipairs({ "l/a", "l/b", "l/c", "l/d/e", "l/d/f" }) do
            assert(b:put(bucket, k(n), n, {}))
         end
         local items, prefixes, pages, token = {}, {}, 0, nil
         repeat
            local r = assert(b:list(bucket, k("l/"),
                                    { delimiter = "/", maxKeys = 2,
                                      token = token }))
            pages = pages + 1
            assert.is_table(r.items)
            assert.is_table(r.prefixes)
            for _, it_ in ipairs(r.items) do
               items[#items + 1] = it_.key
               assert.is_number(it_.size)
               assertTime(it_.modification)
               assertEtag(it_.etag)
            end
            for _, p in ipairs(r.prefixes) do
               assert.is_string(p)
               prefixes[#prefixes + 1] = p
            end
            token = r.next
         until not token
         table.sort(items)
         assert.are.same({ k("l/a"), k("l/b"), k("l/c") }, items)
         assert.are.same({ k("l/d/") }, prefixes)
         assert.is_true(pages >= 2, "maxKeys = 2 must give pages")

         local r = assert(b:list(bucket, k("l/"), {}))
         assert.are.equal(5, #r.items)
         assert.are.equal(0, #r.prefixes)

         r = assert(b:list(bucket, k("nothing/"), {}))
         assert.are.same({}, r.items)
         assert.is_nil(r.next)
      end)

      itUnless("copy", "copies on the server", function()
         assert(b:put(bucket, k("c1.txt"), "copy me", {}))
         assert.is_true(b:copy(bucket, k("c1.txt"), bucket, k("c2.txt")))
         assert.are.equal("copy me", b:get(bucket, k("c2.txt")))
      end)

      itUnless("presign", "presigns a URL or says NotSupported",
               function()
         assert(b:put(bucket, k("p.txt"), "presigned", {}))
         local url, msg, info = b:presign(bucket, k("p.txt"),
                                          { expires = 600, method = "GET" })
         if not url then
            assertFailure(provider, "NotSupported", url, msg, info)
            return
         end
         assert.is_string(url)
         if cfg.fetch ~= false then
            local status, _, body = http.request({ url = url })
            assert.are.equal(200, status)
            assert.are.equal("presigned", body)
         end
         local put = b:presign(bucket, k("p2.txt"),
                               { expires = 600, method = "PUT" })
         assert.is_string(put)
      end)

      itUnless("multipart", "uploads in parts", function()
         local min = b.limits.minPart
         local p1 = crypto.random(min)
         local p2 = crypto.random(1000)
         local h = assert(b:mpCreate(bucket, k("mp.bin"),
                                     { contentType = "application/x-test" }))
         assert.is_true(b:mpPart(h, 1, stream.stringSource(p1)))
         assert.is_true(b:mpPart(h, 2, stream.stringSource(p2)))
         local r = assert(b:mpComplete(h))
         assertEtag(r.etag)
         local st = assert(b:head(bucket, k("mp.bin")))
         assert.are.equal(min + 1000, st.size)
         local sink, result = stream.collector()
         assert.is_true(b:get(bucket, k("mp.bin"), { sink = sink }))
         assert.are.equal(crypto.sha256Hex(p1 .. p2),
                          crypto.sha256Hex(result()))
      end)

      itUnless("multipart", "aborts a multipart upload", function()
         local min = b.limits.minPart
         local h = assert(b:mpCreate(bucket, k("abort.bin"), {}))
         assert.is_true(b:mpPart(h, 1, stream.stringSource(
                                    crypto.random(min))))
         assertFailure(provider, "Aborted",
                       b:mpPart(h, 2, stream.stringSource(
                                   crypto.random(min)),
                                function() return false end))
         assert.is_true(b:mpAbort(h))
         assertFailure(provider, "NotFound", b:head(bucket, k("abort.bin")))
      end)

      it("aborts a put through progress", function()
         assertFailure(provider, "Aborted",
                       b:put(bucket, k("ab.txt"),
                             stream.stringSource(string.rep("x", 70000)),
                             { progress = function() return false end }))
      end)
   end)
end
