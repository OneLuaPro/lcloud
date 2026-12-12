-- Tests of the Azure backend (lcloud.backend.azure).
--
-- Three parts:
--
-- * offline: the backend runs against the recorder of
--   spec/support/recorder.lua in place of `lcloud.core.http`, which
--   records each request and answers with canned responses. It checks
--   what goes over the wire (URLs, headers, SAS, block lists, the token
--   request of a service principal) and how the answers of Azure become
--   results and failures. The recorder checks every Shared Key
--   signature with the reference signer of spec/support/fakeAzure.lua,
--   which is itself checked against vectors of azure-storage-blob.
-- * the fake Azure of spec/support/fakeAzure.lua, which keeps blobs in
--   memory and checks every signature, SAS and token: `spec/contract.lua`
--   with the account key, with a SAS token (path style over http, as
--   with emulators), with a service principal and with a hierarchical
--   namespace, plus checks beyond the contract (presigned URLs, abort,
--   tokens, real folders). It needs no server.
-- * live: against Azure, only with LCLOUD_TEST_LIVE=1: the contract
--   against the container AZURE_TEST_CONTAINER (needed),
--   with the account key of AZURE_STORAGE_CONNECTION_STRING and with
--   the service principal of AZURE_TENANT_ID, AZURE_CLIENT_ID,
--   AZURE_CLIENT_SECRET and AZURE_STORAGE_ACCOUNT, each where it is
--   set. Each run moves about 2 MiB up and 1 MiB down and removes its
--   objects below lcloud_contract/<random>/. tests/live/azure.lua tests
--   more cases.

local crypto = require("lcloud.core.crypto")
local errors = require("lcloud.core.errors")
local stream = require("lcloud.core.stream")
local util = require("lcloud.core.util")
local fakeAzure = require("spec.support.fakeAzure")
local recorder = require("spec.support.recorder")
local withHttp = require("spec.support.withhttp")

local MODULE = "lcloud.backend.azure"

local ACCOUNT = "acc"
local KEY = crypto.base64(string.rep("k", 32))
local CS = "DefaultEndpointsProtocol=https;AccountName=" .. ACCOUNT
   .. ";AccountKey=" .. KEY .. ";EndpointSuffix=core.windows.net"
local HOST = "https://acc.blob.core.windows.net"
local LOGIN = "https://login.microsoftonline.com"

-- the well-known account of the Azure storage emulators
local DEV_ACCOUNT = "devstoreaccount1"
local DEV_KEY = "Eby8vdM02xNOcqFlqUwJPLlmEtlCDXJ1OUzFT50uSRZ6IFsuFq2UVErCz4I6"
   .. "tq/K1SZFPTOtr/KBHBeksoGMGw=="

----------------------------------------------------------------------
-- helpers

-- a header of a request, by name in any case
local hdr = recorder.hdr

-- scheme, host, path and the decoded query of a URL
local splitUrl = fakeAzure.splitUrl

-- the Shared Key signature of a request, computed independently of the
-- backend; `size` is the length of the body when no Content-Length
-- header was given (curl sends it then)
local sharedKey = fakeAzure.sharedKey

-- check the Authorization header of a recorded request
local function assertSigned(rec, account, key)
   local auth = hdr(rec.headers, "Authorization")
   assert.is_string(auth, "request without Authorization")
   local acc, sig = auth:match("^SharedKey ([^:]+):(.+)$")
   assert.are.equal(account or ACCOUNT, acc)
   assert.are.equal(sharedKey(account or ACCOUNT, key or KEY, rec.method,
                              rec.url, rec.headers,
                              rec.body and #rec.body),
                    sig, "Shared Key signature of " .. rec.method .. " "
                       .. rec.url)
end

-- the signature of a service SAS (versions 2020-12-06 and later)
local serviceSasSig = fakeAzure.serviceSasSig

local function errorXml(code, msg)
   return '<?xml version="1.0" encoding="utf-8"?><Error><Code>' .. code
      .. "</Code><Message>" .. (msg or code) .. "\nRequestId:r-1\nTime:"
      .. "2025-12-05T12:00:00.0000000Z</Message></Error>"
end

local assertFailure = require("spec.support.failure")("azure")

local HTTP_DATE = "Fri, 05 Dec 2025 12:00:00 GMT"
local HTTP_TIME = util.timegm(2025, 12, 5, 12, 0, 0)

----------------------------------------------------------------------
-- offline

describe("azure backend, offline", function()
   local fake

   -- the backend module, loaded afresh with the recorder as core.http
   local function load()
      return withHttp(fake.module, function() return require(MODULE) end)
   end

   local function new(cfg, opts)
      return withHttp(fake.module, function()
            return require(MODULE).new(cfg, opts or {})
      end)
   end

   before_each(function()
      fake = recorder.new({ [ACCOUNT] = KEY, [DEV_ACCOUNT] = DEV_KEY })
   end)

   describe("Shared Key", function()
      it("the checker matches azure-storage-blob", function()
         local date = "Fri, 05 Dec 2025 12:00:00 GMT"
         local base = "https://devstoreaccount1.blob.core.windows.net"
         assert.are.equal(
            "Z80W8dVcapiwoeM62CEGjXTCx1HRkYJ+lhpvzfXjLfo=",
            sharedKey(DEV_ACCOUNT, DEV_KEY, "GET",
                      base .. "/probe/dir/a%20b.txt",
                      { ["x-ms-date"] = date, ["x-ms-version"] = "2021-12-02",
                        ["x-ms-range"] = "bytes=0-4" }))
         assert.are.equal(
            "mYz5gzGz74AClg/NVDe1scZID2lemAiruQmanvqFNkw=",
            sharedKey(DEV_ACCOUNT, DEV_KEY, "PUT", base .. "/probe/dir/x.txt",
                      { ["x-ms-date"] = date, ["x-ms-version"] = "2021-12-02",
                        ["x-ms-blob-type"] = "BlockBlob",
                        ["Content-Type"] = "text/plain; charset=utf-8",
                        ["Content-Length"] = "5" }))
         assert.are.equal(
            "ZTw3mZ4V8OzkxBva+/npOMCEcVcV6nXB+VF64xxehyQ=",
            sharedKey(DEV_ACCOUNT, DEV_KEY, "GET", base .. "/probe?"
                         .. "restype=container&comp=list&prefix=dir%2F"
                         .. "&maxresults=2",
                      { ["x-ms-date"] = date,
                        ["x-ms-version"] = "2021-12-02" }))
         local q = { sp = "r", st = "2025-12-05T12:00:00Z",
                     se = "2025-12-05T13:00:00Z", spr = "https,http",
                     sv = "2026-10-06", sr = "b" }
         assert.are.equal("3LzGhQu8pfMMpnR2DZNymxYsy8RlIiC9Ff542JL84sI=",
                          serviceSasSig(DEV_KEY, q,
                                        "/blob/devstoreaccount1/probe/"
                                           .. "dir/x.txt"))
      end)

      it("signs each request of a connection string", function()
         local b = new({ connectionString = CS })
         fake.route = function() return 200, { ["content-length"] = "1" } end
         assert(b:head("cont", "dir/a.txt"))
         local rec = fake.last()
         assert.are.equal("HEAD", rec.method)
         assert.are.equal(HOST .. "/cont/dir/a.txt", rec.url)
         assert.is_string(hdr(rec.headers, "x-ms-version"))
         assert.is_number(util.parseHttpDate(hdr(rec.headers, "x-ms-date")))
         assertSigned(rec)
      end)

      it("takes accountName and accountKey", function()
         local b = new({ accountName = ACCOUNT, accountKey = KEY })
         fake.route = function() return 200, { ["content-length"] = "1" } end
         assert(b:head("cont", "a.txt"))
         assert.are.equal(HOST .. "/cont/a.txt", fake.last().url)
         assertSigned(fake.last())
      end)

      it("builds the endpoint from EndpointSuffix", function()
         local b = new({ connectionString = CS:gsub(
                            "core%.windows%.net", "core.chinacloudapi.cn") })
         fake.route = function() return 200, {}, "x" end
         assert(b:get("cont", "a.txt"))
         assert.are.equal("https://acc.blob.core.chinacloudapi.cn/cont/a.txt",
                          fake.last().url)
      end)

      it("encodes object names in the path", function()
         local b = new({ connectionString = CS })
         fake.route = function() return 200, {}, "x" end
         assert(b:get("cont", "dir/a b+\xC3\xA4%.txt"))
         local rec = fake.last()
         assert.are.equal(HOST .. "/cont/dir/a%20b%2B%C3%A4%25.txt", rec.url)
         assertSigned(rec)
      end)

      it("uses a path-style endpoint of an emulator", function()
         local b = new({ connectionString =
                            "DefaultEndpointsProtocol=http;AccountName="
                            .. DEV_ACCOUNT .. ";AccountKey=" .. DEV_KEY
                            .. ";BlobEndpoint=http://127.0.0.1:10000/"
                            .. DEV_ACCOUNT .. ";" })
         fake.route = function() return 200, {}, "x" end
         assert(b:get("cont", "a.txt"))
         local rec = fake.last()
         assert.are.equal("http://127.0.0.1:10000/devstoreaccount1/cont/a.txt",
                          rec.url)
         assertSigned(rec, DEV_ACCOUNT, DEV_KEY)
      end)

      it("takes cfg.endpoint", function()
         local b = new({ accountName = DEV_ACCOUNT, accountKey = DEV_KEY,
                         endpoint = "http://127.0.0.1:10000/"
                            .. DEV_ACCOUNT })
         fake.route = function() return 200, {}, "x" end
         assert(b:get("cont", "a.txt"))
         assert.are.equal("http://127.0.0.1:10000/devstoreaccount1/cont/a.txt",
                          fake.last().url)
         assertSigned(fake.last(), DEV_ACCOUNT, DEV_KEY)
      end)
   end)

   describe("operations", function()
      local b
      before_each(function()
         b = new({ connectionString = CS })
      end)

      it("has the limits of block blobs", function()
         assert.is_table(b.limits)
         assert.are.equal(50000, b.limits.maxParts)
         assert.is_true(b.limits.minPart >= 1)
         assert.is_true(b.limits.maxPart <= 4000 * 1024 * 1024)
         assert.is_true(b.limits.maxSinglePut <= 5000 * 1024 * 1024)
      end)

      it("makes its client with provider azure and the options",
         function()
            new({ connectionString = CS }, { timeout = 7, retries = 1 })
            fake.route = function() return 200, {} end
            assert.is_table(fake.opts)
            assert.are.equal("azure", fake.opts.provider)
            assert.are.equal(7, fake.opts.timeout)
            assert.are.equal(1, fake.opts.retries)
      end)

      it("maps the headers of head", function()
         fake.route = function()
            return 200, { ["content-length"] = "5",
                          ["last-modified"] = HTTP_DATE,
                          ["etag"] = '"0x8DD1234"',
                          ["content-type"] = "text/plain",
                          ["x-ms-blob-type"] = "BlockBlob",
                          ["x-ms-meta-purpose"] = "contract",
                          ["x-ms-meta-camelcase"] = "Value" }
         end
         local st = assert(b:head("cont", "a.txt"))
         assert.are.equal(5, st.size)
         assert.are.equal(HTTP_TIME, st.modification)
         assert.are.equal("0x8DD1234", st.etag)
         assert.are.equal("text/plain", st.contentType)
         assert.are.same({ purpose = "contract", camelcase = "Value" },
                         st.metadata)
         assert.is_true(fake.last().idempotent)
      end)

      it("puts a string as a block blob", function()
         fake.route = function() return 201, { etag = '"0x1"' } end
         local r = assert(b:put("cont", "a.txt", "hello",
                                { contentType = "text/plain",
                                  metadata = { purpose = "contract" } }))
         assert.are.equal("0x1", r.etag)
         local rec = fake.last()
         assert.are.equal("PUT", rec.method)
         assert.are.equal(HOST .. "/cont/a.txt", rec.url)
         assert.are.equal("hello", rec.body)
         assert.are.equal("BlockBlob", hdr(rec.headers, "x-ms-blob-type"))
         assert.are.equal("text/plain", hdr(rec.headers, "Content-Type"))
         assert.are.equal("contract", hdr(rec.headers, "x-ms-meta-purpose"))
         assertSigned(rec)
      end)

      it("puts from a source, repeatable and with progress", function()
         fake.route = function() return 201, { etag = '"0x2"' } end
         local data = string.rep("0123456789", 1000)
         local seen
         assert(b:put("cont", "s.bin", stream.stringSource(data),
                      { progress = function(done) seen = done end }))
         local rec = fake.last()
         assert.are.equal(data, rec.body)
         assert.is_true(rec.idempotent)
         assert.are.equal(#data, seen)
         assertSigned(rec)
      end)

      it("puts an empty string", function()
         fake.route = function() return 201, { etag = '"0x3"' } end
         assert(b:put("cont", "empty", "", {}))
         assertSigned(fake.last())
      end)

      it("gets a string, ranges and into a sink", function()
         -- a range comes back as 206 from its first byte
         fake.route = function(rec)
            local a = (hdr(rec.headers, "x-ms-range") or "")
               :match("^bytes=(%d+)%-")
            if a then
               return 206, { ["content-range"] = "bytes " .. a .. "-3/5" },
                  "ell"
            end
            return 200, {}, "ell"
         end
         assert.are.equal("ell", b:get("cont", "g.txt"))
         assert.is_true(fake.last().idempotent)
         assert(b:get("cont", "g.txt", { range = { 1, 3 } }))
         local rec = fake.last()
         assert.are.equal("bytes=1-3", hdr(rec.headers, "x-ms-range"))
         assert.is_nil(hdr(rec.headers, "Range"))
         assertSigned(rec)
         assert(b:get("cont", "g.txt", { range = { 2 } }))
         assert.are.equal("bytes=2-", hdr(fake.last().headers,
                                          "x-ms-range"))
         local sink, result = stream.collector()
         assert.is_true(b:get("cont", "g.txt", { sink = sink }))
         assert.are.equal("ell", result())
      end)

      it("deletes, a missing blob too", function()
         fake.route = function() return 202, {} end
         assert.is_true(b:delete("cont", "d.txt"))
         local rec = fake.last()
         assert.are.equal("DELETE", rec.method)
         assert.is_true(rec.idempotent)
         assert.are.equal("include", hdr(rec.headers, "x-ms-delete-snapshots"))
         assertSigned(rec)
         fake.route = function()
            return 404, { ["x-ms-error-code"] = "BlobNotFound" },
               errorXml("BlobNotFound")
         end
         assert.is_true(b:delete("cont", "d.txt"))
         -- a missing container is no success
         fake.route = function()
            return 404, { ["x-ms-error-code"] = "ContainerNotFound" },
               errorXml("ContainerNotFound")
         end
         local r, msg, info = b:delete("cont", "d.txt")
         assertFailure("NotFound", r, msg, info)
         assert.are.equal("ContainerNotFound", info.code)
      end)

      it("lists with prefixes and pages", function()
         local page = [[<?xml version="1.0" encoding="utf-8"?>
<EnumerationResults ServiceEndpoint="https://acc.blob.core.windows.net/"
 ContainerName="cont"><Prefix>p/</Prefix><Marker>m1</Marker>
<MaxResults>2</MaxResults><Delimiter>/</Delimiter><Blobs>
<Blob><Name>p/a</Name><Properties>
<Last-Modified>Fri, 05 Dec 2025 12:00:00 GMT</Last-Modified>
<Etag>0x8DD0001</Etag><Content-Length>3</Content-Length>
<Content-Type>text/plain</Content-Type><BlobType>BlockBlob</BlobType>
</Properties><OrMetadata /></Blob>
<BlobPrefix><Name>p/d/</Name></BlobPrefix>
</Blobs><NextMarker>m2</NextMarker></EnumerationResults>]]
         fake.route = function() return 200, {}, page end
         local r = assert(b:list("cont", "p/", { delimiter = "/",
                                                 maxKeys = 2,
                                                 token = "m1" }))
         local rec = fake.last()
         assert.are.equal("GET", rec.method)
         local _, _, path, q = splitUrl(rec.url)
         assert.are.equal("/cont", path)
         assert.are.equal("container", q.restype)
         assert.are.equal("list", q.comp)
         assert.are.equal("p/", q.prefix)
         assert.are.equal("/", q.delimiter)
         assert.are.equal("2", q.maxresults)
         assert.are.equal("m1", q.marker)
         assertSigned(rec)
         assert.are.equal(1, #r.items)
         assert.are.same({ key = "p/a", size = 3, modification = HTTP_TIME,
                           etag = "0x8DD0001" },
                         { key = r.items[1].key, size = r.items[1].size,
                           modification = r.items[1].modification,
                           etag = r.items[1].etag })
         assert.are.same({ "p/d/" }, r.prefixes)
         assert.are.equal("m2", r.next)

         fake.route = function()
            return 200, {}, '<?xml version="1.0" encoding="utf-8"?>'
               .. "<EnumerationResults><Blobs /><NextMarker />"
               .. "</EnumerationResults>"
         end
         r = assert(b:list("cont", "none/", {}))
         assert.are.same({}, r.items)
         assert.are.same({}, r.prefixes)
         assert.is_nil(r.next)
         _, _, _, q = splitUrl(fake.last().url)
         assert.is_nil(q.marker)
         assert.is_nil(q.delimiter)
      end)

      it("fails a listing without EnumerationResults", function()
         fake.route = function() return 200, {}, "<Other />" end
         local r, msg, info = b:list("cont", "", {})
         assertFailure("Server", r, msg, info)
         assert.are.equal("BadResponse", info.code)
      end)

      it("copies on the server", function()
         fake.route = function()
            return 202, { ["x-ms-copy-status"] = "success",
                          ["x-ms-copy-id"] = "id1" }
         end
         assert.is_true(b:copy("cont", "src dir/a.txt", "cont2", "b.txt"))
         local rec = fake.last()
         assert.are.equal("PUT", rec.method)
         assert.are.equal(HOST .. "/cont2/b.txt", rec.url)
         assert.are.equal(HOST .. "/cont/src%20dir/a.txt",
                          hdr(rec.headers, "x-ms-copy-source"))
         assertSigned(rec)
      end)

      it("waits for a pending copy", function()
         local waits = {}
         stub(util, "sleep", function(t) waits[#waits + 1] = t end)
         local n = 0
         fake.route = function(rec)
            if rec.method == "PUT" then
               return 202, { ["x-ms-copy-status"] = "pending",
                             ["x-ms-copy-id"] = "id1" }
            end
            n = n + 1
            return 200, { ["x-ms-copy-status"] = n < 2 and "pending"
                             or "success",
                          ["x-ms-copy-id"] = "id1",
                          ["content-length"] = "3" }
         end
         assert.is_true(b:copy("cont", "a", "cont", "b"))
         util.sleep:revert()
         assert.are.equal(2, n)
         assert.are.same({ 0.2, 0.4 }, waits)
      end)

      it("fails a copy still pending after an hour as Timeout", function()
         local waited = 0
         stub(util, "sleep", function(t) waited = waited + t end)
         fake.route = function()
            return 202, { ["x-ms-copy-status"] = "pending" }
         end
         local r, msg, info = b:copy("cont", "a", "cont", "b")
         util.sleep:revert()
         assertFailure("Timeout", r, msg, info)
         assert.are.equal("CopyPending", info.code)
         assert.is_true(waited >= 3600 and waited < 3610, waited)
      end)

      it("fails a copy when asking for its state fails", function()
         stub(util, "sleep")
         fake.route = function(rec)
            if rec.method == "PUT" then
               return 202, { ["x-ms-copy-status"] = "pending" }
            end
            return 403, { ["x-ms-error-code"] = "AuthenticationFailed" }
         end
         local r, msg, info = b:copy("cont", "a", "cont", "b")
         util.sleep:revert()
         assertFailure("Auth", r, msg, info)
         assert.are.equal("HEAD", fake.last().method)
      end)

      it("aborts the blocks when progress of fs raises an error",
         function()
            fake.route = function(rec)
               if rec.method == "HEAD" then
                  return 404, { ["x-ms-error-code"] = "BlobNotFound" }
               end
               return 201, { etag = '"0x1"' }
            end
            -- parts of 4 bytes, so that 10 bytes go up in three parts
            b.limits.minPart, b.limits.maxSinglePut = 4, 8
            local fs = require("lcloud").new({ chunkSize = 4 })
            fs.backends.azure = b
            -- a clock that runs fast, so that every call of progress
            -- comes through; the error comes from the second block
            local t = 0
            stub(util, "now", function() t = t + 1; return t end)
            local ok, err = pcall(fs.write, fs, "az://cont/m.bin",
                                  "0123456789", {
                                     progress = function(done)
                                        if done > 4 then
                                           error("boom", 0)
                                        end
                                  end })
            util.now:revert()
            assert.is_false(ok)
            assert.are.equal("boom", err)
            -- two blocks went up; the abort commits an empty list and
            -- deletes the blob
            local seen = {}
            for _, r in ipairs(fake.requests) do
               local _, _, _, q = splitUrl(r.url)
               seen[#seen + 1] = r.method .. " " .. (q.comp or "")
            end
            assert.are.same({ "PUT block", "PUT block", "HEAD ",
                              "PUT blocklist", "DELETE " }, seen)
      end)

      it("uploads blocks and commits them in the order of the parts",
         function()
            fake.route = function(rec)
               if rec.url:find("comp=blocklist", 1, true) then
                  return 201, { etag = '"0xC"' }
               end
               return 201, {}
            end
            local h = assert(b:mpCreate("cont", "mp.bin",
                                        { contentType = "application/x-t",
                                          metadata = { m = "v" } }))
            assert.is_true(b:mpPart(h, 2, stream.stringSource("BB")))
            assert.is_true(b:mpPart(h, 1, stream.stringSource("A")))
            local ids = {}
            for _, r in ipairs(fake.requests) do
               local _, _, _, q = splitUrl(r.url)
               if q.comp == "block" then
                  assert.are.equal("PUT", r.method)
                  assert.is_string(q.blockid)
                  assert.is_true(r.idempotent)
                  assertSigned(r)
                  ids[#ids + 1] = { id = q.blockid, body = r.body }
               end
            end
            assert.are.equal(2, #ids)
            assert.are.equal(#ids[1].id, #ids[2].id,
                             "block ids of one blob need the same length")
            assert.are_not.equal(ids[1].id, ids[2].id)
            assert.are.equal("BB", ids[1].body)
            assert.are.equal("A", ids[2].body)

            local r = assert(b:mpComplete(h))
            assert.are.equal("0xC", r.etag)
            local rec = fake.last()
            local _, _, path, q = splitUrl(rec.url)
            assert.are.equal("PUT", rec.method)
            assert.are.equal("/cont/mp.bin", path)
            assert.are.equal("blocklist", q.comp)
            assertSigned(rec)
            local list = {}
            for tag, id in rec.body:gmatch("<(%a+)>([^<]*)</%a+>") do
               if tag == "Latest" or tag == "Uncommitted" then
                  list[#list + 1] = id
               end
            end
            assert.are.same({ ids[2].id, ids[1].id }, list,
                            "the block list follows the part numbers")
            assert.are.equal("application/x-t",
                             hdr(rec.headers, "x-ms-blob-content-type"))
            assert.are.equal("v", hdr(rec.headers, "x-ms-meta-m"))
      end)

      it("deletes only its own empty blob on abort", function()
         for _, deleteStatus in ipairs({ 202, 412 }) do
            fake.requests = {}
            fake.route = function(rec)
               if rec.method == "HEAD" then
                  return 404, { ["x-ms-error-code"] = "BlobNotFound" }
               end
               if rec.url:find("comp=blocklist", 1, true) then
                  return 201, { etag = '"0xMINE"' }
               end
               if rec.method == "DELETE" then
                  if deleteStatus == 412 then
                     return 412, { ["x-ms-error-code"] = "ConditionNotMet" },
                        "<Error><Code>ConditionNotMet</Code></Error>"
                  end
                  return 202, {}
               end
               return 201, {}
            end
            local h = assert(b:mpCreate("cont", "race.bin", {}))
            assert.is_true(b:mpPart(h, 1, stream.stringSource("A")))
            -- 412: another writer put a blob there since; it stays, and
            -- the abort still counts as done
            assert.is_true(b:mpAbort(h))
            local del = fake.last()
            assert.are.equal("DELETE", del.method)
            assert.are.equal('"0xMINE"', hdr(del.headers, "If-Match"))
         end
      end)

      it("deletes on abort as delete does, and repeats safely", function()
         fake.route = function(rec)
            if rec.method == "HEAD" then
               return 404, { ["x-ms-error-code"] = "BlobNotFound" }
            end
            if rec.url:find("comp=blocklist", 1, true) then
               return 201, { etag = '"0xMINE"' }
            end
            if rec.method == "DELETE" then
               return 404, { ["x-ms-error-code"] = "ContainerNotFound" },
                  errorXml("ContainerNotFound")
            end
            return 201, {}
         end
         local h = assert(b:mpCreate("cont", "gone.bin", {}))
         assert.is_true(b:mpPart(h, 1, stream.stringSource("A")))
         local ok, _, info = b:mpAbort(h)
         assert.is_nil(ok)
         assert.are.equal("ContainerNotFound", info.code)
         local del = fake.last()
         assert.are.equal("DELETE", del.method)
         assert.are.equal("include",
                          hdr(del.headers, "x-ms-delete-snapshots"))
         assert.is_true(del.idempotent)
      end)

      it("keeps the empty blob when the commit has no ETag", function()
         fake.route = function(rec)
            if rec.method == "HEAD" then
               return 404, { ["x-ms-error-code"] = "BlobNotFound" }
            end
            return 201, {}
         end
         local h = assert(b:mpCreate("cont", "noetag.bin", {}))
         assert.is_true(b:mpPart(h, 1, stream.stringSource("A")))
         local ok, _, info = b:mpAbort(h)
         assert.is_nil(ok)
         assert.are.equal("Server", info.kind)
         assert.are.equal("BadResponse", info.code)
         for _, r in ipairs(fake.requests) do
            assert.are_not.equal("DELETE", r.method)
         end
      end)

      it("repeats the delete of its empty blob on a second abort",
         function()
            local deletes = 0
            fake.route = function(rec)
               if rec.method == "HEAD" then
                  return 404, { ["x-ms-error-code"] = "BlobNotFound" }
               end
               if rec.url:find("comp=blocklist", 1, true) then
                  return 201, { etag = '"0xMINE"' }
               end
               if rec.method == "DELETE" then
                  deletes = deletes + 1
                  if deletes == 1 then
                     return 500, { ["x-ms-error-code"] = "InternalError" },
                        errorXml("InternalError")
                  end
                  return 202, {}
               end
               return 201, {}
            end
            local h = assert(b:mpCreate("cont", "retry.bin", {}))
            assert.is_true(b:mpPart(h, 1, stream.stringSource("A")))
            local ok, _, info = b:mpAbort(h)
            assert.is_nil(ok)
            assert.are.equal("Server", info.kind)
            -- the second abort deletes again, with the same condition,
            -- and sends nothing else
            local n = #fake.requests
            assert.is_true(b:mpAbort(h))
            assert.are.equal(n + 1, #fake.requests)
            local del = fake.last()
            assert.are.equal("DELETE", del.method)
            assert.are.equal('"0xMINE"', hdr(del.headers, "If-Match"))
            -- done: a third abort sends nothing
            assert.is_true(b:mpAbort(h))
            assert.are.equal(n + 1, #fake.requests)
         end)

      it("fails a second abort after a commit without ETag", function()
         local committed = false
         fake.route = function(rec)
            if rec.method == "HEAD" then
               -- the empty blob of the first abort is there
               if committed then
                  return 200, { ["content-length"] = "0",
                                ["last-modified"] = HTTP_DATE }
               end
               return 404, { ["x-ms-error-code"] = "BlobNotFound" }
            end
            if rec.url:find("comp=blocklist", 1, true) then
               committed = true
            end
            return 201, {}
         end
         local h = assert(b:mpCreate("cont", "twice.bin", {}))
         assert.is_true(b:mpPart(h, 1, stream.stringSource("A")))
         assert.is_nil((b:mpAbort(h)))
         local n = #fake.requests
         local ok, msg, info = b:mpAbort(h)
         assert.is_nil(ok)
         assert.matches("no ETag", msg)
         assert.are.equal("BadResponse", info.code)
         assert.are.equal(n, #fake.requests, "no new request")
      end)

      it("finds its empty blob after a lost answer to the commit",
         function()
            -- the commit worked, but its answer was lost: the repeat
            -- gets 409, or the connection fails; a blob of another
            -- writer has no mark of ours and stays
            for _, case in ipairs({ "409", "lost", "other" }) do
               fake.requests = {}
               local h
               local committed = false
               fake.route = function(rec)
                  if rec.method == "HEAD" then
                     if not committed then
                        return 404, { ["x-ms-error-code"] = "BlobNotFound" }
                     end
                     return 200, {
                        ["content-length"] = "0",
                        ["last-modified"] = HTTP_DATE, etag = '"0xMINE"',
                        ["x-ms-meta-lcloudabort"] = case == "other"
                           and "someone" or h.id }
                  end
                  if rec.url:find("comp=blocklist", 1, true) then
                     committed = true
                     assert.are.equal(h.id, hdr(rec.headers,
                                                "x-ms-meta-lcloudabort"))
                     if case == "lost" then
                        return nil, "connection reset", errors.info({
                                  provider = "azure", kind = "Transport" })
                     end
                     return 409, { ["x-ms-error-code"] = "BlobAlreadyExists" },
                        errorXml("BlobAlreadyExists")
                  end
                  if rec.method == "DELETE" then return 202, {} end
                  return 201, {}
               end
               h = assert(b:mpCreate("cont", "lost.bin", {}))
               assert.is_true(b:mpPart(h, 1, stream.stringSource("A")))
               assert.is_true(b:mpAbort(h), case)
               local last = fake.last()
               if case == "other" then
                  assert.are_not.equal("DELETE", last.method)
               else
                  assert.are.equal("DELETE", last.method, case)
                  assert.are.equal('"0xMINE"', hdr(last.headers, "If-Match"))
               end
            end
      end)

      it("leaves an existing blob alone on abort", function()
         fake.route = function(rec)
            if rec.method == "HEAD" then
               return 200, { ["content-length"] = "3",
                             ["last-modified"] = HTTP_DATE,
                             etag = '"0x1"' }
            end
            return 201, {}
         end
         local h = assert(b:mpCreate("cont", "old.bin", {}))
         assert.is_true(b:mpPart(h, 1, stream.stringSource("A")))
         assert.is_true(b:mpAbort(h))
         for _, r in ipairs(fake.requests) do
            assert.are_not.equal("DELETE", r.method)
            assert.is_nil(r.url:find("comp=blocklist", 1, true))
         end
      end)

      it("limits a presigned URL to https on an https endpoint",
         function()
            local url = assert(b:presign("cont", "a.txt", { expires = 60 }))
            local q = select(4, splitUrl(url))
            assert.are.equal("https", q.spr)
            assert.are.equal(serviceSasSig(KEY, q, "/blob/acc/cont/a.txt"),
                             q.sig)
            -- Azurite and other emulators speak http: no spr there
            local dev = new({ accountName = DEV_ACCOUNT,
                              accountKey = DEV_KEY,
                              endpoint = "http://127.0.0.1:10000/"
                                 .. DEV_ACCOUNT })
            url = assert(dev:presign("cont", "a.txt", { expires = 60 }))
            q = select(4, splitUrl(url))
            assert.is_nil(q.spr)
         end)

      it("presigns with a service SAS", function()
         local url = assert(b:presign("cont", "dir/p q.txt",
                                      { expires = 600, method = "GET" }))
         local scheme, host, path, q = splitUrl(url)
         assert.are.equal("https://acc.blob.core.windows.net",
                          scheme .. "://" .. host)
         assert.are.equal("/cont/dir/p%20q.txt", path)
         assert.are.equal("b", q.sr)
         assert.are.equal("r", q.sp)
         assert.is_string(q.sv)
         local se = util.parseIsoDate(q.se)
         assert.is_true(math.abs(se - (os.time() + 600)) < 120, q.se)
         -- the signature of service SAS versions 2020-12-06 and later
         assert.is_true(q.sv >= "2020-12-06", q.sv)
         assert.are.equal(serviceSasSig(KEY, q, "/blob/acc/cont/dir/p q.txt"),
                          q.sig)
         assert.are.equal(0, #fake.requests, "presign is offline")

         url = assert(b:presign("cont", "x.txt",
                                { expires = 60, method = "PUT" }))
         q = select(4, splitUrl(url))
         -- create and write, never delete
         assert.are.equal("cw", q.sp)
      end)
   end)

   describe("real folders of a hierarchical namespace", function()
      local b
      before_each(function()
         b = new({ connectionString = CS })
      end)

      local function blob(name, folder)
         return "<Blob><Name>" .. name .. "</Name><Properties>"
            .. "<Last-Modified>" .. HTTP_DATE .. "</Last-Modified>"
            .. "<Etag>0x1</Etag><Content-Length>"
            .. (folder and "0" or "3") .. "</Content-Length></Properties>"
            .. (folder and "<Metadata><hdi_isfolder>true</hdi_isfolder>"
                   .. "</Metadata>" or "<Metadata />") .. "</Blob>"
      end

      local function page(blobs, prefixes, nextMarker)
         local parts = { '<?xml version="1.0" encoding="utf-8"?>',
                         "<EnumerationResults><Blobs>" }
         for _, x in ipairs(blobs) do parts[#parts + 1] = x end
         for _, x in ipairs(prefixes or {}) do
            parts[#parts + 1] = "<BlobPrefix><Name>" .. x
               .. "</Name></BlobPrefix>"
         end
         parts[#parts + 1] = "</Blobs><NextMarker>" .. (nextMarker or "")
            .. "</NextMarker></EnumerationResults>"
         return table.concat(parts)
      end

      it("lists objects only", function()
         fake.route = function()
            return 200, {}, page({ blob("t/a", true), blob("t/a/f.txt"),
                                   blob("t/g.txt") })
         end
         local r = assert(b:list("cont", "t/", {}))
         local keys = {}
         for _, item in ipairs(r.items) do keys[#keys + 1] = item.key end
         assert.are.same({ "t/a/f.txt", "t/g.txt" }, keys)
         local q = select(4, splitUrl(fake.last().url))
         assert.truthy(q.include and q.include:find("metadata", 1, true),
                       "list needs include=metadata to see folders")
         assertSigned(fake.last())

         fake.route = function()
            return 200, {}, page({ blob("t/a", true), blob("t/g.txt") },
                                 { "t/a/" })
         end
         r = assert(b:list("cont", "t/", { delimiter = "/" }))
         assert.are.equal(1, #r.items)
         assert.are.equal("t/g.txt", r.items[1].key)
         assert.are.same({ "t/a/" }, r.prefixes)
      end)

      it("says directory in head of a folder", function()
         fake.route = function()
            return 200, { ["content-length"] = "0",
                          ["last-modified"] = HTTP_DATE, etag = '"0x1"',
                          ["x-ms-meta-hdi_isfolder"] = "true" }
         end
         local st = assert(b:head("cont", "t/a"))
         assert.is_true(st.directory)
         fake.route = function()
            return 200, { ["content-length"] = "3",
                          ["last-modified"] = HTTP_DATE, etag = '"0x1"' }
         end
         st = assert(b:head("cont", "t/g.txt"))
         assert.is_falsy(st.directory)
      end)

      it("deletes a tree, children before parents", function()
         fake.route = function(rec)
            if rec.method == "GET" then
               return 200, {}, page({ blob("t/a", true),
                                      blob("t/a/b", true),
                                      blob("t/a/b/f.txt"),
                                      blob("t/a/g.txt"),
                                      blob("t/a-x.txt") })
            elseif rec.method == "HEAD" then
               return 200, { ["content-length"] = "0",
                             ["x-ms-meta-hdi_isfolder"] = "true" }
            end
            return 202, {}
         end
         assert.is_true(b:deleteTree("cont", "t/"))
         local deleted = {}
         for _, r in ipairs(fake.requests) do
            if r.method == "DELETE" then
               assertSigned(r)
               local _, _, path = splitUrl(r.url)
               deleted[#deleted + 1] = path:gsub("^/cont/", "")
            end
         end
         local pos = {}
         for i, name in ipairs(deleted) do pos[name] = i end
         for _, name in ipairs({ "t/a/b/f.txt", "t/a/g.txt", "t/a-x.txt",
                                 "t/a/b", "t/a" }) do
            assert.is_number(pos[name], name .. " was not deleted")
         end
         assert.is_true(pos["t/a/b/f.txt"] < pos["t/a/b"])
         assert.is_true(pos["t/a/b"] < pos["t/a"])
         assert.is_true(pos["t/a/g.txt"] < pos["t/a"])
         assert.are.equal("t", deleted[#deleted],
                          "the folder of the prefix goes last")
      end)

      it("deletes a tree over several pages", function()
         fake.route = function(rec)
            if rec.method == "GET" then
               local q = select(4, splitUrl(rec.url))
               if not q.marker then
                  return 200, {}, page({ blob("t/a.txt") }, nil, "m2")
               end
               return 200, {}, page({ blob("t/b.txt") })
            elseif rec.method == "HEAD" then
               return 404, { ["x-ms-error-code"] = "BlobNotFound" }
            end
            return 202, {}
         end
         assert.is_true(b:deleteTree("cont", "t/"))
         local deleted = {}
         for _, r in ipairs(fake.requests) do
            if r.method == "DELETE" then
               deleted[#deleted + 1] = select(3, splitUrl(r.url))
            end
         end
         assert.are.same({ "/cont/t/b.txt", "/cont/t/a.txt" }, deleted)
      end)

      it("deletes a whole container with the prefix \"\"", function()
         fake.route = function(rec)
            if rec.method == "GET" then
               return 200, {}, page({ blob("a.txt") })
            end
            return 202, {}
         end
         assert.is_true(b:deleteTree("cont", ""))
         local _, _, _, q = splitUrl(fake.requests[1].url)
         assert.is_nil(q.prefix)
         -- no folder of the prefix to look for
         assert.are.equal(2, #fake.requests)
         assert.are.equal("DELETE", fake.last().method)
      end)

      it("deletes nothing when the listing fails", function()
         fake.route = function()
            return 404, { ["x-ms-error-code"] = "ContainerNotFound" },
               errorXml("ContainerNotFound")
         end
         local r, msg, info = b:deleteTree("cont", "t/")
         assertFailure("NotFound", r, msg, info)
         assert.are.equal(1, #fake.requests)
      end)

      it("stops a tree at a failure", function()
         fake.route = function(rec)
            if rec.method == "GET" then
               return 200, {}, page({ blob("t/a", true) })
            elseif rec.method == "DELETE" then
               return 409, { ["x-ms-error-code"] = "DirectoryIsNotEmpty" },
                  errorXml("DirectoryIsNotEmpty")
            end
            return 404, { ["x-ms-error-code"] = "BlobNotFound" }
         end
         local r, msg, info = b:deleteTree("cont", "t/")
         assertFailure("Conflict", r, msg, info)
         assert.are.equal("DirectoryIsNotEmpty", info.code)
      end)

      it("wants a prefix ending in a slash", function()
         assert.has_error(function() b:deleteTree("cont", "t") end,
                          "azure: deleteTree needs a prefix ending in '/'")
      end)
   end)

   describe("SAS token", function()
      local SAS = "sv=2021-12-02&ss=b&srt=sco&sp=rwdlac"
         .. "&se=2099-01-01T00%3A00%3A00Z&sig=abc%2Bdef%3D"

      it("sends no Authorization and appends the token", function()
         for _, token in ipairs({ SAS, "?" .. SAS }) do
            fake.requests = {}
            local b = new({ accountName = ACCOUNT, sasToken = token })
            fake.route = function() return 200, {}, "x" end
            assert(b:get("cont", "a b.txt"))
            local rec = fake.last()
            assert.is_nil(hdr(rec.headers, "Authorization"))
            local _, _, path, q, qs = splitUrl(rec.url)
            assert.are.equal("/cont/a%20b.txt", path)
            assert.are.equal("abc+def=", q.sig)
            assert.is_nil(qs:find("??", 1, true))
            assert.is_nil(qs:find("&&", 1, true))
         end
      end)

      it("keeps its own query parameters next to the token", function()
         local b = new({ accountName = ACCOUNT, sasToken = SAS })
         fake.route = function()
            return 200, {}, "<EnumerationResults><Blobs />"
               .. "</EnumerationResults>"
         end
         assert(b:list("cont", "p/", {}))
         local _, _, _, q = splitUrl(fake.last().url)
         assert.are.equal("list", q.comp)
         assert.are.equal("abc+def=", q.sig)
      end)

      it("takes the token from a connection string", function()
         local b = new({ connectionString = "BlobEndpoint=https://acc.blob."
                            .. "core.windows.net/;SharedAccessSignature="
                            .. SAS })
         fake.route = function() return 200, {}, "x" end
         assert(b:get("cont", "a.txt"))
         local rec = fake.last()
         assert.is_nil(hdr(rec.headers, "Authorization"))
         local _, host, path, q = splitUrl(rec.url)
         assert.are.equal("acc.blob.core.windows.net", host)
         assert.are.equal("/cont/a.txt", path)
         assert.are.equal("abc+def=", q.sig)
      end)

      it("cannot presign, the token would leak", function()
         for _, cfg in ipairs({
               { accountName = ACCOUNT, sasToken = SAS },
               { connectionString = "BlobEndpoint=https://acc.blob."
                    .. "core.windows.net/;SharedAccessSignature=" .. SAS },
               -- a key next to the token: requests use the token, so a
               -- URL signed with the key would still carry it
               { connectionString = CS .. ";SharedAccessSignature=" .. SAS },
         }) do
            fake.requests = {}
            local b = new(cfg)
            for _, method in ipairs({ "GET", "PUT" }) do
               assertFailure("NotSupported",
                             b:presign("cont", "a.txt",
                                       { expires = 60, method = method }))
            end
            assert.are.equal(0, #fake.requests)
         end
      end)

      it("authorizes the source of a copy", function()
         local b = new({ accountName = ACCOUNT, sasToken = SAS })
         fake.route = function()
            return 202, { ["x-ms-copy-status"] = "success" }
         end
         assert.is_true(b:copy("cont", "a.txt", "cont", "b.txt"))
         local src = hdr(fake.last().headers, "x-ms-copy-source")
         local _, _, path, q = splitUrl(src)
         assert.are.equal("/cont/a.txt", path)
         assert.are.equal("abc+def=", q.sig)
      end)
   end)

   describe("service principal", function()
      local SP = { tenantId = "tid", clientId = "cid",
                   clientSecret = "s3cr3t+/=", accountName = ACCOUNT }

      local function tokenRoute(expiresIn, tokens)
         local n = 0
         return function(rec)
            if rec.url:find("/oauth2/", 1, true) then
               n = n + 1
               return 200, { ["content-type"] = "application/json" },
                  '{"token_type":"Bearer","expires_in":' .. expiresIn
                     .. ',"ext_expires_in":' .. expiresIn
                     .. ',"access_token":"' .. tokens[n] .. '"}'
            end
            return 200, { ["content-length"] = "1" }, "x"
         end
      end

      local function tokenRequests()
         return fake.find("/oauth2/")
      end

      it("fetches a token once and sends it as Bearer", function()
         local b = new(SP)
         fake.route = tokenRoute(3599, { "tok1", "tok2" })
         assert(b:head("cont", "a.txt"))
         assert(b:get("cont", "a.txt"))
         local tr = tokenRequests()
         assert.are.equal(1, #tr)
         local t = tr[1]
         assert.are.equal("POST", t.method)
         assert.are.equal(LOGIN .. "/tid/oauth2/v2.0/token", t.url)
         assert.truthy(hdr(t.headers, "Content-Type")
                          :find("application/x-www-form-urlencoded", 1,
                                true))
         local form = {}
         for pair in t.body:gmatch("[^&]+") do
            local k, v = pair:match("^([^=]*)=(.*)$")
            form[k] = util.uriDecode(v:gsub("+", " "))
         end
         assert.are.equal("client_credentials", form.grant_type)
         assert.are.equal("cid", form.client_id)
         assert.are.equal("s3cr3t+/=", form.client_secret)
         assert.are.equal("https://storage.azure.com/.default", form.scope)
         local blobs = fake.blobRequests()
         assert.are.equal(2, #blobs)
         for _, r in ipairs(blobs) do
            assert.are.equal("Bearer tok1", hdr(r.headers, "Authorization"))
            assert.truthy(r.url:find(HOST, 1, true) == 1)
            assert.truthy(hdr(r.headers, "x-ms-version") >= "2017-11-09")
         end
      end)

      it("renews a token shortly before it expires", function()
         local b = new(SP)
         fake.route = tokenRoute(60, { "tok1", "tok2", "tok3" })
         assert(b:head("cont", "a.txt"))
         assert(b:head("cont", "a.txt"))
         assert.are.equal(2, #tokenRequests())
         local blobs = fake.blobRequests()
         assert.are.equal("Bearer tok2",
                          hdr(blobs[#blobs].headers, "Authorization"))
      end)

      it("takes cfg.authority", function()
         local cfg = {}
         for k, v in pairs(SP) do cfg[k] = v end
         cfg.authority = "https://login.example.test/"
         local b = new(cfg)
         fake.route = tokenRoute(3599, { "tok1" })
         assert(b:head("cont", "a.txt"))
         assert.are.equal("https://login.example.test/tid/oauth2/v2.0/token",
                          tokenRequests()[1].url)
      end)

      it("reports a refused token as Auth, without the secret", function()
         local b = new(SP)
         fake.route = function(rec)
            if rec.url:find("/oauth2/", 1, true) then
               return 401, { ["content-type"] = "application/json" },
                  '{"error":"invalid_client","error_description":'
                     .. '"AADSTS7000215: Invalid client secret provided:'
                     .. ' s3cr3t+/="}'
            end
            return 200, {}, "x"
         end
         local r, msg, info = b:get("cont", "a.txt")
         assertFailure("Auth", r, msg, info)
         assert.are.equal(401, info.status)
         assert.are.equal("invalid_client", info.code)
         assert.is_nil(msg:find("s3cr3t", 1, true), msg)
         assert.are.equal(0, #fake.blobRequests())
      end)

      it("reports an answer without access_token as BadResponse",
         function()
            local b = new(SP)
            -- e.g. the sign-in page of a wrong authority or a proxy
            fake.route = function(rec)
               if rec.url:find("/oauth2/", 1, true) then
                  return 200, { ["content-type"] = "text/html" },
                     "<html><body>Sign in</body></html>"
               end
               return 200, {}, "x"
            end
            local r, msg, info = b:head("cont", "a.txt")
            assert.is_nil(r)
            assert.are.equal("token request: no access_token in the"
                                .. " response (Content-Type: text/html);"
                                .. " check authority and proxy", msg)
            assert.are.equal("azure", info.provider)
            assert.are.equal("Server", info.kind)
            assert.are.equal("BadResponse", info.code)
            assert.are.equal(200, info.status)
            assert.is_false(info.retryable)
            assert.are.equal(1, #tokenRequests())
            assert.are.equal(0, #fake.blobRequests())
      end)

      it("keeps a token for an hour without expires_in", function()
         local b = new(SP)
         fake.route = function(rec)
            if rec.url:find("/oauth2/", 1, true) then
               return 200, { ["content-type"] = "application/json" },
                  '{"token_type":"Bearer","access_token":"tok1"}'
            end
            return 200, { ["content-length"] = "1" }, "x"
         end
         assert(b:head("cont", "a.txt"))
         assert(b:head("cont", "a.txt"))
         assert.are.equal(1, #tokenRequests())
         local left = b.sp.expires - os.time()
         assert.is_true(left > 3590 and left <= 3600, tostring(left))
      end)

      it("masks the token in messages", function()
         local b = new(SP)
         local token = "eyJ0eXAiOiJKV1QiLCJhbGciOiJSUzI1NiJ9.secret"
         local tokens = tokenRoute(3599, { token })
         fake.route = function(rec)
            if rec.url:find("/oauth2/", 1, true) then return tokens(rec) end
            -- the bare token: "Bearer <token>" is masked by its form
            local sent = hdr(rec.headers, "Authorization"):sub(8)
            return 403, { ["x-ms-error-code"] = "AuthenticationFailed" },
               errorXml("AuthenticationFailed", "bad token " .. sent)
         end
         local r, msg, info = b:get("cont", "a.txt")
         assertFailure("Auth", r, msg, info)
         assert.is_nil(msg:find(token, 1, true), msg)
         assert.truthy(msg:find("bad token ***", 1, true), msg)
      end)

      it("reads a token without lua-cjson", function()
         -- the backend falls back to patterns when cjson.safe is missing
         local saved = package.loaded["cjson.safe"]
         package.loaded["cjson.safe"] = nil
         package.preload["cjson.safe"] = function() error("no cjson") end
         local ok, err = pcall(function()
               local b = new(SP)
               fake.route = tokenRoute(60, { "tok1", "tok2" })
               assert(b:head("cont", "a.txt"))
               assert(b:head("cont", "a.txt"))
               local blobs = fake.blobRequests()
               assert.are.equal("Bearer tok1",
                                hdr(blobs[1].headers, "Authorization"))
               -- expires_in is read as a number: renewed within the margin
               assert.are.equal("Bearer tok2",
                                hdr(blobs[2].headers, "Authorization"))
         end)
         package.preload["cjson.safe"] = nil
         package.loaded["cjson.safe"] = saved
         assert(ok, err)
      end)

      it("reports a failed token request as Transport", function()
         local b = new(SP)
         fake.route = function()
            return errors.fail("could not connect",
                               { provider = "azure", kind = "Transport" })
         end
         assertFailure("Transport", b:head("cont", "a.txt"))
      end)

      it("cannot presign", function()
         local b = new(SP)
         fake.route = tokenRoute(3599, { "tok1" })
         assertFailure("NotSupported",
                       b:presign("cont", "a.txt", { expires = 60,
                                                    method = "GET" }))
      end)
   end)

   describe("environment", function()
      local function setEnv(vars)
         stub(util, "var", function(name) return vars[name] end)
      end

      after_each(function()
         if util.var.revert then util.var:revert() end
      end)

      it("reads the connection string", function()
         setEnv({ AZURE_STORAGE_CONNECTION_STRING = CS })
         local b = new(nil)
         fake.route = function() return 200, {}, "x" end
         assert(b:get("cont", "a.txt"))
         assert.are.equal(HOST .. "/cont/a.txt", fake.last().url)
         assertSigned(fake.last())
      end)

      it("says Auth without any credentials", function()
         setEnv({})
         local b, msg, info = new(nil)
         assertFailure("Auth", b, msg, info)
         assert.are.equal("NoCredentials", info.code)
      end)

      it("reads a service principal", function()
         setEnv({ AZURE_TENANT_ID = "tid", AZURE_CLIENT_ID = "cid",
                  AZURE_CLIENT_SECRET = "sec", AZURE_STORAGE_ACCOUNT = "acc" })
         local b = new(nil)
         fake.route = function(rec)
            if rec.url:find("/oauth2/", 1, true) then
               return 200, {}, '{"access_token":"tok","expires_in":3599}'
            end
            return 200, {}, "x"
         end
         assert(b:get("cont", "a.txt"))
         assert.are.equal(LOGIN .. "/tid/oauth2/v2.0/token",
                          fake.requests[1].url)
         assert.are.equal("Bearer tok",
                          hdr(fake.last().headers, "Authorization"))
         assert.are.equal(HOST .. "/cont/a.txt", fake.last().url)
      end)
   end)

   describe("failures", function()
      local b
      before_each(function()
         b = new({ connectionString = CS })
      end)

      it("refuses an endpoint other than http or https",
         function()
            local function bad(ep)
               return "azure: bad endpoint '" .. ep .. "'; it must start"
                  .. " with http:// or https://"
            end
            for _, ep in ipairs({ "ftp://acc.example/", "file:///tmp/x",
                                  "acc.blob.core.windows.net" }) do
               assert.has_error(function()
                     new({ accountName = ACCOUNT, accountKey = KEY,
                           endpoint = ep })
               end, bad(ep))
            end
            assert.has_error(function()
                  new({ connectionString = "BlobEndpoint=gopher://x/;"
                           .. "AccountName=acc;AccountKey=" .. KEY })
            end, bad("gopher://x/"))
            local up = new({ accountName = ACCOUNT, accountKey = KEY,
                             endpoint = "HTTPS://acc.example" })
            fake.route = function() return 200, {}, "x" end
            assert(up:get("cont", "a.txt"))
            assert.truthy(fake.last().url:find("^https://acc%.example/"))
         end)

      it("drops blanks around the account key", function()
         for _, key in ipairs({ KEY .. " ", " " .. KEY, KEY .. "\r\n",
                                "\t" .. KEY .. " \n" }) do
            fake.requests = {}
            local kb = new({ accountName = ACCOUNT, accountKey = key })
            fake.route = function() return 200, {}, "x" end
            assert(kb:get("cont", "a.txt"))
            local cb = new({ connectionString = "AccountName=acc;"
                                .. "AccountKey=" .. key })
            assert(cb:get("cont", "a.txt"))
            for _, rec in ipairs(fake.requests) do
               assertSigned(rec)
            end
         end
      end)

      it("refuses an account key that is not Base64", function()
         for _, key in ipairs({ "not base64!", "abc", "####", "abcd!",
                                "ab cd", "ab=c", "YQ", "a2V5\na2V5", "   " }) do
            assert.has_error(function()
                  new({ accountName = ACCOUNT, accountKey = key })
            end, "azure: the account key is not Base64")
            assert.has_error(function()
                  new({ connectionString = "AccountName=acc;AccountKey="
                           .. key })
            end, "azure: the account key is not Base64")
         end
      end)

      it("refuses unknown cfg fields", function()
         assert.has_error(function()
               new({ accountName = ACCOUNT, accountKey = KEY,
                     endpiont = "https://example.invalid" })
         end, "azure: unknown field cfg.endpiont")
      end)

      it("refuses a bad maxKeys", function()
         for _, n in ipairs({ 0, -1, 1.5, "10" }) do
            assert.has_error(function()
                  b:list("cont", "", { maxKeys = n })
            end, "azure: maxKeys must be a positive integer")
         end
         assert.are.equal(0, #fake.requests)
      end)

      it("has its own copy of limits", function()
         local mod = load()
         local b2 = mod.new({ connectionString = CS }, {})
         assert.are_not.equal(mod.limits, b2.limits)
         assert.are.same(mod.limits, b2.limits)
      end)

      it("names a failed or aborted copy CopyFailed or CopyAborted",
         function()
            for state, code in pairs({ failed = "CopyFailed",
                                       aborted = "CopyAborted" }) do
               fake.route = function()
                  return 202, { ["x-ms-copy-status"] = state,
                                ["x-ms-copy-status-description"] = "boom" }
               end
               local r, _, info = b:copy("cont", "a", "cont", "b")
               assert.is_nil(r)
               assert.are.equal("Server", info.kind)
               assert.are.equal(code, info.code)
               assert.is_false(info.retryable)
            end
         end)

      local cases = {
         { 404, "BlobNotFound", "NotFound" },
         { 404, "ContainerNotFound", "NotFound" },
         { 403, "AuthenticationFailed", "Auth" },
         { 403, "AuthorizationPermissionMismatch", "AccessDenied" },
         { 403, "AuthorizationFailure", "AccessDenied" },
         { 409, "BlobAlreadyExists", "Conflict" },
         { 412, "ConditionNotMet", "Conflict" },
         { 409, "DirectoryIsNotEmpty", "Conflict" },
         { 400, "InvalidHeaderValue", "Invalid" },
         { 400, "InvalidQueryParameterValue", "Invalid" },
         { 503, "ServerBusy", "Throttled" },
         { 500, "InternalError", "Server" },
         { 500, "OperationTimedOut", "Timeout" },
      }

      for _, c in ipairs(cases) do
         local status, code, kind = c[1], c[2], c[3]
         it("maps " .. status .. " " .. code .. " to " .. kind, function()
            fake.route = function()
               return status, { ["x-ms-error-code"] = code,
                                ["x-ms-request-id"] = "req-42",
                                ["content-type"] = "application/xml" },
                  errorXml(code)
            end
            local r, msg, info = b:get("cont", "a.txt")
            assertFailure(kind, r, msg, info)
            assert.are.equal(status, info.status)
            assert.are.equal(code, info.code)
            assert.are.equal("req-42", info.requestId)
            -- the message ends at the first line of the error document
            assert.is_nil(msg:find("RequestId", 1, true), msg)
         end)
      end

      it("takes the code from the XML without the header", function()
         fake.route = function()
            return 404, {}, errorXml("BlobNotFound")
         end
         local r, msg, info = b:get("cont", "a.txt")
         assertFailure("NotFound", r, msg, info)
         assert.are.equal("BlobNotFound", info.code)
      end)

      it("maps a HEAD without a body by its header", function()
         fake.route = function()
            return 404, { ["x-ms-error-code"] = "BlobNotFound",
                          ["x-ms-request-id"] = "req-1" }
         end
         local r, msg, info = b:head("cont", "a.txt")
         assertFailure("NotFound", r, msg, info)
         assert.are.equal("BlobNotFound", info.code)
         assert.are.equal("req-1", info.requestId)
      end)

      it("maps a status without any code", function()
         fake.route = function() return 502, {}, "<html>bad gateway</html>" end
         local r, msg, info = b:head("cont", "a.txt")
         assertFailure("Server", r, msg, info)
         assert.are.equal(502, info.status)
      end)

      it("passes failures of the transport on", function()
         fake.route = function()
            return errors.fail("could not resolve host",
                               { provider = "azure", kind = "Transport",
                                 code = "COULDNT_RESOLVE_HOST" })
         end
         assertFailure("Transport", b:get("cont", "a.txt"))
      end)

      it("masks the key in messages", function()
         fake.route = function(rec)
            return 403, { ["x-ms-error-code"] = "AuthenticationFailed" },
               errorXml("AuthenticationFailed",
                        "Server failed to authenticate the request. "
                           .. "The MAC signature found in the HTTP request '"
                           .. hdr(rec.headers, "Authorization")
                           .. "' is not the same. Key " .. KEY)
         end
         local r, msg, info = b:get("cont", "a.txt")
         assertFailure("Auth", r, msg, info)
         assert.is_nil(msg:find(KEY, 1, true), msg)
         local sig = hdr(fake.last().headers, "Authorization")
            :match(":(.+)$")
         assert.is_nil(msg:find(sig, 1, true), msg)
      end)

      it("masks a SAS token in messages", function()
         local sb = new({ accountName = ACCOUNT,
                          sasToken = "sv=2021-12-02&sp=r&sig=SECRETSIG" })
         fake.route = function(rec)
            return 403, { ["x-ms-error-code"] = "AuthenticationFailed" },
               errorXml("AuthenticationFailed", "bad url " .. rec.url)
         end
         local r, msg, info = sb:get("cont", "a.txt")
         assertFailure("Auth", r, msg, info)
         assert.is_nil(msg:find("SECRETSIG", 1, true), msg)
      end)
   end)
   describe("misuse", function()
      local b
      before_each(function()
         b = new({ connectionString = CS })
         fake.route = function() return 201, { etag = '"0x1"' } end
      end)

      -- each call raises exactly this error and sends nothing
      local function misuse(msg, fn)
         local n = #fake.requests
         assert.has_error(fn, msg)
         assert.are.equal(n, #fake.requests)
      end

      it("refuses bad container and blob names", function()
         local container = "azure: container must be a non-empty string"
         local key = "azure: key must be a non-empty string"
         misuse(container, function() b:head("", "k") end)
         misuse(container, function() b:head(nil, "k") end)
         misuse(key, function() b:head("cont", "") end)
         misuse(key, function() b:get("cont", 5) end)
         misuse(container, function() b:list(7, "", {}) end)
         misuse(key, function() b:put("cont", {}, "x", {}) end)
      end)

      it("refuses a bad range and a bad source", function()
         for _, range in ipairs({ { -1 }, { 1.5 }, { 5, 2 }, { "1" } }) do
            misuse("azure: bad range", function()
                      b:get("cont", "k", { range = range })
            end)
         end
         misuse("azure: put needs a string or a source", function()
                   b:put("cont", "k", 42, {})
         end)
         misuse("azure: ifVersion must be a non-empty string", function()
                   b:get("cont", "k", { ifVersion = 7 })
         end)
         misuse("azure: onMeta must be a function", function()
                   b:get("cont", "k", { onMeta = "x" })
         end)
      end)

      it("refuses bad upload handles and part numbers", function()
         local handle = "azure: %s needs an upload handle"
         misuse(handle:format("mpPart"), function()
                   b:mpPart({}, 1, "x")
         end)
         misuse(handle:format("mpComplete"), function()
                   b:mpComplete(nil)
         end)
         misuse(handle:format("mpAbort"), function() b:mpAbort("h") end)
         local h = assert(b:mpCreate("cont", "k", {}))
         for _, n in ipairs({ 0, 50001, 1.5 }) do
            misuse("azure: bad part number " .. n, function()
                      b:mpPart(h, n, "x")
            end)
         end
         misuse("azure: mpPart needs a string or a source", function()
                   b:mpPart(h, 1, 42)
         end)
      end)

      it("refuses a bad method or expiry for presign", function()
         misuse("azure: presign method must be GET or PUT", function()
                   b:presign("cont", "k", { method = "DELETE" })
         end)
         for _, e in ipairs({ 0, -5 }) do
            misuse("azure: presign expires must be a positive number",
                   function() b:presign("cont", "k", { expires = e }) end)
         end
      end)

      it("refuses incomplete or wrong cfg", function()
         for _, case in ipairs({
               { "azure: connection string without AccountKey or"
                    .. " SharedAccessSignature",
                 { connectionString = "AccountName=" .. ACCOUNT } },
               { "azure: a service principal needs tenantId, clientId and"
                    .. " clientSecret",
                 { tenantId = "tid", clientId = "cid",
                   accountName = ACCOUNT } },
               { "azure: cfg needs connectionString, accountKey, sasToken"
                    .. " or a service principal",
                 { accountName = ACCOUNT } },
               { "azure: cfg needs accountName", { accountKey = KEY } },
               { "azure: cfg.accountName must be a non-empty string",
                 { accountName = 5, accountKey = KEY } },
               { "azure: cfg.sasToken must be a non-empty string",
                 { accountName = ACCOUNT, sasToken = "" } },
               { "azure: cfg must be a table", "AccountName=x" } }) do
            assert.has_error(function() new(case[2]) end, case[1])
         end
      end)
   end)

end)

----------------------------------------------------------------------
-- the fake Azure

local CONTAINER = "lcloud-test"
local TENANT, CLIENT, SECRET = "tenant-1", "client-1", "secret-1"

-- a fake service with the account ACCOUNT and the container CONTAINER
local function newService(extra)
   local cfg = { account = ACCOUNT, key = KEY, containers = { CONTAINER },
                 tenantId = TENANT, clientId = CLIENT,
                 clientSecret = SECRET }
   for k, v in pairs(extra or {}) do cfg[k] = v end
   return fakeAzure.new(cfg)
end

-- a backend whose core.http is the fake service
local function backendOf(service, cfg)
   return withHttp(service.http, function()
         return (require(MODULE).new(cfg, {}))
   end)
end

local SP = { tenantId = TENANT, clientId = CLIENT, clientSecret = SECRET,
             accountName = ACCOUNT }

-- path style over http, as with emulators
local SAS_CS = "BlobEndpoint=http://127.0.0.1:10000/" .. ACCOUNT
   .. ";SharedAccessSignature="
   .. fakeAzure.containerSas(ACCOUNT, KEY, CONTAINER, "racwdl", 86400)

describe("azure backend against the fake Azure", function()
   -- presigned URLs are fetched through the fake; the SAS token is one
   -- of the container, so another container fails as Auth (403)
   for _, run in ipairs({
         { "with Shared Key", { connectionString = CS } },
         { "with a SAS token, path style", { connectionString = SAS_CS },
           nil, "Auth" },
         { "with a service principal", SP },
         { "with Shared Key and a hierarchical namespace",
           { connectionString = CS }, { hns = true } },
   }) do
      local service = newService(run[3])
      require("spec.contract")({
         name = "azure " .. run[1] .. " against the fake",
         provider = "azure",
         bucket = CONTAINER,
         fetch = service.http,
         missingBucket = run[4],
         new = function() return backendOf(service, run[2]) end,
      })
   end

   describe("beyond the contract", function()
      local service, b, prefix

      before_each(function()
         service = newService()
         b = backendOf(service, { connectionString = CS })
         prefix = "lcloud_azure/" .. crypto.hex(crypto.random(6)) .. "/"
      end)

      it("repeats a GET after 500 through core.http", function()
         -- the clients of the fake are real ones (spec/support/fakeclient)
         assert(b:put(CONTAINER, prefix .. "r.txt", "again", {}))
         local before = #service.requests
         service:inject(function()
               return service:error(500, "InternalError", "oops")
         end)
         assert.are.equal("again", b:get(CONTAINER, prefix .. "r.txt"))
         assert.are.equal(before + 2, #service.requests)
      end)

      it("reports a wrong key as Auth", function()
         local bad = backendOf(service, {
               connectionString = CS:gsub(
                  "AccountKey=[^;]+",
                  "AccountKey=" .. crypto.base64(("x"):rep(64))) })
         local r, msg, info = bad:head(CONTAINER, prefix .. "x")
         assertFailure("Auth", r, msg, info)
         assert.are.equal(403, info.status)
         assert.are.equal("AuthenticationFailed", info.code)
      end)

      it("cannot write through a presigned GET URL", function()
         -- reading through it is part of the contract
         assert(b:put(CONTAINER, prefix .. "p.txt", "presigned", {}))
         local url = assert(b:presign(CONTAINER, prefix .. "p.txt",
                                      { expires = 600 }))
         local status, h = service.http.request({
               method = "PUT", url = url, body = "changed",
               headers = { ["x-ms-blob-type"] = "BlockBlob" } })
         assert.are.equal(403, status)
         assert.are.equal("AuthorizationPermissionMismatch",
                          h["x-ms-error-code"])
         assert.are.equal("presigned", b:get(CONTAINER, prefix .. "p.txt"))
      end)

      it("refuses an expired presigned URL", function()
         assert(b:put(CONTAINER, prefix .. "old.txt", "x", {}))
         local url = assert(b:presign(CONTAINER, prefix .. "old.txt",
                                      { expires = 60 }))
         service.skew = 120
         local status, h = service.http.request({ url = url })
         assert.are.equal(403, status)
         assert.are.equal("AuthenticationFailed", h["x-ms-error-code"])
      end)

      it("refuses a presigned URL for another blob", function()
         assert(b:put(CONTAINER, prefix .. "b.txt", "other", {}))
         local url = assert(b:presign(CONTAINER, prefix .. "a.txt",
                                      { expires = 600 }))
         local status = service.http.request({
               url = url:gsub("/a%.txt%?", "/b.txt?") })
         assert.are.equal(403, status)
      end)

      it("keeps names with spaces and non-ASCII characters", function()
         local key = prefix .. "dir/a b+\xC3\xA4%.txt"
         assert(b:put(CONTAINER, key, "name", {}))
         assert.are.equal("name", b:get(CONTAINER, key))
         local r = assert(b:list(CONTAINER, prefix .. "dir/", {}))
         assert.are.equal(key, r.items[1].key)
         assert.is_true(b:copy(CONTAINER, key, CONTAINER, key .. "2"))
         assert.are.equal("name", b:get(CONTAINER, key .. "2"))
      end)

      it("keeps no uncommitted blocks after an abort", function()
         local key = prefix .. "abort.bin"
         local h = assert(b:mpCreate(CONTAINER, key, {}))
         assert.is_true(b:mpPart(h, 1, stream.stringSource("block")))
         assert.are.equal(1, service:uncommitted(CONTAINER, key))
         assert.is_true(b:mpAbort(h))
         assert.are.equal(0, service:uncommitted(CONTAINER, key))
         assertFailure("NotFound", b:head(CONTAINER, key))
         -- an upload without any part
         h = assert(b:mpCreate(CONTAINER, key, {}))
         assert.is_true(b:mpAbort(h))
         assertFailure("NotFound", b:head(CONTAINER, key))
      end)

      it("leaves a blob alone that another writer puts during an abort",
         function()
            local key = prefix .. "race.bin"
            local h = assert(b:mpCreate(CONTAINER, key, {}))
            assert.is_true(b:mpPart(h, 1, stream.stringSource("block")))
            -- the HEAD of the abort finds no blob
            service:inject(function(_, r)
                  assert.are.equal("HEAD", r.method)
                  return service:route(r)
            end)
            -- right before the commit of the empty block list, another
            -- writer puts the blob; If-None-Match: * must keep it
            service:inject(function(_, r)
                  assert.are.equal("blocklist", r.query.comp)
                  assert(b:put(CONTAINER, key, "foreign", {}))
                  return service:route(r)
            end)
            assert.is_true(b:mpAbort(h))
            assert.are.equal("foreign", b:get(CONTAINER, key))
      end)

      it("keeps the blocks for an abort when the commit fails",
         function()
            local key = prefix .. "fail.bin"
            local h = assert(b:mpCreate(CONTAINER, key, {}))
            assert.is_true(b:mpPart(h, 1, stream.stringSource("block")))
            service:inject(function(_, r)
                  assert.are.equal("blocklist", r.query.comp)
                  return service:error(400, "InvalidBlockList",
                                       "The specified block list is"
                                          .. " invalid.")
            end)
            local r, msg, info = b:mpComplete(h)
            assertFailure("Invalid", r, msg, info)
            assert.are.equal("InvalidBlockList", info.code)
            assert.are.equal(1, service:uncommitted(CONTAINER, key))
            assert.is_true(b:mpAbort(h))
            assert.are.equal(0, service:uncommitted(CONTAINER, key))
            assertFailure("NotFound", b:head(CONTAINER, key))
      end)

      it("refuses a presigned https URL over http", function()
         assert(b:put(CONTAINER, prefix .. "s.txt", "secure", {}))
         local url = assert(b:presign(CONTAINER, prefix .. "s.txt",
                                      { expires = 600 }))
         assert.truthy(url:find("spr=https", 1, true), url)
         local status, h = service.http.request({
               url = (url:gsub("^https:", "http:")) })
         assert.are.equal(403, status)
         assert.are.equal("AuthorizationProtocolMismatch",
                          h["x-ms-error-code"])
      end)

      it("renews a token of the service shortly before it expires",
         function()
            -- shorter than the margin of the backend
            service = newService({ tokenLifetime = 60 })
            local sp = backendOf(service, SP)
            assert(sp:put(CONTAINER, prefix .. "t.txt", "token", {}))
            assert.are.equal("token", sp:get(CONTAINER, prefix .. "t.txt"))
            assert.are.equal(2, service.tokenRequests)
      end)

      it("reports a token the service no longer takes as Auth", function()
         local sp = backendOf(service, SP)
         assert(sp:put(CONTAINER, prefix .. "t.txt", "token", {}))
         -- the token expires at the service before the backend expects
         for token in pairs(service.tokens) do service.tokens[token] = 0 end
         local r, msg, info = sp:get(CONTAINER, prefix .. "t.txt")
         assertFailure("Auth", r, msg, info)
         assert.are.equal(401, info.status)
         assert.are.equal("InvalidAuthenticationInfo", info.code)
         assert.are.equal(1, service.tokenRequests)
      end)

      it("resumes a download of fs with x-ms-range and If-Match",
         function()
            local data = "0123456789"
            assert(b:put(CONTAINER, prefix .. "v.txt", data, {}))
            local fs = require("lcloud").new()
            fs.backends.azure = b
            service:cut(4)
            local before = #service.requests
            assert.are.equal(data, fs:read("az://" .. CONTAINER .. "/"
                                              .. prefix .. "v.txt"))
            assert.are.equal(before + 2, #service.requests)
            local h = service.requests[before + 2].headers
            assert.are.equal("bytes=4-", h["x-ms-range"])
            local etag = service.containers[CONTAINER]
               .blobs[prefix .. "v.txt"].etag
            assert.are.equal(etag, h["if-match"])
            local r, _, info = b:get(CONTAINER, prefix .. "v.txt",
                                     { ifVersion = "0x8DE0" })
            assert.is_nil(r)
            assert.are.equal("Conflict", info.kind)
            assert.are.equal(412, info.status)
            assert.are.equal("ConditionNotMet", info.code)
      end)

      it("refuses the whole blob for a range before any byte", function()
         assert(b:put(CONTAINER, prefix .. "w.txt", "0123456789", {}))
         -- for bytes=0- the whole blob is what was asked for
         service:inject(function()
               return 200, { etag = '"0x1"', ["content-length"] = "10" },
                  "0123456789"
         end)
         assert.are.equal("0123456789", b:get(CONTAINER, prefix .. "w.txt",
                                              { range = { 0 } }))
         -- for a part of it, not
         service:inject(function()
               return 200, { etag = '"0x1"', ["content-length"] = "10" },
                  "0123456789"
         end)
         local part, _, pinfo = b:get(CONTAINER, prefix .. "w.txt",
                                      { range = { 0, 4 } })
         assert.is_nil(part)
         assert.are.equal("BadResponse", pinfo.code)
         service:inject(function()
               return 200, { etag = '"0x1"', ["content-length"] = "10" },
                  "0123456789"
         end)
         local sink, result = stream.collector()
         local r, msg, info = b:get(CONTAINER, prefix .. "w.txt",
                                    { sink = sink, range = { 3 } })
         assert.is_nil(r)
         assert.are.equal("azure: asked for bytes from 3, got status 200",
                          msg)
         assert.are.equal("BadResponse", info.code)
         assert.is_false(info.retryable)
         assert.are.equal("", result())
      end)

      it("sends the token request through the proxy as well", function()
         local proxy = "http://proxy.example:3128"
         local sp = withHttp(service.http, function()
               return (require(MODULE).new(SP, { proxy = proxy }))
         end)
         assert(sp:put(CONTAINER, prefix .. "p.txt", "via proxy", {}))
         assert.are.equal("via proxy", sp:get(CONTAINER, prefix .. "p.txt"))
         assert.is_true(sp:delete(CONTAINER, prefix .. "p.txt"))
         -- a request without the client of the backend has no proxy
         local tokens, blobs = 0, 0
         for _, r in ipairs(service.requests) do
            assert.are.equal(proxy, r.opts.proxy, r.url)
            if r.isToken then tokens = tokens + 1 else blobs = blobs + 1 end
         end
         assert.are.equal(1, tokens)
         assert.are.equal(3, blobs)
      end)

      it("hands the proxy of lcloud.new to the principal", function()
         local proxy = "http://proxy.example:3128"
         local uri = "az://" .. CONTAINER .. "/" .. prefix .. "fs.txt"
         withHttp(service.http, function()
               local fs = require("lcloud").new({ proxy = proxy })
               assert(fs:auth("azure", util.copy(SP)))
               assert(fs:write(uri, "by principal"))
               assert.are.equal("by principal", fs:read(uri))
         end)
         assert.are.equal(1, service.tokenRequests)
         for _, r in ipairs(service.requests) do
            assert.are.equal(proxy, r.opts.proxy, r.url)
         end
      end)

      it("keeps type and metadata of a multipart upload", function()
         local key = prefix .. "mp.bin"
         local h = assert(b:mpCreate(CONTAINER, key, {
                                        contentType = "application/x-test",
                                        metadata = { purpose = "mp" } }))
         -- more than 9 blocks: the block ids keep their length
         local parts = {}
         for n = 1, 12 do
            parts[n] = string.rep(string.char(64 + n), n)
            assert.is_true(b:mpPart(h, n, stream.stringSource(parts[n])))
         end
         assert(b:mpComplete(h))
         assert.are.equal(table.concat(parts), b:get(CONTAINER, key))
         local st = assert(b:head(CONTAINER, key))
         assert.are.equal("application/x-test", st.contentType)
         assert.are.equal("mp", st.metadata.purpose)
      end)
   end)

   describe("with a hierarchical namespace", function()
      local service, b

      before_each(function()
         service = newService({ hns = true })
         b = backendOf(service, { connectionString = CS })
      end)

      it("deletes a tree with its folders", function()
         for _, n in ipairs({ "t/a/b.txt", "t/a/c/d.txt", "t/e.txt" }) do
            assert(b:put(CONTAINER, n, "x", {}))
         end
         assert(b:put(CONTAINER, "u/f.txt", "x", {}))
         assert.is_true(b:deleteTree(CONTAINER, "t/"))
         local left = {}
         for name in pairs(service.containers[CONTAINER].blobs) do
            left[#left + 1] = name
         end
         table.sort(left)
         assert.are.same({ "u", "u/f.txt" }, left)
      end)
   end)
end)

----------------------------------------------------------------------
-- Azure

local live = util.var("LCLOUD_TEST_LIVE") == "1"
local liveContainer = util.var("AZURE_TEST_CONTAINER")
local liveCs = util.var("AZURE_STORAGE_CONNECTION_STRING")
local liveSp = {
   tenantId = util.var("AZURE_TENANT_ID"),
   clientId = util.var("AZURE_CLIENT_ID"),
   clientSecret = util.var("AZURE_CLIENT_SECRET"),
   accountName = util.var("AZURE_STORAGE_ACCOUNT"),
}

if live and liveContainer and liveCs then
   require("spec.contract")({
      name = "azure with Shared Key, container " .. liveContainer,
      provider = "azure",
      bucket = liveContainer,
      new = function()
         return require(MODULE).new({ connectionString = liveCs }, {})
      end,
   })
else
   describe("azure with Shared Key against Azure", function()
      pending("set LCLOUD_TEST_LIVE=1, AZURE_TEST_CONTAINER and"
                 .. " AZURE_STORAGE_CONNECTION_STRING")
   end)
end

if live and liveContainer and liveSp.tenantId and liveSp.clientId
   and liveSp.clientSecret and liveSp.accountName then
   require("spec.contract")({
      name = "azure with a service principal, container " .. liveContainer,
      provider = "azure",
      bucket = liveContainer,
      new = function() return require(MODULE).new(liveSp, {}) end,
   })
else
   describe("azure with a service principal against Azure", function()
      pending("set LCLOUD_TEST_LIVE=1, AZURE_TEST_CONTAINER,"
                 .. " AZURE_TENANT_ID, AZURE_CLIENT_ID,"
                 .. " AZURE_CLIENT_SECRET and AZURE_STORAGE_ACCOUNT")
   end)
end
