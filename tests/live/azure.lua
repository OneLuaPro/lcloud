-- tests/live/azure.lua
-- Live test of the Azure backend of lcloud against a real storage
-- account (or Azurite), case by case.
--
--   lua tests/live/azure.lua [--scenario <name>]... [--size-mb <n>]
--                            [--keep]
--
-- All scenarios except large run in their order, or only those given
-- with --scenario (repeatable). A scenario whose optional variables are
-- missing prints one line [SKIP] with the reason. The backend contract
-- (busted with LCLOUD_TEST_LIVE=1, with the key and the service
-- principal) covers the common functions; this script checks only what
-- the contract does not.
--
-- Environment (the same names as checks/duckdb_extensions.lua of
-- luasql):
--   AZURE_STORAGE_CONNECTION_STRING   account key (or a SAS); used by
--                                     all scenarios except sp
--   AZURE_TENANT_ID, AZURE_CLIENT_ID, AZURE_CLIENT_SECRET,
--   AZURE_STORAGE_ACCOUNT             the service principal (scenario sp,
--                                     and existing); it needs the role
--                                     "Storage Blob Data Contributor"
--   AZURE_TEST_CONTAINER              the container (required)
--   AZURE_TEST_BLOB                   an existing blob in it, only read
--                                     (scenario existing)
--   CURL_CA_INFO, CURL_CA_BUNDLE      the CA bundle, if curl needs one
-- The connection string or the service principal is required.
--
-- Scenarios and what they move:
--   existing   head and the first KiB of AZURE_TEST_BLOB, with the key
--              and with the service principal
--   names      a name with space, umlaut, +, %, (, &, =, <>: put, head,
--              get, list, copy, delete, with the key and with the
--              service principal
--   errors     wrong key, wrong client secret (no data)
--   presign    DELETE through a presigned GET URL refused; the odd name
--              read through a presigned URL
--   sas        a container SAS made from the key: put, get, list, copy,
--              delete, also of the odd name; presign NotSupported, a
--              read-only token
--   sp         the service principal: presign says NotSupported
--   multipart  blocks of 1 MiB and a few bytes, put out of order;
--              about 1 MiB up and down
--   api        lcloud.new, fs:write, read, stat, ls, upload in parts,
--              download, copy, rm, folders; about 3 MiB up and down
--   large      only when named: upload and download a file of
--              --size-mb MiB (default 100) through the API, with
--              throughput
--
-- All objects go below lcloud_live/<random>/ in the container and are
-- deleted at the end, unless --keep is given. Temporary files are made
-- by lcloud (util.tmpFile) and removed at the end.
--
-- Credentials come from the environment only and are never printed:
-- every message is masked.
--
-- Run it from the root of the repository, or from anywhere: the script
-- loads lcloud from lua/ of the repository it belongs to.
--
-- Exit code: 0 = all checks passed, 1 = a check failed or no scenario
-- ran a check (or a call that argparse refuses), 2 = an unknown
-- scenario or a missing required variable (a line "set ..." on
-- stderr). Needs argparse.

local root = ((arg and arg[0] or ""):match("^(.*)[/\\]") or ".")
   .. "/../.."
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;"
   .. root .. "/?.lua;" .. package.path

local lcloud = require("lcloud")
local azure = require("lcloud.backend.azure")
local crypto = require("lcloud.core.crypto")
local http = require("lcloud.core.http")
local stream = require("lcloud.core.stream")
local util = require("lcloud.core.util")
local support = require("tests.live.support")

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
local CONTAINER = var("AZURE_TEST_CONTAINER")
local BLOB = var("AZURE_TEST_BLOB")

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

local live = support.new({
   prog = "azure.lua",
   title = "Live test of lcloud against Azure Blob Storage.",
   banner = "Azure live test",
   provider = "azure",
   secrets = { "AZURE_STORAGE_CONNECTION_STRING", "AZURE_CLIENT_SECRET" },
})
live:secret(ACCOUNT_KEY)
live:secret(csFields.SharedAccessSignature)
local PREFIX = live.prefix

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
   live:secret(q.sig)
   live:secret(util.uriEncode(q.sig))
   return util.queryString(q)
end

local function needKey()
   if not CS then
      live:skip("needs AZURE_STORAGE_CONNECTION_STRING")
      return false
   end
   return true
end

local function why(msg, inf) return live:describe(msg, inf) end
local function check(...) return live:check(...) end
local function checkKind(...) return live:checkKind(...) end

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

-- a name with characters that need care in signatures, URLs and XML
local ODD = "a b+c%\195\188~(1)&=<x>.txt"

-- an odd name through put, head, get, list, copy and delete
local function oddTrip(b, tag)
   local dir = k(tag .. "/odd/")
   local name, copy = dir .. ODD, dir .. "copy " .. ODD
   local r, msg, inf = b:put(CONTAINER, name, "odd", {})
   check(tag .. ": put with space, umlaut, +, %, (, &, =, <> in the name",
         r, why(msg, inf))
   local st
   st, msg, inf = b:head(CONTAINER, name)
   check(tag .. ": head of the odd name", st and st.size == 3,
         st and st.size or why(msg, inf))
   local data
   data, msg, inf = b:get(CONTAINER, name)
   check(tag .. ": get of the odd name", data == "odd",
         data or why(msg, inf))
   r, msg, inf = b:list(CONTAINER, dir, {})
   check(tag .. ": list gives the odd name unchanged",
         r and #r.items == 1 and r.items[1].key == name,
         r and (r.items[1] and r.items[1].key or "no item")
            or why(msg, inf))
   r, msg, inf = b:copy(CONTAINER, name, CONTAINER, copy)
   check(tag .. ": copy from and to an odd name", r == true, why(msg, inf))
   data = b:get(CONTAINER, copy)
   check(tag .. ": the copy reads back", data == "odd", data)
   for _, n in ipairs({ copy, name }) do
      r, msg, inf = b:delete(CONTAINER, n)
      check(tag .. ": delete of an odd name", r == true, why(msg, inf))
   end
   checkKind(tag .. ": head after delete is NotFound", "NotFound",
             b:head(CONTAINER, name))
end

----------------------------------------------------------------------
-- scenarios

live:scenario("existing", "head and 1 KiB of AZURE_TEST_BLOB", function()
   if not BLOB then
      live:skip("needs AZURE_TEST_BLOB")
      return
   end
   local list = {}
   if CS then list[#list + 1] = { "key", withKey } end
   if hasSp then list[#list + 1] = { "sp", withSp } end
   for _, entry in ipairs(list) do
      local tag, b = entry[1], entry[2]()
      local st, msg, inf = b:head(CONTAINER, BLOB)
      if check(tag .. ": head " .. CONTAINER .. "/" .. BLOB,
               st and st.size > 0, why(msg, inf)) then
         live:info(string.format("%s: %d bytes, etag %s, %s", tag, st.size,
                                 st.etag, os.date("!%Y-%m-%d %H:%M:%S",
                                                  st.modification)))
      end
      local data
      data, msg, inf = b:get(CONTAINER, BLOB, { range = { 0, 1023 } })
      check(tag .. ": the first KiB", data and #data == 1024,
            data and (#data .. " bytes") or why(msg, inf))
   end
end)

live:scenario("names", "odd names with the key and the service"
                 .. " principal", function()
   if CS then oddTrip(withKey(), "key") end
   if hasSp then oddTrip(withSp(), "sp") end
end)

live:scenario("errors", "wrong key or client secret", function()
   if ACCOUNT_KEY then
      local wrong = CS:gsub("AccountKey=[^;]+", "AccountKey="
                               .. crypto.base64(crypto.random(64)))
      local bad = azure.new({ connectionString = wrong }, {})
      checkKind("wrong key is Auth", EMULATOR and { "Auth", "AccessDenied" }
                   or "Auth", bad:head(CONTAINER, k("x")))
   else
      live:skip("wrong key: needs AccountKey in"
                   .. " AZURE_STORAGE_CONNECTION_STRING")
   end
   if hasSp then
      local cfg = {}
      for key, v in pairs(SP) do cfg[key] = v end
      cfg.clientSecret = "not-the-secret"
      local bad = azure.new(cfg, {})
      checkKind("wrong client secret is Auth", "Auth",
                bad:head(CONTAINER, k("x")))
   else
      live:skip("wrong client secret: needs the service principal")
   end
end)

live:scenario("presign", "DELETE refused; an odd name by URL", function()
   if not needKey() then return end
   local b = withKey()
   local r, msg, inf = b:put(CONTAINER, k("p.txt"), "presigned", {})
   if not check("put", r, why(msg, inf)) then return end
   local url
   url, msg, inf = b:presign(CONTAINER, k("p.txt"),
                             { expires = 300, method = "GET" })
   if not check("presign GET", url, why(msg, inf)) then return end
   live:secret(url:match("sig=([^&]+)"))
   local status = http.request({ method = "DELETE", url = url })
   check("the GET URL does not delete", status == 403, tostring(status))
   check("the blob is still there",
         b:get(CONTAINER, k("p.txt")) == "presigned")
   local odd = k("podd/" .. ODD)
   r, msg, inf = b:put(CONTAINER, odd, "odd", {})
   if not check("put of an odd name", r, why(msg, inf)) then return end
   url, msg, inf = b:presign(CONTAINER, odd, { expires = 300,
                                               method = "GET" })
   if not check("presign GET of the odd name", url, why(msg, inf)) then
      return
   end
   live:secret(url:match("sig=([^&]+)"))
   local got, _, body = http.request({ url = url })
   check("read the odd name with the URL alone", got == 200
            and body == "odd", tostring(got))
end)

live:scenario("sas", "a container SAS made from the key", function()
   if not needKey() then return end
   if not (ACCOUNT_KEY and ACCOUNT) then
      live:skip("needs AccountName and AccountKey in the connection string")
      return
   end
   local endpoint = csFields.BlobEndpoint
   local cfg = { accountName = ACCOUNT, sasToken = containerSas("racwdl",
                                                                900) }
   if endpoint then cfg.endpoint = endpoint end
   local b = azure.new(cfg, {})
   roundTrip(b, "sas")
   oddTrip(b, "sas")
   local url, msg, inf = b:presign(CONTAINER, k("sas/a.txt"),
                                   { expires = 300, method = "GET" })
   check("sas: presign says NotSupported",
         not url and inf and inf.kind == "NotSupported", why(msg, inf))
   local readOnly = azure.new({ accountName = ACCOUNT, endpoint = endpoint,
                                sasToken = containerSas("rl", 900) }, {})
   checkKind("sas: a read-only token cannot write",
             { "AccessDenied", "Auth" },
             readOnly:put(CONTAINER, k("sas/ro.txt"), "x", {}))
end)

live:scenario("sp", "the service principal (AZURE_TENANT_ID ...)",
              function()
   if not hasSp then
      live:skip("needs AZURE_TENANT_ID, AZURE_CLIENT_ID, AZURE_CLIENT_SECRET"
                   .. " and AZURE_STORAGE_ACCOUNT")
      return
   end
   checkKind("sp: presign is NotSupported", "NotSupported",
             withSp():presign(CONTAINER, k("sp/a.txt"),
                              { expires = 60, method = "GET" }))
end)

live:scenario("multipart", "blocks put out of order", function()
   if not needKey() then return end
   local b = withKey()
   local min = b.limits.minPart
   local p1, p2 = crypto.random(min), crypto.random(1000)
   local h, msg, inf = b:mpCreate(CONTAINER, k("mp.bin"), {})
   if not check("mpCreate", h, why(msg, inf)) then return end
   local r
   r, msg, inf = b:mpPart(h, 2, stream.stringSource(p2))
   check("mpPart 2 first", r, why(msg, inf))
   r, msg, inf = b:mpPart(h, 1, stream.stringSource(p1))
   check("mpPart 1", r, why(msg, inf))
   r, msg, inf = b:mpComplete(h)
   check("mpComplete", r and r.etag, why(msg, inf))
   local sink, result = stream.collector()
   r, msg, inf = b:get(CONTAINER, k("mp.bin"), { sink = sink })
   check("the parts are in order",
         r and crypto.sha256Hex(result()) == crypto.sha256Hex(p1 .. p2),
         why(msg, inf))
end)

live:scenario("api", "the public API of lcloud on Azure", function()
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

   local src, dst = live:tmpFile(), live:tmpFile()
   local sha = live:makeFile(src, 3 * 1024 * 1024)
   local calls = 0
   r, msg, inf = fs:upload(src, base .. "big.bin",
                           { progress = function() calls = calls + 1 end })
   check("api: upload 3 MiB in parts", r, why(msg, inf))
   check("api: upload reports progress", calls > 0, calls)
   r, msg, inf = fs:download(base .. "big.bin", dst)
   check("api: download", r, why(msg, inf))
   check("api: the download is the same file",
         r and live:fileSha(dst) == sha)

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
end)

live:scenario("large", "a large file through the API (--size-mb)",
              function()
   if not needKey() then return end
   local fs = lcloud.new()
   fs:auth("azure", { connectionString = CS })
   local uri = "az://" .. CONTAINER .. "/" .. k("large.bin")
   local src, dst = live:tmpFile(), live:tmpFile()
   local mib = live.args.size_mb
   local sha = live:makeFile(src, math.floor(mib * 1024 * 1024))
   local t0 = util.now()
   local r, msg, inf = fs:upload(src, uri)
   local up = util.now() - t0
   check(string.format("large: upload %g MiB", mib), r, why(msg, inf))
   if r then live:info(string.format("upload %.1f MiB/s", mib / up)) end
   t0 = util.now()
   r, msg, inf = fs:download(uri, dst)
   local down = util.now() - t0
   check("large: download", r, why(msg, inf))
   if r then
      live:info(string.format("download %.1f MiB/s", mib / down))
      check("large: the download is the same file",
            live:fileSha(dst) == sha)
   end
end, true)

----------------------------------------------------------------------
-- main

live:main({
   missing = function()
      local lines = {}
      if not CONTAINER then
         lines[#lines + 1] = "set AZURE_TEST_CONTAINER to the test container"
      end
      if not (CS or hasSp) then
         lines[#lines + 1] = "set AZURE_STORAGE_CONNECTION_STRING, or"
            .. " AZURE_TENANT_ID, AZURE_CLIENT_ID, AZURE_CLIENT_SECRET and"
            .. " AZURE_STORAGE_ACCOUNT"
      end
      return lines
   end,

   setup = function()
      live:info("container " .. CONTAINER .. ", objects below " .. PREFIX)
   end,

   -- remove the test objects with whatever credentials there are; on an
   -- account with a hierarchical namespace, folders are entries of
   -- their own, which deleteTree removes as well
   cleanup = function(keep)
      if keep then return end
      local b = CS and withKey() or withSp()
      local ok, msg, inf = b:deleteTree(CONTAINER, PREFIX)
      check("clean up below " .. PREFIX .. " with deleteTree", ok,
            why(msg, inf))
      local st = b:head(CONTAINER, PREFIX:sub(1, -2))
      check("no folder " .. PREFIX:sub(1, -2) .. " is left",
            not (st and st.directory))
   end,
})
