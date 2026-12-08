-- tests/live/gcs.lua
-- Live test of the GCS backend and the API against a real bucket in
-- Google Cloud Storage (XML API with an HMAC key).
--
--   lua tests/live/gcs.lua [--scenario <name>]... [--size-mb <n>]
--
-- All scenarios except large run in their order, or only those given
-- with --scenario (repeatable). A scenario whose variables are missing
-- prints one line [SKIP] with the reason and counts as passed.
--
-- Variables:
--   GCS_HMAC_ACCESS_ID, GCS_HMAC_SECRET   the HMAC key (required)
--   GCS_TEST_URL      gs://<bucket>/<object>: the bucket takes the test
--                     objects, the object is only read
--   LCLOUD_TEST_PROXY a proxy for the scenario proxy, e.g.
--                     http://proxy.example:8080
--
-- Scenarios and what they move:
--   existing   reads the object of GCS_TEST_URL: its attributes, the
--              first KB and the first bytes through a presigned URL
--   basic      small objects: put, head, get, ranges, metadata, odd
--              keys, listing in pages, copy, delete
--   gcs        where GCS differs from S3: delete of a missing object
--              (GCS answers 404), metadata back as x-goog-meta-*, the
--              request id from x-guploader-uploadid, default type
--   errors     wrong secret, unknown access id, missing bucket and
--              object (a few requests, no data)
--   presign    presigned GET and PUT, DELETE refused, an expired URL
--              (waits 3 s)
--   api        lcloud.new and fs:* with the key of the environment:
--              write, read, ls, upload, download, copy, glob, rm and
--              CloudPath (small objects)
--   s3compat   the plain S3 backend with endpoint storage.googleapis.com
--              and region auto: put, get, delete
--   multipart  one object of 5 MiB + 1000 bytes in two parts
--   abort      a multipart upload aborted by the progress function and
--              cleaned up (about 5 MiB up)
--   tree       deleteTree of six small objects below a prefix; one
--              object beside it stays
--   proxy      put, get and delete through LCLOUD_TEST_PROXY
--   large      only when named: a file of --size-mb MB (default 100)
--              up with fs:upload (multipart, progress) and down with
--              fs:download, compared by SHA-256
--
-- Without --scenario, the run moves about 11 MB up and 1 MB down, with
-- about 70 write operations (class A) and 85 reads (class B), well
-- within the Always Free tier (5,000 and 50,000 a month). GCS keeps
-- the parts of an unfinished multipart upload without a time limit
-- and bills them, so the end of the run also checks that no upload
-- is left open below the prefix of the run. All objects go below
-- lcloud_live/<random>/ in the bucket and are removed at the end; the
-- last lines check that none is left. Temporary files are named
-- lcloud_live_* in the folder of TEMP (TMP, /tmp) and removed at the
-- end.
--
-- Credentials come from the environment only and are never printed:
-- every message is masked.
--
-- Run it from the root of the repository, or from anywhere: the script
-- finds lua/ next to tests/.
--
-- Exit code: 0 = all checks passed, 1 = at least one check failed (or a
-- call that argparse refuses), 2 = an unknown scenario. Needs argparse.

local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]live[/\\]")
   or "."
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;"
   .. package.path

-- the scenarios in their order, with the line of --help
local SCENARIO_LIST = {
   { "existing", "read the object of GCS_TEST_URL" },
   { "basic", "small objects: put, get, list, copy, delete" },
   { "gcs", "where GCS differs from S3: 404 delete, metadata, ids" },
   { "errors", "wrong secret, access id; missing bucket, object" },
   { "presign", "presigned GET and PUT, DELETE refused, expiry" },
   { "api", "lcloud.new and fs:* with small objects" },
   { "s3compat", "the S3 backend against storage.googleapis.com" },
   { "multipart", "an object of 5 MiB + 1000 bytes in two parts" },
   { "abort", "a multipart upload aborted by progress" },
   { "tree", "deleteTree of a few small objects below a prefix" },
   { "proxy", "put, get, delete through LCLOUD_TEST_PROXY" },
   { "large", "--size-mb MB up and down (only when named)" },
}

local function scenarioHelp()
   local lines = { "Scenarios (all but large without --scenario):" }
   for _, s in ipairs(SCENARIO_LIST) do
      lines[#lines + 1] = string.format("   %-10s %s", s[1], s[2])
   end
   return table.concat(lines, "\n")
end

local argparse = require("argparse")
local parser = argparse("gcs.lua",
                        "Live test of lcloud against Google Cloud Storage.")
   :epilog(scenarioHelp())
parser:option("--scenario", "Only run the named scenario (repeatable).")
   :count("*")
parser:option("--size-mb", "Size of the file of the scenario large.",
              "100")
   :convert(tonumber)
local args = parser:parse()

local lcloud = require("lcloud")
local gcs = require("lcloud.backend.gcs")
local s3 = require("lcloud.backend.s3")
local crypto = require("lcloud.core.crypto")
local errors = require("lcloud.core.errors")
local http = require("lcloud.core.http")
local stream = require("lcloud.core.stream")
local util = require("lcloud.core.util")
local xml = require("lcloud.core.xml")

----------------------------------------------------------------------
-- helpers

local var = util.var

-- everything secret from the environment, masked in every message
local masker = errors.newMasker()
for _, name in ipairs({ "GCS_HMAC_ACCESS_ID", "GCS_HMAC_SECRET" }) do
   masker:add(var(name))
end

local function mask(text)
   text = masker:mask(tostring(text)):gsub("[\r\n]+", " ")
   if #text > 400 then text = text:sub(1, 400) .. "..." end
   return text
end

-- a failure as text: message, kind, code, status, request id
local function describeFailure(msg, info)
   if type(info) ~= "table" then return tostring(msg) end
   return string.format("%s [kind %s, code %s, status %s, request %s]",
                        tostring(msg), tostring(info.kind),
                        tostring(info.code), tostring(info.status),
                        tostring(info.requestId))
end

local failures = 0
local function check(label, ok, detail)
   if ok then
      print("  [OK] " .. label)
   else
      failures = failures + 1
      print("  [FAIL] " .. label
            .. (detail ~= nil and (" -> " .. mask(detail)) or ""))
   end
   return ok
end
local function info(text) print("  [INFO] " .. mask(text)) end
local function skip(text) print("  [SKIP] " .. mask(text)) end

-- check a result that must succeed; detail of a failure from msg, info
local function checkOk(label, r, msg, inf)
   check(label, r ~= nil and r ~= false,
         r == nil and describeFailure(msg, inf) or nil)
   return r
end

-- check a failure of a kind
local function checkKind(label, kind, r, msg, inf)
   local ok = r == nil and type(inf) == "table" and inf.kind == kind
      and inf.provider == "gcs"
   check(label, ok, r ~= nil and "it succeeded"
            or describeFailure(msg, inf))
   return ok, inf
end

-- temporary files: one name per use, removed at the end
local tmpdir = (os.getenv("TEMP") or os.getenv("TMP") or "/tmp")
   :gsub("\\", "/")
local tmpfiles = {}
local function tmpfile(name)
   local p = tmpdir .. "/lcloud_live_" .. name
   tmpfiles[#tmpfiles + 1] = p
   os.remove(p)
   return p
end
local function writeFile(path, data)
   local f = assert(io.open(path, "wb"))
   f:write(data)
   f:close()
end
local function readFile(path)
   local f = io.open(path, "rb")
   if not f then return nil end
   local s = f:read("a")
   f:close()
   return s
end

-- the bucket, the object to read and the prefix of this run
local testUrl = var("GCS_TEST_URL")
local bucket, existingKey
if testUrl then
   bucket, existingKey = testUrl:match("^gs://([^/]+)/?(.*)$")
   if existingKey == "" then existingKey = nil end
end
local prefix = "lcloud_live/" .. crypto.hex(crypto.random(6)) .. "/"
local function k(name) return prefix .. name end
local function uri(name)
   return "gs://" .. tostring(bucket) .. "/" .. k(name)
end

-- a backend from the environment, optionally with other fields
local function backend(override, opts)
   local cfg
   if override then
      cfg = {
         keyId = var("GCS_HMAC_ACCESS_ID"),
         secret = var("GCS_HMAC_SECRET"),
      }
      for key, v in pairs(override) do cfg[key] = v end
   end
   return gcs.new(cfg, opts or {})
end

local b, openUploads

----------------------------------------------------------------------
-- scenarios

local scenarios = {}
local function scenario(name, fn)
   assert(SCENARIO_LIST[#scenarios + 1][1] == name,
          "scenario " .. name .. " is not in SCENARIO_LIST at its place")
   scenarios[#scenarios + 1] = { name = name, fn = fn }
end

scenario("existing", function()
   if not existingKey then
      skip("needs the object in GCS_TEST_URL (gs://<bucket>/<object>)")
      return
   end
   local st = checkOk("head " .. existingKey, b:head(bucket, existingKey))
   if not st then return end
   check("size is a positive number", type(st.size) == "number"
            and st.size > 0, tostring(st.size))
   check("etag without quotes", type(st.etag) == "string"
            and #st.etag > 0 and not st.etag:find('"', 1, true),
         tostring(st.etag))
   check("modification in UTC seconds, in the past",
         type(st.modification) == "number"
            and st.modification <= os.time() + 300,
         tostring(st.modification))
   info(string.format("size %d, modified %s UTC, type %s", st.size,
                      os.date("!%Y-%m-%d %H:%M:%S", st.modification),
                      tostring(st.contentType)))
   local n = math.min(1024, st.size)
   local head = checkOk("first " .. n .. " bytes (range read)",
                        b:get(bucket, existingKey,
                              { range = { 0, n - 1 } }))
   check("range read gives " .. n .. " bytes", head and #head == n,
         head and #head)
   local r = checkOk("list finds the object",
                     b:list(bucket, existingKey, { maxKeys = 5 }))
   if r then
      local found
      for _, item in ipairs(r.items) do
         if item.key == existingKey then found = item end
      end
      check("listed size and etag equal head", found
               and found.size == st.size and found.etag == st.etag)
   end
   local url = checkOk("presigned URL", b:presign(bucket, existingKey,
                                                  { expires = 300,
                                                    method = "GET" }))
   if url and head then
      local status, _, body = http.request({
            url = url, headers = { Range = "bytes=0-15" } })
      check("first 16 bytes through the presigned URL", status == 206
               and body == head:sub(1, 16), tostring(status))
   end
end)

scenario("basic", function()
   local text = "lcloud live test, \195\164\195\182\195\188 \226\130\172\n"
   local r = checkOk("put a string with type and metadata",
                     b:put(bucket, k("a.txt"), text, {
                              contentType = "text/plain; charset=utf-8",
                              metadata = { purpose = "lcloud-live",
                                           ["run-id"] = prefix } }))
   if not r then return end
   check("put returns an etag without quotes", type(r.etag) == "string"
            and not r.etag:find('"', 1, true), tostring(r.etag))
   local st = checkOk("head", b:head(bucket, k("a.txt")))
   if st then
      check("head: size", st.size == #text, st.size)
      check("head: content type", st.contentType
               == "text/plain; charset=utf-8", st.contentType)
      check("head: metadata", st.metadata
               and st.metadata.purpose == "lcloud-live"
               and st.metadata["run-id"] == prefix)
      check("head: etag equals the one of put", st.etag == r.etag)
      check("head: modification within 15 min of now",
            math.abs((st.modification or 0) - os.time()) < 900,
            st.modification)
   end
   check("get: content, UTF-8 intact", b:get(bucket, k("a.txt")) == text)
   check("get with range 0-4", b:get(bucket, k("a.txt"),
                                     { range = { 0, 4 } })
            == text:sub(1, 5))
   check("get with range 5- (to the end)",
         b:get(bucket, k("a.txt"), { range = { 5 } }) == text:sub(6))
   local sink, result = stream.collector()
   check("get into a sink", b:get(bucket, k("a.txt"), { sink = sink })
            == true and result() == text)

   local data = string.rep("0123456789", 7000)
   checkOk("put from a source (unsigned payload)",
           b:put(bucket, k("src.bin"), stream.stringSource(data), {}))
   check("get of the source object", b:get(bucket, k("src.bin")) == data)

   local odd = k("odd/a b+c%\195\188~(1)&=.txt")
   checkOk("put with space, umlaut, +, %, (, &, = in the key",
           b:put(bucket, odd, "odd", {}))
   check("get of the odd key", b:get(bucket, odd) == "odd")

   for _, n in ipairs({ "l/a", "l/b", "l/c", "l/d/e" }) do
      b:put(bucket, k(n), n, {})
   end
   local keys, prefixes, pages, token = {}, {}, 0, nil
   repeat
      local page, lmsg, linfo = b:list(bucket, k("l/"), {
                                          delimiter = "/", maxKeys = 2,
                                          token = token })
      if not checkOk("list page " .. (pages + 1), page, lmsg, linfo) then
         break
      end
      pages = pages + 1
      for _, item in ipairs(page.items) do keys[#keys + 1] = item.key end
      for _, p in ipairs(page.prefixes) do prefixes[#prefixes + 1] = p end
      token = page.next
   until not token or pages > 5
   check("list: 3 objects and 1 prefix in 2 pages", pages == 2
            and #keys == 3 and #prefixes == 1
            and prefixes[1] == k("l/d/"),
         pages .. " pages, " .. #keys .. " keys, " .. #prefixes
            .. " prefixes")
   local all = checkOk("list of the odd key",
                       b:list(bucket, k("odd/"), {}))
   check("list gives the odd key unchanged", all and all.items[1]
            and all.items[1].key == odd)

   check("copy on the server", b:copy(bucket, k("a.txt"), bucket,
                                      k("copy.txt")) == true)
   check("the copy has the content and type",
         b:get(bucket, k("copy.txt")) == text
            and (b:head(bucket, k("copy.txt")) or {}).contentType
            == "text/plain; charset=utf-8")

   check("delete", b:delete(bucket, k("copy.txt")) == true)
   check("delete again (missing object)",
         b:delete(bucket, k("copy.txt")) == true)
   checkKind("head after delete: NotFound", "NotFound",
             b:head(bucket, k("copy.txt")))
   local _, gmsg, ginfo = b:get(bucket, k("copy.txt"))
   checkKind("get after delete: NotFound", "NotFound", nil, gmsg, ginfo)
   check("NotFound of get has code NoSuchKey and a request id",
         ginfo and ginfo.code == "NoSuchKey"
            and type(ginfo.requestId) == "string",
         describeFailure(gmsg, ginfo))
end)

scenario("gcs", function()
   local r, msg, inf = b:delete(bucket, k("never-there.txt"))
   check("delete of a missing object is true (GCS answers 404)",
         r == true, describeFailure(msg, inf))
   checkOk("put with metadata", b:put(bucket, k("g.txt"), "g", {
                                        metadata = { ["mixed-case"] = "v",
                                                     plain = "w" } }))
   local st = checkOk("head", b:head(bucket, k("g.txt")))
   check("metadata back from x-goog-meta-*, names in lower case",
         st and st.metadata and st.metadata["mixed-case"] == "v"
            and st.metadata.plain == "w")
   if st then info("content type without a given type: "
                      .. tostring(st.contentType)) end
   r, msg, inf = b:get(bucket, k("missing.txt"))
   check("NotFound has the request id of x-guploader-uploadid",
         r == nil and inf and inf.kind == "NotFound"
            and type(inf.requestId) == "string" and #inf.requestId > 0,
         describeFailure(msg, inf))
   r, msg, inf = b:head(bucket, k("missing.txt"))
   check("NotFound of HEAD (no body) has status 404",
         r == nil and inf and inf.status == 404 and inf.kind == "NotFound",
         describeFailure(msg, inf))
   local page = checkOk("list with encoding-type url and generations",
                        b:list(bucket, k("g.txt"), {}))
   check("listing gives the object with size and etag", page
            and page.items[1] and page.items[1].key == k("g.txt")
            and page.items[1].size == 1 and st
            and page.items[1].etag == st.etag)
end)

scenario("errors", function()
   local ok, inf
   local wrong = backend({ secret = "lcloud-wrong-secret-0123456789abcd" })
   ok, inf = checkKind("wrong secret: Auth", "Auth",
                       wrong:get(bucket, k("none")))
   if ok then info("code " .. tostring(inf.code)) end
   local _, _, hinfo = wrong:head(bucket, k("none"))
   check("wrong secret, HEAD: status 403", hinfo and hinfo.status == 403,
         hinfo and hinfo.status)
   ok, inf = checkKind("unknown access id: Auth", "Auth",
                       backend({ keyId = "GOOG1ELCLOUDUNKNOWN0000000000"
                                    .. "000000000000000000000000000" })
                          :get(bucket, k("none")))
   if ok then info("code " .. tostring(inf.code)) end
   local missing = "lcloud-missing-" .. crypto.hex(crypto.random(12))
   local r, msg
   r, msg, inf = b:list(missing, "", {})
   check("missing bucket: NotFound", r == nil and inf
            and inf.kind == "NotFound", describeFailure(msg, inf))
   checkKind("missing object: NotFound", "NotFound",
             b:get(bucket, k("missing")))
end)

scenario("presign", function()
   if not checkOk("put", b:put(bucket, k("p.txt"), "presigned", {})) then
      return
   end
   local url = checkOk("presigned GET", b:presign(bucket, k("p.txt"), {
                                                    expires = 300,
                                                    method = "GET" }))
   if url then
      local status, _, body = http.request({ url = url })
      check("read with the URL alone", status == 200
               and body == "presigned", tostring(status))
      status = http.request({ method = "DELETE", url = url })
      check("the GET URL does not allow DELETE", status == 403,
            tostring(status))
      check("the object is still there",
            b:get(bucket, k("p.txt")) == "presigned")
   end
   local put = checkOk("presigned PUT", b:presign(bucket, k("pp.txt"), {
                                                    expires = 300,
                                                    method = "PUT" }))
   if put then
      local status = http.request({ method = "PUT", url = put,
                                    body = "put by URL" })
      check("upload with the URL alone", status == 200, tostring(status))
      check("the uploaded object", b:get(bucket, k("pp.txt"))
               == "put by URL")
   end
   local short = b:presign(bucket, k("p.txt"), { expires = 1,
                                                 method = "GET" })
   if short then
      info("waiting 3 s for the URL to expire")
      util.sleep(3)
      -- GCS refuses an expired URL with 400 ExpiredToken, AWS with 403
      local status, _, body = http.request({ url = short })
      local code = xml.errorOf(body)
      check("an expired URL is refused (400 ExpiredToken)",
            status == 400 and code == "ExpiredToken",
            tostring(status) .. " " .. tostring(code))
   end
end)

scenario("api", function()
   local fs = lcloud.new()
   if not checkOk("fs:auth('gcs') from the environment",
                  fs:auth("gcs")) then
      return
   end
   check("fs:write", fs:write(uri("api/w.txt"), "written") == true)
   check("fs:exists", fs:exists(uri("api/w.txt")) == true)
   check("fs:exists of a missing object is false",
         fs:exists(uri("api/none.txt")) == false)
   check("fs:read", fs:read(uri("api/w.txt")) == "written")
   check("fs:read with offset and length",
         fs:read(uri("api/w.txt"), { offset = 2, length = 3 }) == "itt")
   local st = checkOk("fs:stat", fs:stat(uri("api/w.txt")))
   check("fs:stat: size and mode", st and st.size == 7
            and st.mode == "file")

   local local1 = tmpfile("up.txt")
   writeFile(local1, "uploaded from a file\n")
   check("fs:upload", fs:upload(local1, uri("api/sub/up.txt")) == true)
   local local2 = tmpfile("down.txt")
   check("fs:download", fs:download(uri("api/sub/up.txt"), local2) == true)
   check("downloaded file equals the upload",
         readFile(local2) == "uploaded from a file\n")
   check("fs:copy", fs:copy(uri("api/w.txt"), uri("api/c.txt")) == true)

   local list = checkOk("fs:ls", fs:ls(uri("api/")))
   if list then
      local names = {}
      for _, e in ipairs(list) do
         names[#names + 1] = e.name .. ":" .. e.mode
      end
      check("fs:ls: two files and a directory",
            table.concat(names, ",") == "c.txt:file,sub:directory,"
               .. "w.txt:file", table.concat(names, ","))
   end
   local rec = checkOk("fs:ls recursive",
                       fs:ls(uri("api/"), { recursive = true }))
   check("fs:ls recursive: three files", rec and #rec == 3,
         rec and #rec)
   local globbed = {}
   for u in fs:glob(uri("api/*.txt")) do globbed[#globbed + 1] = u end
   check("fs:glob *.txt: two objects", #globbed == 2, #globbed)

   local p = fs:path(uri("api")) / "sub" / "up.txt"
   check("CloudPath: name and parent", p:name() == "up.txt"
            and p:parent():uri() == uri("api/sub/"))
   check("CloudPath: exists and read", p:exists() == true
            and p:read() == "uploaded from a file\n")

   check("fs:rm recursive", fs:rm(uri("api/"), { recursive = true })
            == true)
   local left = fs:ls(uri("api/"), { recursive = true })
   check("nothing left below api/", left and #left == 0,
         left and #left)
end)

scenario("s3compat", function()
   local sb = s3.new({ keyId = var("GCS_HMAC_ACCESS_ID"),
                       secret = var("GCS_HMAC_SECRET"), region = "auto",
                       endpoint = "https://storage.googleapis.com" }, {})
   checkOk("s3 backend: put", sb:put(bucket, k("s3.txt"), "s3 style", {}))
   check("s3 backend: get", sb:get(bucket, k("s3.txt")) == "s3 style")
   check("s3 backend: delete", sb:delete(bucket, k("s3.txt")) == true)
   local _, msg, inf = sb:get(bucket, k("s3.txt"))
   check("s3 backend: NotFound with provider s3", inf
            and inf.kind == "NotFound" and inf.provider == "s3",
         describeFailure(msg, inf))
end)

scenario("multipart", function()
   local min = b.limits.minPart
   local p1, p2 = crypto.random(min), crypto.random(1000)
   local h = checkOk("start the upload",
                     b:mpCreate(bucket, k("mp.bin"), {
                                   contentType = "application/x-test" }))
   if not h then return end
   local ok1 = checkOk("part 1 (" .. min .. " bytes)",
                       b:mpPart(h, 1, stream.stringSource(p1)))
   local ok2 = checkOk("part 2 (1000 bytes)",
                       b:mpPart(h, 2, stream.stringSource(p2)))
   if not (ok1 and ok2) then
      b:mpAbort(h)
      return
   end
   local r = checkOk("complete", b:mpComplete(h))
   check("etag of a multipart object ends in -2", r
            and tostring(r.etag):match("%-2$") ~= nil, r and r.etag)
   -- the formula mpComplete relies on after a lost answer
   local md5s = {}
   for n = 1, 2 do
      md5s[n] = crypto.unhex((tostring(h.etags[n]):gsub('"', "")))
   end
   local want = crypto.hex(crypto.md5(table.concat(md5s))) .. "-2"
   check("etag is md5(md5(part 1) .. md5(part 2))-2", r and r.etag == want,
         r and (tostring(r.etag) .. " instead of " .. want))
   -- a second completion finds the upload gone and must see the object
   local again, amsg, ainfo = b:mpComplete(h)
   checkOk("a repeated completion is recognized as done", again, amsg,
           ainfo)
   check("it returns the same etag", again and r
            and again.etag == r.etag, again and again.etag)
   local st = b:head(bucket, k("mp.bin"))
   check("size on the server", st and st.size == min + 1000,
         st and st.size)
   check("content type", st and st.contentType == "application/x-test")
   local tail = b:get(bucket, k("mp.bin"), { range = { min - 10 } })
   check("the last 1010 bytes (range read)",
         tail == p1:sub(-10) .. p2)
end)

scenario("abort", function()
   local min = b.limits.minPart
   local h = checkOk("start the upload", b:mpCreate(bucket, k("ab.bin"), {}))
   if not h then return end
   checkKind("a part stopped by the progress function: Aborted",
             "Aborted", b:mpPart(h, 1, stream.stringSource(
                                    crypto.random(min)),
                                 function(done) return done < 1024 * 1024 end))
   check("mpAbort", b:mpAbort(h) == true)
   checkKind("no object after the abort", "NotFound",
             b:head(bucket, k("ab.bin")))
end)

scenario("tree", function()
   local names = { "tree/a.txt", "tree/b c.txt", "tree/x & <y>.txt",
                   "tree/sub/d.txt", "tree/sub/e.txt", "tree/" }
   local stored = 0
   for _, name in ipairs(names) do
      if b:put(bucket, k(name), "tree", {}) then stored = stored + 1 end
   end
   check("six objects below tree/", stored == #names, stored)
   checkOk("one object beside it", b:put(bucket, k("tree.txt"), "x", {}))
   checkOk("deleteTree", b:deleteTree(bucket, k("tree/")))
   local page, msg, inf = b:list(bucket, k("tree/"), {})
   check("nothing left below tree/", page and #page.items == 0,
         page and #page.items or describeFailure(msg, inf))
   check("the object beside it is still there",
         b:head(bucket, k("tree.txt")) ~= nil)
end)

scenario("proxy", function()
   local proxy = var("LCLOUD_TEST_PROXY")
   if not proxy then
      skip("LCLOUD_TEST_PROXY not set")
      return
   end
   local pb = backend(nil, { proxy = proxy })
   check("put through the proxy",
         checkOk("backend", pb) and pb:put(bucket, k("proxy.txt"),
                                           "via proxy", {}) ~= nil)
   check("get through the proxy",
         pb:get(bucket, k("proxy.txt")) == "via proxy")
   check("delete through the proxy",
         pb:delete(bucket, k("proxy.txt")) == true)
   local bad = backend(nil, { proxy = "http://127.0.0.1:9", retries = 0,
                              timeout = 5 })
   checkKind("a proxy that is not there: Transport", "Transport",
             bad:head(bucket, k("proxy.txt")))
end)

scenario("large", function()
   local mb = args.size_mb
   local size = math.floor(mb * 1024 * 1024)
   local file = tmpfile("large.bin")
   local f = assert(io.open(file, "wb"))
   local block = crypto.random(1024 * 1024)
   local digest = crypto.newDigest("sha256")
   local written = 0
   while written < size do
      local chunk = block:sub(1, math.min(#block, size - written))
      f:write(chunk)
      digest:update(chunk)
      written = written + #chunk
   end
   f:close()
   local want = crypto.hex(digest:final())
   local fs = lcloud.new()
   if not checkOk("fs:auth('gcs')", fs:auth("gcs")) then return end
   local calls = 0
   local t0 = util.now()
   check(string.format("fs:upload of %d MB in parts", mb),
         fs:upload(file, uri("large.bin"), {
                      progress = function() calls = calls + 1 end })
            == true)
   local up = util.now() - t0
   check("progress was called", calls > 0, calls)
   local st = fs:stat(uri("large.bin"))
   check("size on the server", st and st.size == size, st and st.size)
   check("etag shows a multipart upload",
         st and tostring(st.etag):find("-", 1, true) ~= nil,
         st and st.etag)
   local out = tmpfile("large.down")
   t0 = util.now()
   check("fs:download", fs:download(uri("large.bin"), out) == true)
   local down = util.now() - t0
   local got = stream.fileSource(out, 0, nil, "sha256")
   while got.read(1024 * 1024) do end
   check("SHA-256 of the download equals the file",
         crypto.hex(got.digest() or "") == want)
   info(string.format("up %.1f MB/s, down %.1f MB/s", mb / up, mb / down))
end)

-- the number of unfinished multipart uploads below the prefix, through
-- the internal call of the backend (ListMultipartUploads); GCS bills
-- their parts until they are aborted
openUploads = function()
   local status, h, body = b:call({ method = "GET", bucket = bucket,
                                    query = { uploads = true,
                                              prefix = prefix },
                                    idempotent = true })
   if not status then return describeFailure(h, body) end
   local doc = xml.parse(body or "")
   local res = doc and xml.find(doc, "ListMultipartUploadsResult")
   if not res then return "no ListMultipartUploadsResult" end
   local n = #xml.all(res, "Upload")
   if n > 0 then
      for _, u in ipairs(xml.all(res, "Upload")) do
         b:mpAbort({ bucket = bucket, key = xml.text(u, "Key"),
                     id = xml.text(u, "UploadId"), etags = {} })
      end
   end
   return n
end

----------------------------------------------------------------------
-- main

assert(#scenarios == #SCENARIO_LIST, "SCENARIO_LIST and the scenarios differ")

local wanted, selected = {}, false
for _, name in ipairs(args.scenario) do
   local known = false
   for _, sc in ipairs(scenarios) do
      if sc.name == name then known = true end
   end
   if not known then
      io.stderr:write("unknown scenario '" .. name .. "'\n\n"
                      .. scenarioHelp() .. "\n")
      os.exit(2)
   end
   wanted[name], selected = true, true
end

print(tostring(lcloud._VERSION) .. ", GCS live test")
local ready = true
if not (var("GCS_HMAC_ACCESS_ID") and var("GCS_HMAC_SECRET")) then
   check("GCS_HMAC_ACCESS_ID and GCS_HMAC_SECRET are set", false)
   ready = false
end
if not bucket then
   check("GCS_TEST_URL is set (gs://<bucket>/<object>)", false)
   ready = false
end
if ready then
   local msg, inf
   b, msg, inf = backend()
   if not checkOk("the backend from the environment", b, msg, inf) then
      ready = false
   end
end

if ready then
   info("bucket " .. bucket .. ", objects below " .. prefix)
   for _, sc in ipairs(scenarios) do
      local run
      if selected then
         run = wanted[sc.name]
      else
         run = sc.name ~= "large"
      end
      if run then
         print("-- " .. sc.name)
         local ok, err = pcall(sc.fn)
         if not ok then check("scenario runs to its end", false, err) end
      end
   end

   -- whatever the scenarios left behind
   print("-- cleanup")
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
   info(left .. " object(s) removed below " .. prefix)
   local after, lmsg, linfo = b:list(bucket, prefix, {})
   check("no object left below " .. prefix, after and #after.items == 0,
         after and #after.items or describeFailure(lmsg, linfo))
   local open = openUploads()
   check("no multipart upload left open below " .. prefix, open == 0,
         open)
end

for _, p in ipairs(tmpfiles) do os.remove(p) end

if failures == 0 then
   print("\nDone, all checks passed.")
   os.exit(0)
end
print(string.format("\nDone, %d check(s) failed.", failures))
os.exit(1)
