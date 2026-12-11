-- tests/live/s3like.lua
-- The scenarios that tests/live/s3.lua and tests/live/gcs.lua share:
-- both services speak the S3 XML API, so one set of checks serves
-- both, with a small table of what differs.
--
-- The backend contract (spec/contract.lua, busted with
-- LCLOUD_TEST_LIVE=1) already covers put, head, get, ranges, sinks,
-- listing in pages, copy, delete, NotFound, presigned GET and PUT,
-- multipart upload and abort. The scenarios here check only what the
-- contract does not.
--
--   require("tests.live.s3like")(p)
--
-- `p` has the fields of `support.new` (prog, title, banner, provider,
-- secrets) and: `module` (the backend module), `scheme` ("s3", "gs"),
-- `urlVar` (the variable with <scheme>://<bucket>/<object>), `bucket`
-- and `existingKey` (from it), `cfg()` (the backend settings from the
-- environment), `missing()` (lines "set ..." for missing required
-- variables), `wrongSecret`, `unknownKeyId`, `expired(live, status,
-- headers, body)` (checks the answer to an expired URL), and
-- optionally `errors(ctx)` (more steps of the scenario errors),
-- `info(ctx)` (more lines [INFO] after setup) and `extra` (a list of
-- scenarios `{ after = name, name = ..., help = ..., fn =
-- function(ctx) }`).
-- `ctx` holds `live`, `b` (the backend), `bucket`, `prefix`, `k(name)`
-- (the key below the prefix), `uri(name)` and `backend(override,
-- opts)`.
-- Both services bill the parts of an unfinished multipart upload, so
-- the end of the run checks that none is open below the prefix, also
-- with --keep, and aborts what it finds. That check is the one of the
-- contract: spec/support/uploads.lua, which the scripts load from the
-- repository as they load lcloud.
-- The function runs the test and ends the process.

local lcloud = require("lcloud")
local crypto = require("lcloud.core.crypto")
local http = require("lcloud.core.http")
local stream = require("lcloud.core.stream")
local util = require("lcloud.core.util")
local uploads = require("spec.support.uploads")
local support = require("tests.live.support")

return function(p)
   local live = support.new(p)
   local proxy = util.var("LCLOUD_TEST_PROXY")
   live:secret(support.proxyPassword(proxy))
   local bucket, prefix = p.bucket, live.prefix
   local ctx = { live = live, bucket = bucket, prefix = prefix }

   local function k(name) return prefix .. name end
   local function uri(name)
      return p.scheme .. "://" .. tostring(bucket) .. "/" .. k(name)
   end
   ctx.k, ctx.uri = k, uri

   -- a backend from the environment, optionally with other fields
   function ctx.backend(override, opts)
      local cfg
      if override then
         cfg = p.cfg()
         for key, v in pairs(override) do cfg[key] = v end
      end
      return p.module.new(cfg, opts or {})
   end

   local function scenario(name, help, fn, onlyNamed)
      live:scenario(name, help, fn, onlyNamed)
      for _, x in ipairs(p.extra or {}) do
         if x.after == name then
            live:scenario(x.name, x.help, function() x.fn(ctx) end)
         end
      end
   end

   scenario("existing", "read the object of " .. p.urlVar, function()
      local b, key = ctx.b, p.existingKey
      if not key then
         live:skip("needs the object in " .. p.urlVar .. " ("
                      .. p.scheme .. "://<bucket>/<object>)")
         return
      end
      local st = live:checkOk("head " .. key, b:head(bucket, key))
      if not st then return end
      live:check("size is a positive number", type(st.size) == "number"
                    and st.size > 0, tostring(st.size))
      live:check("etag without quotes", type(st.etag) == "string"
                    and #st.etag > 0 and not st.etag:find('"', 1, true),
                 tostring(st.etag))
      live:check("modification in UTC seconds, in the past",
                 type(st.modification) == "number"
                    and st.modification <= os.time() + live.clockSlack,
                 tostring(st.modification))
      live:info(string.format("size %d, modified %s UTC, type %s", st.size,
                              os.date("!%Y-%m-%d %H:%M:%S",
                                      st.modification),
                              tostring(st.contentType)))
      local n = math.min(1024, st.size)
      local head = live:checkOk("first " .. n .. " bytes (range read)",
                                b:get(bucket, key,
                                      { range = { 0, n - 1 } }))
      live:check("range read gives " .. n .. " bytes", head and #head == n,
                 head and #head)
      local r = live:checkOk("list finds the object",
                             b:list(bucket, key, { maxKeys = 5 }))
      if r then
         local found
         for _, item in ipairs(r.items) do
            if item.key == key then found = item end
         end
         live:check("listed size and etag equal head", found
                       and found.size == st.size and found.etag == st.etag)
      end
      local url = live:checkOk("presigned URL",
                               b:presign(bucket, key, { expires = 300,
                                                        method = "GET" }))
      if url and head then
         local status, _, body = http.request({
               url = url, headers = { Range = "bytes=0-15" } })
         live:check("first 16 bytes through the presigned URL",
                    status == 206 and body == head:sub(1, 16),
                    tostring(status))
      end
   end)

   scenario("names", "odd keys: put, head, get, list, copy, presign, fs",
            function()
      local b = ctx.b
      local name = "a b+c%\195\188~(1)&=<x>.txt"
      local odd, copy = k("odd/" .. name), k("odd/copy " .. name)
      -- a metadata name with a hyphen, a value with slashes
      live:checkOk("put with space, umlaut, +, %, (, &, =, <> in the key",
                   b:put(bucket, odd, "odd", {
                            metadata = { ["run-id"] = prefix } }))
      local st, msg, inf = b:head(bucket, odd)
      live:check("head of the odd key, metadata run-id", st
                    and st.size == 3 and st.metadata
                    and st.metadata["run-id"] == prefix,
                 st and tostring(st.metadata and st.metadata["run-id"])
                    or live:describe(msg, inf))
      live:check("get of the odd key", b:get(bucket, odd) == "odd")
      local all = live:checkOk("list of the odd key",
                               b:list(bucket, k("odd/"), {}))
      live:check("list gives the odd key unchanged", all and all.items[1]
                    and all.items[1].key == odd)
      live:checkOk("copy from and to an odd key",
                   b:copy(bucket, odd, bucket, copy))
      live:check("get of the copy", b:get(bucket, copy) == "odd")
      local url = live:checkOk("presigned GET of the odd key",
                               b:presign(bucket, odd, { expires = 300,
                                                        method = "GET" }))
      if url then
         local status, _, body = http.request({ url = url })
         live:check("read the odd key with the URL alone", status == 200
                       and body == "odd", tostring(status))
      end
      local fs = lcloud.new()
      if live:checkOk("fs:auth('" .. p.provider .. "')",
                      fs:auth(p.provider)) then
         live:check("fs:read of the odd URI",
                    fs:read(uri("odd/" .. name)) == "odd")
         local list = fs:ls(uri("odd/"))
         local names = {}
         for _, e in ipairs(list or {}) do names[#names + 1] = e.name end
         table.sort(names)
         live:check("fs:ls gives both odd names",
                    names[1] == name and names[2] == "copy " .. name,
                    table.concat(names, " | "))
         local globbed = {}
         for u in fs:glob(uri("odd/a b*.txt")) do
            globbed[#globbed + 1] = u
         end
         live:check("fs:glob 'a b*.txt' finds the odd URI",
                    #globbed == 1 and globbed[1] == uri("odd/" .. name),
                    table.concat(globbed, " | "))
      end
      live:check("delete of the copy", b:delete(bucket, copy) == true)
      live:checkKind("head after delete: NotFound", "NotFound",
                     b:head(bucket, copy))
   end)

   scenario("errors", "wrong credentials, no proxy, no CA; NotFound",
            function()
      local b = ctx.b
      local ok, inf
      local wrong = ctx.backend({ secret = p.wrongSecret })
      ok, inf = live:checkKind("wrong secret: Auth", "Auth",
                               wrong:get(bucket, k("none")))
      if ok then live:info("code " .. tostring(inf.code)) end
      live:check("Auth is not retryable", inf and inf.retryable == false,
                 inf and tostring(inf.retryable))
      local _, _, hinfo = wrong:head(bucket, k("none"))
      live:check("wrong secret, HEAD: status 403",
                 hinfo and hinfo.status == 403, hinfo and hinfo.status)
      ok, inf = live:checkKind("unknown key id: Auth", "Auth",
                               ctx.backend({ keyId = p.unknownKeyId })
                                  :get(bucket, k("none")))
      if ok then live:info("code " .. tostring(inf.code)) end
      local _, gmsg, ginfo = b:get(bucket, k("missing"))
      live:check("NotFound of get has code NoSuchKey and a request id",
                 ginfo and ginfo.kind == "NotFound"
                    and ginfo.code == "NoSuchKey"
                    and type(ginfo.requestId) == "string",
                 live:describe(gmsg, ginfo))

      -- failures of the transport, without any request reaching the
      -- service
      local bad = ctx.backend(nil, { proxy = "http://127.0.0.1:9",
                                     retries = 0, timeout = 5 })
      inf = select(2, live:checkKind("a proxy that is not there:"
                                        .. " Transport", "Transport",
                                     bad:head(bucket, k("none"))))
      live:check("Transport is retryable", inf and inf.retryable == true,
                 inf and tostring(inf.retryable))
      if tostring(p.cfg().endpoint):match("^http://") then
         live:skip("an empty CA bundle: not with an http endpoint")
      else
         local ca = live:tmpFile()
         live:writeFile(ca, "")
         local untrusting = ctx.backend(nil, { caInfo = ca, retries = 0,
                                               timeout = 10 })
         ok, inf = live:checkKind("an empty CA bundle: Certificate",
                                  "Certificate",
                                  untrusting:head(bucket, k("none")))
         if ok then live:info("code " .. tostring(inf.code)) end
         live:check("Certificate is not retryable",
                    inf and inf.retryable == false,
                    inf and tostring(inf.retryable))
      end
      if p.errors then p.errors(ctx) end
   end)

   scenario("presign", "DELETE refused, an expired URL (waits 3 s)",
            function()
      local b = ctx.b
      if not live:checkOk("put", b:put(bucket, k("p.txt"), "presigned",
                                       {})) then
         return
      end
      local url = live:checkOk("presigned GET",
                               b:presign(bucket, k("p.txt"),
                                         { expires = 300,
                                           method = "GET" }))
      if url then
         local status = http.request({ method = "DELETE", url = url })
         live:check("the GET URL does not allow DELETE", status == 403,
                    tostring(status))
         live:check("the object is still there",
                    b:get(bucket, k("p.txt")) == "presigned")
      end
      local short = live:checkOk("presigned GET for 1 s",
                                 b:presign(bucket, k("p.txt"),
                                           { expires = 1, method = "GET" }))
      if short then
         live:info("waiting 3 s for the URL to expire")
         util.sleep(3)
         p.expired(live, http.request({ url = short }))
      end
   end)

   scenario("api", "lcloud.new and fs:* with small objects", function()
      local fs = lcloud.new()
      if not live:checkOk("fs:auth('" .. p.provider .. "') from the"
                             .. " environment", fs:auth(p.provider)) then
         return
      end
      live:check("fs:write", fs:write(uri("api/w.txt"), "written") == true)
      live:check("fs:exists", fs:exists(uri("api/w.txt")) == true)
      live:check("fs:exists of a missing object is false",
                 fs:exists(uri("api/none.txt")) == false)
      live:check("fs:read", fs:read(uri("api/w.txt")) == "written")
      live:check("fs:read with offset and length",
                 fs:read(uri("api/w.txt"), { offset = 2, length = 3 })
                    == "itt")
      local st = live:checkOk("fs:stat", fs:stat(uri("api/w.txt")))
      live:check("fs:stat: size and mode", st and st.size == 7
                    and st.mode == "file")

      local local1 = live:tmpFile()
      live:writeFile(local1, "uploaded from a file\n")
      live:check("fs:upload",
                 fs:upload(local1, uri("api/sub/up.txt")) == true)
      local local2 = live:tmpFile()
      live:check("fs:download",
                 fs:download(uri("api/sub/up.txt"), local2) == true)
      live:check("downloaded file equals the upload",
                 live:readFile(local2) == "uploaded from a file\n")
      live:check("fs:copy",
                 fs:copy(uri("api/w.txt"), uri("api/c.txt")) == true)

      -- an empty file: no body to sign, Content-Length 0
      local empty = live:tmpFile()
      live:writeFile(empty, "")
      live:check("fs:upload of an empty file",
                 fs:upload(empty, uri("api/big/empty")) == true)
      local est = fs:stat(uri("api/big/empty"))
      live:check("fs:stat of the empty object: size 0",
                 est and est.size == 0, est and est.size)
      live:check("fs:read of the empty object",
                 fs:read(uri("api/big/empty")) == "")
      live:check("fs:rm of the empty object",
                 fs:rm(uri("api/big/empty")) == true)

      -- 9 MiB: two parts of the default chunk size of 8 MiB
      local big, back = live:tmpFile(), live:tmpFile()
      local size = 9 * 1024 * 1024
      local sha = live:makeFile(big, size)
      local calls = 0
      live:check("fs:upload of 9 MiB in parts",
                 fs:upload(big, uri("api/big/9.bin"), {
                              progress = function() calls = calls + 1 end })
                    == true)
      live:check("progress was called", calls > 0, calls)
      local bst = fs:stat(uri("api/big/9.bin"))
      live:check("size and a multipart etag", bst and bst.size == size
                    and tostring(bst.etag):find("-", 1, true) ~= nil,
                 bst and (bst.size .. " " .. tostring(bst.etag)))
      live:check("fs:download of 9 MiB",
                 fs:download(uri("api/big/9.bin"), back) == true)
      live:check("SHA-256 of the download equals the file",
                 live:fileSha(back) == sha)
      live:check("fs:rm of the big object",
                 fs:rm(uri("api/big/9.bin")) == true)

      local list = live:checkOk("fs:ls", fs:ls(uri("api/")))
      if list then
         local names = {}
         for _, e in ipairs(list) do
            names[#names + 1] = e.name .. ":" .. e.mode
         end
         live:check("fs:ls: two files and a directory",
                    table.concat(names, ",") == "c.txt:file,sub:directory,"
                       .. "w.txt:file", table.concat(names, ","))
      end
      local rec = live:checkOk("fs:ls recursive",
                               fs:ls(uri("api/"), { recursive = true }))
      live:check("fs:ls recursive: three files", rec and #rec == 3,
                 rec and #rec)
      local globbed = {}
      for u in fs:glob(uri("api/*.txt")) do globbed[#globbed + 1] = u end
      live:check("fs:glob *.txt: two objects", #globbed == 2, #globbed)

      local path = fs:path(uri("api")) / "sub" / "up.txt"
      live:check("CloudPath: name and parent", path:name() == "up.txt"
                    and path:parent():uri() == uri("api/sub/"))
      live:check("CloudPath: exists and read", path:exists() == true
                    and path:read() == "uploaded from a file\n")

      live:check("fs:rm recursive",
                 fs:rm(uri("api/"), { recursive = true }) == true)
      local left = fs:ls(uri("api/"), { recursive = true })
      live:check("nothing left below api/", left and #left == 0,
                 left and #left)
   end)

   scenario("multipart", "the etag of 5 MiB + 1000 bytes, completed"
               .. " twice", function()
      local b = ctx.b
      local min = b.limits.minPart
      local p1, p2 = crypto.random(min), crypto.random(1000)
      local h = live:checkOk("start the upload",
                             b:mpCreate(bucket, k("mp.bin"), {}))
      if not h then return end
      local ok1 = live:checkOk("part 1 (" .. min .. " bytes)",
                               b:mpPart(h, 1, stream.stringSource(p1)))
      local ok2 = live:checkOk("part 2 (1000 bytes)",
                               b:mpPart(h, 2, stream.stringSource(p2)))
      if not (ok1 and ok2) then
         b:mpAbort(h)
         return
      end
      local r = live:checkOk("complete", b:mpComplete(h))
      live:check("etag of a multipart object ends in -2", r
                    and tostring(r.etag):match("%-2$") ~= nil,
                 r and r.etag)
      -- the formula mpComplete relies on after a lost answer
      local md5s = {}
      for n = 1, 2 do
         md5s[n] = crypto.unhex((tostring(h.etags[n]):gsub('"', "")))
      end
      local want = crypto.hex(crypto.md5(table.concat(md5s))) .. "-2"
      live:check("etag is md5(md5(part 1) .. md5(part 2))-2",
                 r and r.etag == want,
                 r and (tostring(r.etag) .. " instead of " .. want))
      -- a second completion finds the upload gone and must see the
      -- object
      local again, amsg, ainfo = b:mpComplete(h)
      live:checkOk("a repeated completion is recognized as done", again,
                   amsg, ainfo)
      live:check("it returns the same etag", again and r
                    and again.etag == r.etag, again and again.etag)
   end)

   scenario("abort", "mpAbort of an upload with one part of 1000 bytes",
            function()
      local b = ctx.b
      local h = live:checkOk("start the upload",
                             b:mpCreate(bucket, k("ab.bin"), {}))
      if not h then return end
      live:checkOk("one part of 1000 bytes",
                   b:mpPart(h, 1, stream.stringSource(crypto.random(1000))))
      live:check("mpAbort", b:mpAbort(h) == true)
      local open, msg, inf = uploads.list(b, bucket, k("ab.bin"))
      live:check("the upload is no longer open", open and #open == 0,
                 open and (#open .. " open") or live:describe(msg, inf))
   end)

   scenario("tree", "deleteTree of a few small objects below a prefix",
            function()
      local b = ctx.b
      local names = { "tree/a.txt", "tree/b c.txt", "tree/x & <y>.txt",
                      "tree/sub/d.txt", "tree/sub/e.txt", "tree/" }
      local stored = 0
      for _, name in ipairs(names) do
         if b:put(bucket, k(name), "tree", {}) then stored = stored + 1 end
      end
      live:check("six objects below tree/", stored == #names, stored)
      live:checkOk("one object beside it",
                   b:put(bucket, k("tree.txt"), "x", {}))
      live:checkOk("deleteTree", b:deleteTree(bucket, k("tree/")))
      local page, msg, inf = b:list(bucket, k("tree/"), {})
      live:check("nothing left below tree/", page and #page.items == 0,
                 page and #page.items or live:describe(msg, inf))
      live:check("the object beside it is still there",
                 b:head(bucket, k("tree.txt")) ~= nil)
   end)

   scenario("proxy", "put, get, delete through LCLOUD_TEST_PROXY",
            function()
      if not proxy then
         live:skip("LCLOUD_TEST_PROXY not set")
         return
      end
      local pb = ctx.backend(nil, { proxy = proxy })
      live:check("put through the proxy",
                 live:checkOk("backend", pb)
                    and pb:put(bucket, k("proxy.txt"), "via proxy", {})
                    ~= nil)
      live:check("get through the proxy",
                 pb:get(bucket, k("proxy.txt")) == "via proxy")
      live:check("delete through the proxy",
                 pb:delete(bucket, k("proxy.txt")) == true)
   end)

   scenario("large", "--size-mb MiB up and down", function()
      local mib = live.args.size_mb
      local size = math.floor(mib * 1024 * 1024)
      local file = live:tmpFile()
      local want = live:makeFile(file, size)
      local fs = lcloud.new()
      if not live:checkOk("fs:auth('" .. p.provider .. "')",
                          fs:auth(p.provider)) then
         return
      end
      local calls = 0
      local t0 = util.now()
      live:check(string.format("fs:upload of %g MiB in parts", mib),
                 fs:upload(file, uri("large.bin"), {
                              progress = function() calls = calls + 1 end })
                    == true)
      local up = util.now() - t0
      live:check("progress was called", calls > 0, calls)
      local st = fs:stat(uri("large.bin"))
      live:check("size on the server", st and st.size == size,
                 st and st.size)
      live:check("etag shows a multipart upload",
                 st and tostring(st.etag):find("-", 1, true) ~= nil,
                 st and st.etag)
      local out = live:tmpFile()
      t0 = util.now()
      live:check("fs:download",
                 fs:download(uri("large.bin"), out) == true)
      local down = util.now() - t0
      live:check("SHA-256 of the download equals the file",
                 live:fileSha(out) == want)
      live:info(string.format("up %.1f MiB/s, down %.1f MiB/s", mib / up,
                              mib / down))
   end, true)

   live:main({
      missing = p.missing,
      setup = function()
         local msg, inf
         ctx.b, msg, inf = ctx.backend()
         if not live:checkOk("the backend from the environment", ctx.b,
                             msg, inf) then
            return false
         end
         live:info("bucket " .. bucket .. ", objects below " .. prefix)
         if p.info then p.info(ctx) end
      end,
      cleanup = function(keep)
         local b = ctx.b
         -- open uploads are no test objects to look at, and they cost
         local open, still, oinf = uploads.abortAll(b, bucket, prefix)
         live:check("no multipart upload left open below " .. prefix,
                    open == 0, open and string.format(
                       "%d found, %s left after aborting", open,
                       tostring(still))
                       or live:describe(still, oinf))
         if keep then return end
         local left, token = 0, nil
         repeat
            local page = b:list(bucket, prefix, { token = token })
            if not page then break end
            for _, item in ipairs(page.items) do
               b:delete(bucket, item.key)
               left = left + 1
            end
            token = page.next
         until not token
         live:info(left .. " object(s) removed below " .. prefix)
         local after, lmsg, linfo = b:list(bucket, prefix, {})
         live:check("no object left below " .. prefix,
                    after and #after.items == 0,
                    after and #after.items or live:describe(lmsg, linfo))
      end,
   })
end
