-- tests/live/azure.lua
-- Live test of the Azure backend of lcloud against a real storage
-- account (or Azurite), case by case.
--
--   lua tests/live/azure.lua [--scenario <name>]... [--size-mb <n>]
--                            [--keep]
--
-- Run it from the root of the repository. All scenarios run in their
-- order, or only those given with --scenario (repeatable). A scenario
-- whose environment variables are missing prints one line [SKIP] with
-- the reason and counts as passed.
--
-- Environment (the same names as checks/duckdb_extensions.lua of
-- luasql):
--   AZURE_STORAGE_CONNECTION_STRING   account key (or a SAS); used by
--                                     all scenarios except sp
--   AZURE_TENANT_ID, AZURE_CLIENT_ID, AZURE_CLIENT_SECRET,
--   AZURE_STORAGE_ACCOUNT             the service principal (scenario sp,
--                                     and existing); it needs the role
--                                     "Storage Blob Data Contributor"
--   AZURE_TEST_CONTAINER              the container (default duckdbtest)
--   AZURE_TEST_BLOB                   an existing blob in it, only read
--                                     (scenario existing)
--   CURL_CA_INFO, CURL_CA_BUNDLE      the CA bundle, if curl needs one
--
-- Scenarios and what they move:
--   existing   head and the first KiB of AZURE_TEST_BLOB, with the key
--              and with the service principal
--   basic      put, head, get, ranges, list, copy, delete; a few bytes
--   errors     missing blob and container, wrong key, wrong secret
--   presign    a presigned GET and PUT URL, fetched over HTTP
--   sas        a container SAS made from the key; put, get, list, copy
--   sp         the service principal: put, get, list, copy, delete
--   multipart  blocks of 1 MiB and a few bytes, commit and abort;
--              about 3 MiB up, 1 MiB down
--   api        lcloud.new, fs:write, read, stat, ls, upload in parts,
--              download, copy, rm; about 7 MiB up, 3 MiB down
--   large      only with --size-mb <n>: upload and download a file of n
--              MiB through the API, with throughput
--
-- All objects go below lcloud_live/<random>/ in the container and are
-- deleted at the end, unless --keep is given. Local files go to the
-- folder of TEMP and are removed.
--
-- Credentials come from the environment only and are never printed:
-- every message is masked.
--
-- Exit code: 0 = all checks passed, 1 = at least one check failed (or a
-- call that argparse refuses), 2 = an unknown scenario. Needs argparse.

package.path = "lua/?.lua;lua/?/init.lua;" .. package.path

local SCENARIO_LIST = {
   { "existing", "head and 1 KiB of AZURE_TEST_BLOB" },
   { "basic", "put, head, get, list, copy, delete (key)" },
   { "errors", "missing blob or container, wrong key or secret" },
   { "presign", "presigned GET and PUT URLs" },
   { "sas", "a container SAS made from the key" },
   { "sp", "the service principal (AZURE_TENANT_ID ...)" },
   { "multipart", "block upload, commit and abort" },
   { "api", "the public API of lcloud on Azure" },
   { "large", "a large file through the API (--size-mb)" },
}

local function scenarioHelp()
   local lines = { "Scenarios (all of them without --scenario):" }
   for _, s in ipairs(SCENARIO_LIST) do
      lines[#lines + 1] = string.format("   %-10s %s", s[1], s[2])
   end
   lines[#lines + 1] = "The variables are described in the head of the file."
   return table.concat(lines, "\n")
end

local argparse = require("argparse")

local parser = argparse("tests/live/azure.lua",
                        "Live test of the Azure backend of lcloud")
   :epilog(scenarioHelp())
parser:option("--scenario", "Only run the named scenario (repeatable),"
              .. " see the list below")
   :count("*")
parser:option("--size-mb", "Size of the file of scenario large in MiB")
   :convert(tonumber)
parser:flag("--keep", "Keep the test objects in the container")
local args = parser:parse()

local lcloud = require("lcloud")
local azure = require("lcloud.backend.azure")
local crypto = require("lcloud.core.crypto")
local http = require("lcloud.core.http")
local stream = require("lcloud.core.stream")
local util = require("lcloud.core.util")

----------------------------------------------------------------------
-- helpers

local var = util.var

local CS = var("AZURE_STORAGE_CONNECTION_STRING")
local SP = {
   tenantId = var("AZURE_TENANT_ID"),
   clientId = var("AZURE_CLIENT_ID"),
   clientSecret = var("AZURE_CLIENT_SECRET"),
   accountName = var("AZURE_STORAGE_ACCOUNT"),
}
local hasSp = SP.tenantId and SP.clientId and SP.clientSecret
   and SP.accountName
local CONTAINER = var("AZURE_TEST_CONTAINER") or "duckdbtest"
local BLOB = var("AZURE_TEST_BLOB")
local PREFIX = "lcloud_live/" .. crypto.hex(crypto.random(6)) .. "/"

-- the fields of the connection string
local csFields = {}
for part in (CS or ""):gmatch("[^;]+") do
   local k, v = part:match("^%s*([^=]+)=(.*)$")
   if k then csFields[k] = v end
end
local ACCOUNT_KEY = csFields.AccountKey
local ACCOUNT = csFields.AccountName
-- Azurite answers a wrong key with AuthorizationFailure, Azure with
-- AuthenticationFailed
local EMULATOR = (csFields.BlobEndpoint or ""):find("127%.0%.0%.1")
   or (csFields.BlobEndpoint or ""):find("localhost")

-- everything secret, masked in every message
local secrets = {}
local function addSecret(s)
   if s and #s >= 3 then
      secrets[#secrets + 1] = s
      table.sort(secrets, function(a, b) return #a > #b end)
   end
end
addSecret(CS)
addSecret(ACCOUNT_KEY)
addSecret(csFields.SharedAccessSignature)
addSecret(SP.clientSecret)

local function mask(text)
   text = tostring(text)
   for _, s in ipairs(secrets) do
      local out, pos = {}, 1
      while true do
         local a, b = text:find(s, pos, true)
         if not a then break end
         out[#out + 1] = text:sub(pos, a - 1)
         out[#out + 1] = "***"
         pos = b + 1
      end
      out[#out + 1] = text:sub(pos)
      text = table.concat(out)
   end
   text = text:gsub("([Ss]ig=)[%w%%/+=]+", "%1***")
   text = text:gsub("[\r\n]+", " ")
   if #text > 400 then text = text:sub(1, 400) .. "..." end
   return text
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

-- a failure as text for a [FAIL] line
local function why(msg, inf)
   if type(inf) ~= "table" then return tostring(msg) end
   return string.format("%s (kind %s, code %s, status %s, request %s)",
                        tostring(msg), tostring(inf.kind),
                        tostring(inf.code), tostring(inf.status),
                        tostring(inf.requestId))
end

-- check that a call failed with the given kind
local function checkKind(label, kinds, r, msg, inf)
   if type(kinds) == "string" then kinds = { kinds } end
   local ok = r == nil and type(inf) == "table"
      and inf.provider == "azure"
   local hit = false
   for _, k in ipairs(kinds) do
      if ok and inf.kind == k then hit = true end
   end
   return check(label, hit, r ~= nil and ("succeeded: " .. tostring(r))
                   or why(msg, inf))
end

local keyBackend, spBackend
local function withKey()
   if not keyBackend then keyBackend = azure.new({ connectionString = CS },
                                                 {}) end
   return keyBackend
end
local function withSp()
   if not spBackend then spBackend = azure.new(SP, {}) end
   return spBackend
end

local function k(name) return PREFIX .. name end

-- a service SAS for the container (version 2021-12-02), as a query
local function containerSas(perm, seconds)
   local q = { sp = perm, sv = "2021-12-02", sr = "c",
               se = util.isoDate(os.time() + seconds) }
   local toSign = table.concat({
         q.sp, "", q.se, "/blob/" .. ACCOUNT .. "/" .. CONTAINER, "", "",
         "", q.sv, q.sr, "", "", "", "", "", "", "" }, "\n")
   q.sig = crypto.base64(crypto.hmac(crypto.unbase64(ACCOUNT_KEY), toSign))
   addSecret(q.sig)
   addSecret(util.uriEncode(q.sig))
   return util.queryString(q)
end

local function tempName(tag)
   local dir = var("TEMP") or var("TMP") or "/tmp"
   local sep = package.config:sub(1, 1)
   return dir .. sep .. "lcloud_live_" .. tag .. "_"
      .. crypto.hex(crypto.random(4))
end

-- write n MiB of pseudo-random data into a file; returns its SHA-256
local function makeFile(path, mib)
   local f = assert(io.open(path, "wb"))
   local d = crypto.newDigest("sha256")
   local block = crypto.random(1024 * 1024)
   for i = 1, mib do
      local chunk = block:sub(i % 7 + 1) .. block:sub(1, i % 7)
      d:update(chunk)
      f:write(chunk)
   end
   f:close()
   return crypto.hex(d:final())
end

local function fileSha(path)
   local f = assert(io.open(path, "rb"))
   local d = crypto.newDigest("sha256")
   while true do
      local s = f:read(1024 * 1024)
      if not s then break end
      d:update(s)
   end
   f:close()
   return crypto.hex(d:final())
end

local function needKey()
   if not CS then
      skip("needs AZURE_STORAGE_CONNECTION_STRING")
      return false
   end
   return true
end

-- the common steps of put, get, list, copy and delete with a backend
local function roundTrip(b, tag)
   local name = k(tag .. "/a.txt")
   local r, msg, inf = b:put(CONTAINER, name, "hello azure",
                             { contentType = "text/plain",
                               metadata = { purpose = "lcloud" } })
   check(tag .. ": put a string", r and type(r.etag) == "string",
         why(msg, inf))
   local st
   st, msg, inf = b:head(CONTAINER, name)
   check(tag .. ": head", st and st.size == 11
            and st.contentType == "text/plain"
            and st.metadata.purpose == "lcloud"
            and math.abs(st.modification - os.time()) < 3600,
         st and string.format("size %s, type %s, modification %s",
                              tostring(st.size), tostring(st.contentType),
                              tostring(st.modification))
            or why(msg, inf))
   local data
   data, msg, inf = b:get(CONTAINER, name)
   check(tag .. ": get", data == "hello azure", data or why(msg, inf))
   data, msg, inf = b:get(CONTAINER, name, { range = { 6, 10 } })
   check(tag .. ": get a range", data == "azure", data or why(msg, inf))
   r, msg, inf = b:put(CONTAINER, k(tag .. "/sub/b.txt"),
                       stream.stringSource(string.rep("b", 5000)), {})
   check(tag .. ": put from a source", r, why(msg, inf))
   r, msg, inf = b:list(CONTAINER, k(tag .. "/"), { delimiter = "/" })
   check(tag .. ": list with delimiter",
         r and #r.items == 1 and r.items[1].key == name
            and r.prefixes[1] == k(tag .. "/sub/"),
         r and (#r.items .. " items, " .. #r.prefixes .. " prefixes")
            or why(msg, inf))
   r, msg, inf = b:copy(CONTAINER, name, CONTAINER, k(tag .. "/c.txt"))
   check(tag .. ": copy on the server", r == true, why(msg, inf))
   data = b:get(CONTAINER, k(tag .. "/c.txt"))
   check(tag .. ": the copy reads back", data == "hello azure", data)
   r, msg, inf = b:delete(CONTAINER, k(tag .. "/c.txt"))
   check(tag .. ": delete", r == true, why(msg, inf))
   r, msg, inf = b:delete(CONTAINER, k(tag .. "/c.txt"))
   check(tag .. ": delete a missing blob", r == true, why(msg, inf))
   checkKind(tag .. ": head of a deleted blob is NotFound", "NotFound",
             b:head(CONTAINER, k(tag .. "/c.txt")))
end

----------------------------------------------------------------------
-- scenarios

local scenarios = {}

function scenarios.existing()
   if not BLOB then
      skip("needs AZURE_TEST_BLOB")
      return
   end
   local list = {}
   if CS then list[#list + 1] = { "key", withKey } end
   if hasSp then list[#list + 1] = { "sp", withSp } end
   if #list == 0 then
      skip("needs AZURE_STORAGE_CONNECTION_STRING or the service principal")
   end
   for _, entry in ipairs(list) do
      local tag, b = entry[1], entry[2]()
      local st, msg, inf = b:head(CONTAINER, BLOB)
      if check(tag .. ": head " .. CONTAINER .. "/" .. BLOB,
               st and st.size > 0, why(msg, inf)) then
         info(string.format("%s: %d bytes, etag %s, %s", tag, st.size,
                            st.etag, os.date("!%Y-%m-%d %H:%M:%S",
                                             st.modification)))
      end
      local data
      data, msg, inf = b:get(CONTAINER, BLOB, { range = { 0, 1023 } })
      check(tag .. ": the first KiB", data and #data == 1024,
            data and (#data .. " bytes") or why(msg, inf))
   end
end

function scenarios.basic()
   if not needKey() then return end
   roundTrip(withKey(), "basic")
   local b = withKey()
   local r, msg, inf
   for i = 1, 5 do
      r, msg, inf = b:put(CONTAINER, k("pages/" .. i), tostring(i), {})
      if not r then break end
   end
   check("basic: five small blobs", r, why(msg, inf))
   local seen, pages, token = 0, 0, nil
   repeat
      r, msg, inf = b:list(CONTAINER, k("pages/"), { maxKeys = 2,
                                                     token = token })
      if not r then break end
      pages = pages + 1
      seen = seen + #r.items
      token = r.next
   until not token
   check("basic: list in pages of two", seen == 5 and pages == 3,
         r and (seen .. " blobs in " .. pages .. " pages")
            or why(msg, inf))
end

function scenarios.errors()
   if not needKey() then return end
   local b = withKey()
   checkKind("missing blob: head is NotFound", "NotFound",
             b:head(CONTAINER, k("missing")))
   checkKind("missing blob: get is NotFound", "NotFound",
             b:get(CONTAINER, k("missing")))
   local missing = "lcloud-missing-" .. crypto.hex(crypto.random(4))
   checkKind("missing container: list is NotFound", "NotFound",
             b:list(missing, "", {}))
   if ACCOUNT_KEY then
      local wrong = CS:gsub("AccountKey=[^;]+", "AccountKey="
                               .. crypto.base64(crypto.random(64)))
      local bad = azure.new({ connectionString = wrong }, {})
      checkKind("wrong key is Auth", EMULATOR and { "Auth", "AccessDenied" }
                   or "Auth", bad:head(CONTAINER, k("x")))
   else
      skip("wrong key: the connection string has no AccountKey")
   end
   if hasSp then
      local cfg = {}
      for key, v in pairs(SP) do cfg[key] = v end
      cfg.clientSecret = "not-the-secret"
      local bad = azure.new(cfg, {})
      checkKind("wrong client secret is Auth", "Auth",
                bad:head(CONTAINER, k("x")))
   else
      skip("wrong client secret: needs the service principal")
   end
end

function scenarios.presign()
   if not needKey() then return end
   local b = withKey()
   assert(b:put(CONTAINER, k("p.txt"), "presigned", {}))
   local url, msg, inf = b:presign(CONTAINER, k("p.txt"),
                                   { expires = 300, method = "GET" })
   if not check("presign GET", url, why(msg, inf)) then return end
   addSecret(url:match("sig=([^&]+)"))
   local status, _, body = http.request({ url = url })
   check("fetch the GET URL", status == 200 and body == "presigned",
         tostring(status) .. " " .. tostring(body))
   status = http.request({ method = "DELETE", url = url })
   check("the GET URL does not delete", status == 403, tostring(status))
   url, msg, inf = b:presign(CONTAINER, k("p2.txt"),
                             { expires = 300, method = "PUT" })
   if not check("presign PUT", url, why(msg, inf)) then return end
   addSecret(url:match("sig=([^&]+)"))
   status = http.request({ method = "PUT", url = url, body = "uploaded",
                           headers = { ["x-ms-blob-type"] = "BlockBlob" } })
   check("upload through the PUT URL", status == 201, tostring(status))
   check("the upload reads back",
         b:get(CONTAINER, k("p2.txt")) == "uploaded")
end

function scenarios.sas()
   if not needKey() then return end
   if not (ACCOUNT_KEY and ACCOUNT) then
      skip("needs AccountName and AccountKey in the connection string")
      return
   end
   local endpoint = csFields.BlobEndpoint
   local cfg = { accountName = ACCOUNT, sasToken = containerSas("racwdl",
                                                                900) }
   if endpoint then cfg.endpoint = endpoint end
   local b = azure.new(cfg, {})
   roundTrip(b, "sas")
   local url, msg, inf = b:presign(CONTAINER, k("sas/a.txt"),
                                   { expires = 300, method = "GET" })
   if url then
      local status, _, body = http.request({ url = url })
      check("sas: a URL with the token reads",
            status == 200 and body == "hello azure", tostring(status))
   else
      check("sas: presign says NotSupported", inf and inf.kind
               == "NotSupported", why(msg, inf))
   end
   local readOnly = azure.new({ accountName = ACCOUNT, endpoint = endpoint,
                                sasToken = containerSas("rl", 900) }, {})
   checkKind("sas: a read-only token cannot write",
             { "AccessDenied", "Auth" },
             readOnly:put(CONTAINER, k("sas/ro.txt"), "x", {}))
end

function scenarios.sp()
   if not hasSp then
      skip("needs AZURE_TENANT_ID, AZURE_CLIENT_ID, AZURE_CLIENT_SECRET"
              .. " and AZURE_STORAGE_ACCOUNT")
      return
   end
   local b = withSp()
   roundTrip(b, "sp")
   checkKind("sp: presign is NotSupported", "NotSupported",
             b:presign(CONTAINER, k("sp/a.txt"),
                       { expires = 60, method = "GET" }))
end

function scenarios.multipart()
   if not needKey() then return end
   local b = withKey()
   local min = b.limits.minPart
   local p1, p2 = crypto.random(min), crypto.random(1000)
   local h, msg, inf = b:mpCreate(CONTAINER, k("mp.bin"),
                                  { contentType = "application/x-test" })
   if not check("mpCreate", h, why(msg, inf)) then return end
   local r
   r, msg, inf = b:mpPart(h, 2, stream.stringSource(p2))
   check("mpPart 2 first", r, why(msg, inf))
   r, msg, inf = b:mpPart(h, 1, stream.stringSource(p1))
   check("mpPart 1", r, why(msg, inf))
   r, msg, inf = b:mpComplete(h)
   check("mpComplete", r and r.etag, why(msg, inf))
   local st = b:head(CONTAINER, k("mp.bin"))
   check("the blob has both parts", st and st.size == min + 1000
            and st.contentType == "application/x-test",
         st and (st.size .. " bytes, " .. tostring(st.contentType)))
   local sink, result = stream.collector()
   r, msg, inf = b:get(CONTAINER, k("mp.bin"), { sink = sink })
   check("the parts are in order",
         r and crypto.sha256Hex(result()) == crypto.sha256Hex(p1 .. p2),
         why(msg, inf))

   h = assert(b:mpCreate(CONTAINER, k("abort.bin"), {}))
   r, msg, inf = b:mpPart(h, 1, stream.stringSource(crypto.random(min)))
   check("abort: one part", r, why(msg, inf))
   checkKind("abort: progress stops a part", "Aborted",
             b:mpPart(h, 2, stream.stringSource(crypto.random(min)),
                      function() return false end))
   r, msg, inf = b:mpAbort(h)
   check("abort: mpAbort", r == true, why(msg, inf))
   checkKind("abort: no blob is left", "NotFound",
             b:head(CONTAINER, k("abort.bin")))
   checkKind("abort: progress stops a put", "Aborted",
             b:put(CONTAINER, k("abort2.bin"),
                   stream.stringSource(crypto.random(70000)),
                   { progress = function() return false end }))
end

function scenarios.api()
   if not needKey() then return end
   local fs = lcloud.new({ chunkSize = 1024 * 1024 })
   fs:auth("azure", { connectionString = CS })
   local base = "az://" .. CONTAINER .. "/" .. k("api/")
   local r, msg, inf = fs:write(base .. "w.txt", "written")
   check("api: write", r, why(msg, inf))
   r, msg, inf = fs:read(base .. "w.txt")
   check("api: read", r == "written", r or why(msg, inf))
   r = fs:read(base .. "w.txt", { offset = 2, length = 3 })
   check("api: read a range", r == "itt", r)
   local st
   st, msg, inf = fs:stat(base .. "w.txt")
   check("api: stat", st and st.mode == "file" and st.size == 7,
         why(msg, inf))
   check("api: exists", fs:exists(base .. "w.txt") == true)
   check("api: a missing blob does not exist",
         fs:exists(base .. "nothing.txt") == false)

   local src, dst = tempName("up"), tempName("down")
   local sha = makeFile(src, 3)
   local calls = 0
   r, msg, inf = fs:upload(src, base .. "big.bin",
                           { progress = function() calls = calls + 1 end })
   check("api: upload 3 MiB in parts", r, why(msg, inf))
   check("api: upload reports progress", calls > 0, calls)
   r, msg, inf = fs:download(base .. "big.bin", dst)
   check("api: download", r, why(msg, inf))
   check("api: the download is the same file", r and fileSha(dst) == sha)
   os.remove(src)
   os.remove(dst)

   r, msg, inf = fs:copy(base .. "w.txt", base .. "sub/copy.txt")
   check("api: copy", r, why(msg, inf))
   local list
   list, msg, inf = fs:ls(base)
   local names = {}
   for _, e in ipairs(list or {}) do names[#names + 1] = e.name end
   check("api: ls", list and table.concat(names, ",")
            == "big.bin,sub,w.txt", list and table.concat(names, ",")
            or why(msg, inf))
   local p = fs:path(base) / "sub" / "copy.txt"
   check("api: CloudPath reads", p:read() == "written")
   st, msg, inf = fs:stat(base .. "sub")
   check("api: stat of a folder says directory",
         st and st.mode == "directory",
         st and ("mode " .. tostring(st.mode)) or why(msg, inf))
   list, msg, inf = fs:ls(base, { recursive = true })
   names = {}
   local folderAsFile = false
   for _, e in ipairs(list or {}) do
      names[#names + 1] = e.name
      if e.mode == "file" and (e.key:match("/sub$") or e.size == 0) then
         folderAsFile = true
      end
   end
   check("api: ls recursive shows files only, no folders",
         list and #list == 3 and not folderAsFile,
         list and table.concat(names, ",") or why(msg, inf))
   r, msg, inf = fs:rm(base, { recursive = true })
   check("api: rm recursive", r, why(msg, inf))
   list = fs:ls(base, { recursive = true })
   check("api: nothing is left", list and #list == 0)
   -- on an account with a hierarchical namespace, the folders sub and
   -- api must be gone too
   local b = withKey()
   for _, dir in ipairs({ k("api/sub"), k("api") }) do
      local hst, hmsg, hinf = b:head(CONTAINER, dir)
      check("api: no empty folder " .. dir .. " is left",
            hst == nil and hinf and hinf.kind == "NotFound",
            hst and "still there" or why(hmsg, hinf))
   end
end

function scenarios.large()
   if not args.size_mb then
      skip("only with --size-mb <n>")
      return
   end
   if not needKey() then return end
   local fs = lcloud.new()
   fs:auth("azure", { connectionString = CS })
   local uri = "az://" .. CONTAINER .. "/" .. k("large.bin")
   local src, dst = tempName("large"), tempName("large_down")
   local mib = math.floor(args.size_mb)
   local sha = makeFile(src, mib)
   local t0 = util.now()
   local r, msg, inf = fs:upload(src, uri)
   local up = util.now() - t0
   check("large: upload " .. mib .. " MiB", r, why(msg, inf))
   if r then info(string.format("upload %.1f MiB/s", mib / up)) end
   t0 = util.now()
   r, msg, inf = fs:download(uri, dst)
   local down = util.now() - t0
   check("large: download", r, why(msg, inf))
   if r then
      info(string.format("download %.1f MiB/s", mib / down))
      check("large: the download is the same file", fileSha(dst) == sha)
   end
   os.remove(src)
   os.remove(dst)
end

----------------------------------------------------------------------
-- main

local selected = {}
for _, name in ipairs(args.scenario) do
   if not scenarios[name] then
      io.stderr:write("unknown scenario '" .. name .. "'\n\n"
                         .. scenarioHelp() .. "\n")
      os.exit(2)
   end
   selected[name] = true
end

print("lcloud live test: azure")
info("container " .. CONTAINER .. ", objects below " .. PREFIX)

for _, s in ipairs(SCENARIO_LIST) do
   local name = s[1]
   if not next(selected) or selected[name] then
      print("[" .. name .. "]")
      local ok, err = pcall(scenarios[name])
      check(name .. " ran to its end", ok, err)
   end
end

-- remove the test objects with whatever credentials there are; on an
-- account with a hierarchical namespace, folders are entries of their
-- own that can only go once empty, so the deepest names go first
if not args.keep then
   local b = CS and withKey() or (hasSp and withSp())
   if b and b.deleteTree then
      local ok, msg, inf = b:deleteTree(CONTAINER, PREFIX)
      check("clean up below " .. PREFIX .. " with deleteTree", ok,
            why(msg, inf))
      local st = b:head(CONTAINER, PREFIX:sub(1, -2))
      check("no folder " .. PREFIX:sub(1, -2) .. " is left",
            not (st and st.directory))
   elseif b then
      local keys, token = {}, nil
      repeat
         local r = b:list(CONTAINER, PREFIX, { token = token })
         if not r then break end
         for _, item in ipairs(r.items) do keys[#keys + 1] = item.key end
         token = r.next
      until not token
      table.sort(keys, function(x, y)
                    local dx = select(2, x:gsub("/", ""))
                    local dy = select(2, y:gsub("/", ""))
                    if dx ~= dy then return dx > dy end
                    return x > y
      end)
      local left = 0
      for _, key in ipairs(keys) do
         local ok, msg, inf = b:delete(CONTAINER, key)
         if not ok then
            left = left + 1
            info("cannot delete " .. key .. ": " .. why(msg, inf))
         end
      end
      check("clean up below " .. PREFIX, left == 0, left .. " left")
   end
end

print(failures == 0 and "all checks passed"
         or (failures .. " check(s) failed"))
os.exit(failures == 0 and 0 or 1)
