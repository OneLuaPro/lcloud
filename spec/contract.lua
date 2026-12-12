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
-- `lcloud_contract/<random>/`), `fetch` (how presigned URLs are
-- fetched: a module with `request(req)` like `lcloud.core.http`, which
-- is the default, e.g. the `http` of a fake; false: not at all),
-- `skip` (set of scenario names to skip: `presign`, `multipart`,
-- `copy`), `missingBucket` (the kind of failure for a bucket that does
-- not exist, default `NotFound`; e.g. `Auth` for a SAS token of one
-- container), `uploads` (true for S3 and GCS: after an abort and at
-- the end, no multipart upload may be open below the prefix; the end
-- aborts what it finds and fails).
--
-- At the end, the objects below the prefix are removed, and the run
-- fails if any is left. With the default prefix on an account with a
-- hierarchical namespace (Azure), the parent folder `lcloud_contract`
-- goes too, when it is empty.
-- @module spec.contract

local busted = require("busted")
local assert = require("luassert")
local describe, it, pending = busted.describe, busted.it, busted.pending
local setup, teardown = busted.setup, busted.teardown

local crypto = require("lcloud.core.crypto")
local http = require("lcloud.core.http")
local stream = require("lcloud.core.stream")
local failureOf = require("spec.support.failure")
local uploads = require("spec.support.uploads")

-- check the shape of a failure
local function assertFailure(provider, kind, r, msg, info)
   failureOf(provider)(kind, r, msg, info)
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
         -- open uploads cost money; abort them first, fail below
         -- found and left, or nil and a message if the listing fails
         local open, left
         if cfg.uploads then
            open, left = uploads.abortAll(b, bucket, prefix)
         end
         -- real folders (Azure HNS) only go with deleteTree
         if not (b.deleteTree and b:deleteTree(bucket, prefix)) then
            local token
            repeat
               local r = b:list(bucket, prefix, { token = token })
               if not r then break end
               for _, item in ipairs(r.items) do
                  b:delete(bucket, item.key)
               end
               token = r.next
            until not token
         end
         -- a real folder above the default prefix (Azure HNS) goes once
         -- it is empty; a parallel run keeps it, which is fine
         if not cfg.prefix and b.deleteFolder then
            b:deleteFolder(bucket, "lcloud_contract")
         end
         if cfg.uploads then
            local why
            if open then
               why = string.format("%d found, %s left", open, tostring(left))
            else
               why = "cannot list them: " .. tostring(left)
            end
            assert.are.equal(0, open, string.format(
                                "multipart uploads open below %s: %s",
                                prefix, why))
         end
         local rest, lmsg = b:list(bucket, prefix, {})
         assert(rest, "cannot list what is left: " .. tostring(lmsg))
         assert.are.equal(0, #rest.items, "objects left below " .. prefix)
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
         -- UTF-8 content, a type with a parameter, a metadata value with
         -- slashes; metadata names come back in lower case
         local text = "h\195\164llo \226\130\172"
         local r = assert(b:put(bucket, k("a.txt"), text, {
                                   contentType = "text/plain; charset=utf-8",
                                   metadata = { Purpose = "contract",
                                                Run = prefix } }))
         assertEtag(r.etag)
         local st = assert(b:head(bucket, k("a.txt")))
         assert.are.equal(#text, st.size)
         assertTime(st.modification)
         assertEtag(st.etag)
         assert.are.equal(r.etag, st.etag, "head must give the etag of put")
         assert.are.equal("text/plain; charset=utf-8", st.contentType)
         assert.is_table(st.metadata)
         assert.are.same({ purpose = "contract", run = prefix }, st.metadata)
         assert.are.equal(text, b:get(bucket, k("a.txt")))
      end)

      it("puts and reads an empty object", function()
         local r = assert(b:put(bucket, k("empty"), "", {}))
         assertEtag(r.etag)
         assert.are.equal(0, assert(b:head(bucket, k("empty"))).size)
         assert.are.equal("", b:get(bucket, k("empty")))
         local sink, result = stream.collector()
         assert.is_true(b:get(bucket, k("empty"), { sink = sink }))
         assert.are.equal("", result())
      end)

      it("overwrites an object", function()
         assert(b:put(bucket, k("o.txt"), "first", {}))
         assert(b:put(bucket, k("o.txt"), "second!", {}))
         assert.are.equal("second!", b:get(bucket, k("o.txt")))
         assert.are.equal(7, assert(b:head(bucket, k("o.txt"))).size)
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

      it("reports progress of a get, up to the size", function()
         local data = string.rep("0123456789", 1000)
         assert(b:put(bucket, k("pg.bin"), data, {}))
         local last
         local sink, result = stream.collector()
         assert.is_true(b:get(bucket, k("pg.bin"), {
                                 sink = sink,
                                 progress = function(done, total)
                                    last = { done, total }
                                 end }))
         assert.are.equal(data, result())
         assert.is_table(last, "progress never called")
         assert.are.same({ #data, #data }, last)
      end)

      it("tells onMeta the version and resumes from it", function()
         -- what a download needs to go on after a break
         local data = string.rep("0123456789", 10)
         assert(b:put(bucket, k("v.txt"), data, {}))
         local metas = {}
         local function onMeta(m)
            metas[#metas + 1] = m
            return true
         end
         local sink, result = stream.collector()
         assert.is_true(b:get(bucket, k("v.txt"),
                              { sink = sink, onMeta = onMeta }))
         assert.are.equal(data, result())
         local m = metas[1]
         assert.is_table(m, "onMeta never called")
         assertEtag(m.version)
         assert.are.equal(100, m.size)
         assert.are.equal(0, m.first)
         sink, result = stream.collector()
         assert.is_true(b:get(bucket, k("v.txt"), {
                                 sink = sink, range = { 40 },
                                 ifVersion = m.version, onMeta = onMeta }))
         assert.are.equal(data:sub(41), result())
         assert.are.same({ version = m.version, size = 100, first = 40 },
                         metas[2])
      end)

      it("refuses a get of another version as Conflict (412)", function()
         assert(b:put(bucket, k("w.txt"), "first", {}))
         local version
         assert(b:get(bucket, k("w.txt"), { onMeta = function(m)
                                                version = m.version
                                                return true
         end }))
         assert(b:put(bucket, k("w.txt"), "second", {}))
         local sink, result = stream.collector()
         local r, msg, info = b:get(bucket, k("w.txt"), {
                                       sink = sink, range = { 2 },
                                       ifVersion = version })
         assertFailure(provider, "Conflict", r, msg, info)
         assert.are.equal(412, info.status)
         assert.are.equal("", result())
      end)

      it("fails a range beyond the end as Invalid", function()
         assert(b:put(bucket, k("r.txt"), "hello", {}))
         assertFailure(provider, "Invalid",
                       b:get(bucket, k("r.txt"), { range = { 10, 20 } }))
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

      it("reports a missing bucket", function()
         -- a random name, which nobody has
         local none = "lcloud-none-" .. crypto.hex(crypto.random(8))
         local kind = cfg.missingBucket or "NotFound"
         assertFailure(provider, kind, b:head(none, "x"))
         assertFailure(provider, kind, b:list(none, "", {}))
      end)

      it("deletes, also a missing object", function()
         assert(b:put(bucket, k("d.txt"), "x", {}))
         assert.is_true(b:delete(bucket, k("d.txt")))
         assert.is_true(b:delete(bucket, k("d.txt")))
         assertFailure(provider, "NotFound", b:head(bucket, k("d.txt")))
      end)

      -- five objects below l/, two of them one level deeper
      local function fillListing()
         for _, n in ipairs({ "l/a", "l/b", "l/c", "l/d/e", "l/d/f" }) do
            assert(b:put(bucket, k(n), n, {}))
         end
      end

      it("lists with a delimiter, in pages", function()
         fillListing()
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
      end)

      it("lists without a delimiter, also in pages", function()
         fillListing()
         local r = assert(b:list(bucket, k("l/"), {}))
         assert.are.equal(5, #r.items)
         assert.are.equal(0, #r.prefixes)

         r = assert(b:list(bucket, k("nothing/"), {}))
         assert.are.same({}, r.items)
         assert.is_nil(r.next)

         local items, pages, token = {}, 0, nil
         repeat
            r = assert(b:list(bucket, k("l/"), { maxKeys = 2,
                                                  token = token }))
            pages = pages + 1
            assert.are.same({}, r.prefixes)
            for _, it_ in ipairs(r.items) do items[#items + 1] = it_.key end
            token = r.next
         until not token
         table.sort(items)
         assert.are.same({ k("l/a"), k("l/b"), k("l/c"), k("l/d/e"),
                           k("l/d/f") }, items)
         assert.is_true(pages >= 3, "maxKeys = 2 must give pages")
      end)

      itUnless("copy", "copies on the server, with type and metadata",
               function()
         assert(b:put(bucket, k("c1.txt"), "copy me", {
                         contentType = "text/csv",
                         metadata = { purpose = "copy" } }))
         assert.is_true(b:copy(bucket, k("c1.txt"), bucket, k("c2.txt")))
         assert.are.equal("copy me", b:get(bucket, k("c2.txt")))
         local st = assert(b:head(bucket, k("c2.txt")))
         assert.are.equal("text/csv", st.contentType)
         assert.are.same({ purpose = "copy" }, st.metadata)
      end)

      itUnless("copy", "fails to copy a missing source as NotFound",
               function()
         assertFailure(provider, "NotFound",
                       b:copy(bucket, k("none.txt"), bucket, k("c3.txt")))
         assertFailure(provider, "NotFound", b:head(bucket, k("c3.txt")))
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
         local fetch = cfg.fetch
         if fetch == nil then fetch = http end
         if fetch then
            local status, _, body = fetch.request({ url = url })
            assert.are.equal(200, status)
            assert.are.equal("presigned", body)
         end
         local put = b:presign(bucket, k("p2.txt"),
                               { expires = 600, method = "PUT" })
         assert.is_string(put)
         if fetch then
            -- Azure needs the blob type; the others ignore the header
            local status = fetch.request({
                  method = "PUT", url = put, body = "put by URL",
                  headers = { ["x-ms-blob-type"] = "BlockBlob" } })
            assert.is_true(status >= 200 and status < 300, status)
            assert.are.equal("put by URL", b:get(bucket, k("p2.txt")))
         end
      end)

      itUnless("multipart", "uploads in parts", function()
         local min = b.limits.minPart
         local p1 = crypto.random(min)
         local p2 = crypto.random(1000)
         local h = assert(b:mpCreate(bucket, k("mp.bin"),
                                     { contentType = "application/x-test" }))
         assert.is_true(b:mpPart(h, 1, stream.stringSource(p1)))
         -- a part may be a string, as with put
         assert.is_true(b:mpPart(h, 2, p2))
         local r = assert(b:mpComplete(h))
         assertEtag(r.etag)
         local st = assert(b:head(bucket, k("mp.bin")))
         assert.are.equal(min + 1000, st.size)
         assert.are.equal("application/x-test", st.contentType)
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
         if cfg.uploads then
            -- before completion there is no object anyway; the upload
            -- itself must be gone
            local open = assert(uploads.list(b, bucket, k("abort.bin")))
            assert.are.equal(0, #open, "the upload is still open")
         end
      end)

      it("aborts a put through progress", function()
         assertFailure(provider, "Aborted",
                       b:put(bucket, k("ab.txt"),
                             stream.stringSource(string.rep("x", 70000)),
                             { progress = function() return false end }))
         -- no partial object is left
         assertFailure(provider, "NotFound", b:head(bucket, k("ab.txt")))
      end)
   end)
end
