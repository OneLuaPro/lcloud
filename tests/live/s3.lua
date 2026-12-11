-- tests/live/s3.lua
-- Live test of the S3 backend and the API against a real AWS bucket.
--
--   lua tests/live/s3.lua [--scenario <name>]... [--size-mb <n>] [--keep]
--
-- All scenarios except large run in their order, or only those given
-- with --scenario (repeatable). A scenario whose optional variables are
-- missing prints one line [SKIP] with the reason. The backend contract
-- (busted with LCLOUD_TEST_LIVE=1) covers the common functions; this
-- script checks only what the contract does not.
--
-- Variables, the same as for checks/duckdb_extensions.lua of luasql:
--   AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY   the key (required)
--   AWS_SESSION_TOKEN                          for temporary credentials
--   AWS_REGION                                 the region of the bucket
--   AWS_TEST_S3_URL     s3://<bucket>/<object>: the bucket takes the
--                       test objects, the object is only read
--   AWS_TEST_S3_BUCKET  the bucket, when AWS_TEST_S3_URL is not set
--                       (one of the two is required)
--   AWS_ENDPOINT_URL    an S3-compatible service instead of AWS
--   LCLOUD_TEST_PROXY   a proxy for the scenario proxy, e.g.
--                       http://proxy.example:8080
--
-- Scenarios and what they move:
--   existing   reads the object of AWS_TEST_S3_URL: its attributes, the
--              first KiB and the first bytes through a presigned URL
--   names      keys with space, umlaut, +, %, (, &, =, <>: put with
--              metadata, head, get, list, copy, presigned GET, fs:read,
--              fs:ls, fs:glob, delete
--   errors     wrong secret, unknown key id, wrong region, the code of
--              NotFound (a few requests, no data)
--   presign    DELETE through a GET URL refused, an expired URL
--              (waits 3 s)
--   api        lcloud.new and fs:* with the credentials of the
--              environment: write, read, ls, upload, download, copy,
--              glob, rm and CloudPath; a file of 9 MiB up in two parts
--              and down again, compared by SHA-256
--   multipart  one object of 5 MiB + 1000 bytes in two parts: the
--              etag formula, a repeated completion
--   abort      mpAbort of an upload with one part of 1000 bytes; the
--              upload is no longer open
--   tree       deleteTree of six small objects below a prefix; one
--              object beside it stays
--   proxy      put, get and delete through LCLOUD_TEST_PROXY
--   large      only when named: a file of --size-mb MiB (default 100)
--              up with fs:upload (multipart, progress) and down with
--              fs:download, compared by SHA-256
--
-- Without --scenario, the run moves about 14 MiB up and 9 MiB down.
-- AWS bills the parts of an unfinished multipart upload, so the end of
-- the run checks that no upload is left open below the prefix of the
-- run (also with --keep) and aborts what it finds. All objects go
-- below lcloud_live/<random>/ in the bucket and are removed at the
-- end, unless --keep is given; the last lines check that none is
-- left. Temporary files are made by lcloud
-- (util.tmpFile) and removed at the end.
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

local util = require("lcloud.core.util")
local var = util.var

-- the bucket and the object to read
local bucket, existingKey
local testUrl = var("AWS_TEST_S3_URL")
if testUrl then
   bucket, existingKey = testUrl:match("^s3://([^/]+)/?(.*)$")
   if existingKey == "" then existingKey = nil end
end
bucket = var("AWS_TEST_S3_BUCKET") or bucket

require("tests.live.s3like")({
   prog = "s3.lua",
   title = "Live test of lcloud against AWS S3.",
   banner = "S3 live test",
   provider = "s3",
   secrets = { "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY",
               "AWS_SESSION_TOKEN" },
   module = require("lcloud.backend.s3"),
   scheme = "s3",
   urlVar = "AWS_TEST_S3_URL",
   bucket = bucket,
   existingKey = existingKey,
   wrongSecret = "lcloud-wrong-secret-0123456789",
   unknownKeyId = "AKIALCLOUDUNKNOWN000",

   cfg = function()
      return {
         keyId = var("AWS_ACCESS_KEY_ID"),
         secret = var("AWS_SECRET_ACCESS_KEY"),
         sessionToken = var("AWS_SESSION_TOKEN"),
         region = var("AWS_REGION") or var("AWS_DEFAULT_REGION"),
         endpoint = var("AWS_ENDPOINT_URL"),
      }
   end,

   missing = function()
      local lines = {}
      if not (var("AWS_ACCESS_KEY_ID") and var("AWS_SECRET_ACCESS_KEY")) then
         lines[#lines + 1] = "set AWS_ACCESS_KEY_ID and"
            .. " AWS_SECRET_ACCESS_KEY to the key"
      end
      if not bucket then
         lines[#lines + 1] = "set AWS_TEST_S3_URL (s3://<bucket>/<object>)"
            .. " or AWS_TEST_S3_BUCKET to the test bucket"
      end
      return lines
   end,

   -- AWS refuses an expired URL with 403
   expired = function(live, status)
      live:check("an expired URL is refused", status == 403,
                 tostring(status))
   end,

   errors = function(ctx)
      local live = ctx.live
      local region = (var("AWS_REGION") or "us-east-1") == "us-west-2"
         and "eu-west-1" or "us-west-2"
      if var("AWS_ENDPOINT_URL") then
         live:skip("wrong region: not with AWS_ENDPOINT_URL")
         return
      end
      local r, msg, inf = ctx.backend({ region = region })
         :get(ctx.bucket, ctx.k("none"))
      live:check("wrong region " .. region .. ": a failure with info",
                 r == nil and type(inf) == "table" and inf.provider == "s3",
                 live:describe(msg, inf))
      live:info("wrong region gives: " .. live:describe(msg, inf))
   end,
})
