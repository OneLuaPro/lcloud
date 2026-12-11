-- tests/live/gcs.lua
-- Live test of the GCS backend and the API against a real bucket in
-- Google Cloud Storage (XML API with an HMAC key).
--
--   lua tests/live/gcs.lua [--scenario <name>]... [--size-mb <n>] [--keep]
--
-- All scenarios except large run in their order, or only those given
-- with --scenario (repeatable). A scenario whose optional variables are
-- missing prints one line [SKIP] with the reason. The backend contract
-- (busted with LCLOUD_TEST_LIVE=1) covers the common functions; this
-- script checks only what the contract does not.
--
-- Variables (luasql has no GCS; the names follow those for AWS):
--   GCS_HMAC_ACCESS_ID, GCS_HMAC_SECRET   the HMAC key (required)
--   GCS_TEST_URL      gs://<bucket>/<object>: the bucket takes the test
--                     objects, the object is only read (required)
--   LCLOUD_TEST_PROXY a proxy for the scenario proxy, e.g.
--                     http://proxy.example:8080
--
-- Scenarios and what they move:
--   existing   reads the object of GCS_TEST_URL: its attributes, the
--              first KiB and the first bytes through a presigned URL
--   names      a key with space, umlaut, +, %, (, &, =: put, get, list
--   gcs        where GCS differs from S3: delete of a missing object
--              (GCS answers 404), metadata back as x-goog-meta-*, the
--              request id from x-guploader-uploadid, default type
--   errors     wrong secret, unknown access id, the code of NotFound
--              (a few requests, no data)
--   presign    DELETE through a GET URL refused, an expired URL
--              (waits 3 s)
--   api        lcloud.new and fs:* with the key of the environment:
--              write, read, ls, upload, download, copy, glob, rm and
--              CloudPath (small objects)
--   s3compat   the plain S3 backend with endpoint storage.googleapis.com
--              and region auto: put, get, delete
--   multipart  one object of 5 MiB + 1000 bytes in two parts: the
--              etag formula, a repeated completion
--   tree       deleteTree of six small objects below a prefix; one
--              object beside it stays
--   proxy      put, get and delete through LCLOUD_TEST_PROXY
--   large      only when named: a file of --size-mb MiB (default 100)
--              up with fs:upload (multipart, progress) and down with
--              fs:download, compared by SHA-256
--
-- Without --scenario, the run moves about 5 MiB up and a few KiB down,
-- with about 35 write operations (class A, listings included) and 25
-- reads (class B), well within the Always Free tier (5,000 and 50,000
-- a month). GCS keeps the parts of an unfinished multipart upload
-- without a time limit and bills them, so the end of the run also
-- checks that no upload is left open below the prefix of the run. All
-- objects go below lcloud_live/<random>/ in the bucket and are removed
-- at the end, unless --keep is given; the last lines check that none
-- is left. Temporary files are made by lcloud (util.tmpFile) and
-- removed at the end.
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

local s3 = require("lcloud.backend.s3")
local util = require("lcloud.core.util")
local xml = require("lcloud.core.xml")
local var = util.var

-- the bucket and the object to read
local bucket, existingKey
local testUrl = var("GCS_TEST_URL")
if testUrl then
   bucket, existingKey = testUrl:match("^gs://([^/]+)/?(.*)$")
   if existingKey == "" then existingKey = nil end
end

-- the number of unfinished multipart uploads below the prefix, through
-- the internal call of the backend (ListMultipartUploads); they are
-- aborted. GCS bills their parts until then.
local function openUploads(ctx)
   local b = ctx.b
   local status, h, body = b:call({ method = "GET", bucket = ctx.bucket,
                                    query = { uploads = true,
                                              prefix = ctx.prefix },
                                    idempotent = true })
   if not status then return ctx.live:describe(h, body) end
   local doc = xml.parse(body or "")
   local res = doc and xml.find(doc, "ListMultipartUploadsResult")
   if not res then return "no ListMultipartUploadsResult" end
   local uploads = xml.all(res, "Upload")
   for _, u in ipairs(uploads) do
      b:mpAbort({ bucket = ctx.bucket, key = xml.text(u, "Key"),
                  id = xml.text(u, "UploadId"), etags = {} })
   end
   return #uploads
end

require("tests.live.s3like")({
   prog = "gcs.lua",
   title = "Live test of lcloud against Google Cloud Storage.",
   banner = "GCS live test",
   provider = "gcs",
   secrets = { "GCS_HMAC_ACCESS_ID", "GCS_HMAC_SECRET" },
   module = require("lcloud.backend.gcs"),
   scheme = "gs",
   urlVar = "GCS_TEST_URL",
   bucket = bucket,
   existingKey = existingKey,
   wrongSecret = "lcloud-wrong-secret-0123456789abcd",
   unknownKeyId = "GOOG1ELCLOUDUNKNOWN0000000000"
      .. "000000000000000000000000000",

   cfg = function()
      return {
         keyId = var("GCS_HMAC_ACCESS_ID"),
         secret = var("GCS_HMAC_SECRET"),
      }
   end,

   missing = function()
      local lines = {}
      if not (var("GCS_HMAC_ACCESS_ID") and var("GCS_HMAC_SECRET")) then
         lines[#lines + 1] = "set GCS_HMAC_ACCESS_ID and GCS_HMAC_SECRET"
            .. " to the HMAC key"
      end
      if not bucket then
         lines[#lines + 1] = "set GCS_TEST_URL (gs://<bucket>/<object>) to"
            .. " the test bucket"
      end
      return lines
   end,

   -- GCS refuses an expired URL with 400 ExpiredToken, AWS with 403
   expired = function(live, status, _, body)
      local code = xml.errorOf(body)
      live:check("an expired URL is refused (400 ExpiredToken)",
                 status == 400 and code == "ExpiredToken",
                 tostring(status) .. " " .. tostring(code))
   end,

   extra = {
      {
         after = "names", name = "gcs",
         help = "where GCS differs from S3: 404 delete, metadata, ids",
         fn = function(ctx)
            local live, b, k = ctx.live, ctx.b, ctx.k
            local r, msg, inf = b:delete(ctx.bucket, k("never-there.txt"))
            live:check("delete of a missing object is true (GCS answers"
                          .. " 404)", r == true, live:describe(msg, inf))
            live:checkOk("put with metadata",
                         b:put(ctx.bucket, k("g.txt"), "g", {
                                  metadata = { ["mixed-case"] = "v",
                                               plain = "w" } }))
            local st = live:checkOk("head", b:head(ctx.bucket, k("g.txt")))
            live:check("metadata back from x-goog-meta-*, names in lower"
                          .. " case", st and st.metadata
                          and st.metadata["mixed-case"] == "v"
                          and st.metadata.plain == "w")
            if st then
               live:info("content type without a given type: "
                            .. tostring(st.contentType))
            end
            r, msg, inf = b:get(ctx.bucket, k("missing.txt"))
            live:check("NotFound has the request id of"
                          .. " x-guploader-uploadid",
                       r == nil and inf and inf.kind == "NotFound"
                          and type(inf.requestId) == "string"
                          and #inf.requestId > 0, live:describe(msg, inf))
            r, msg, inf = b:head(ctx.bucket, k("missing.txt"))
            live:check("NotFound of HEAD (no body) has status 404",
                       r == nil and inf and inf.status == 404
                          and inf.kind == "NotFound",
                       live:describe(msg, inf))
            local page = live:checkOk("list with encoding-type url and"
                                         .. " generations",
                                      b:list(ctx.bucket, k("g.txt"), {}))
            live:check("listing gives the object with size and etag", page
                          and page.items[1]
                          and page.items[1].key == k("g.txt")
                          and page.items[1].size == 1 and st
                          and page.items[1].etag == st.etag)
         end,
      },
      {
         after = "api", name = "s3compat",
         help = "the S3 backend against storage.googleapis.com",
         fn = function(ctx)
            local live, k = ctx.live, ctx.k
            local sb = s3.new({ keyId = var("GCS_HMAC_ACCESS_ID"),
                                secret = var("GCS_HMAC_SECRET"),
                                region = "auto",
                                endpoint = "https://storage.googleapis.com" },
                              {})
            live:checkOk("s3 backend: put",
                         sb:put(ctx.bucket, k("s3.txt"), "s3 style", {}))
            live:check("s3 backend: get",
                       sb:get(ctx.bucket, k("s3.txt")) == "s3 style")
            live:check("s3 backend: delete",
                       sb:delete(ctx.bucket, k("s3.txt")) == true)
            local _, msg, inf = sb:get(ctx.bucket, k("s3.txt"))
            live:check("s3 backend: NotFound with provider s3", inf
                          and inf.kind == "NotFound"
                          and inf.provider == "s3",
                       live:describe(msg, inf))
         end,
      },
   },

   cleanup = function(ctx)
      local open = openUploads(ctx)
      ctx.live:check("no multipart upload left open below " .. ctx.prefix,
                     open == 0, open)
   end,
})
