--- Backend for Google Cloud Storage.
--
-- A thin layer over `lcloud.backend.s3`: Cloud Storage speaks the S3
-- API through its XML API at `https://storage.googleapis.com` and
-- takes HMAC keys with Signature Version 4 (`AWS4-HMAC-SHA256`,
-- region `"auto"`). This module only sets up that configuration and
-- the few things in which Cloud Storage answers differently:
--
-- * `info.provider` is `"gcs"`, also for transport failures.
-- * Its own error codes (e.g. `InvalidSecurity`, `RateLimitExceeded`,
--   `RetentionPolicyNotMet`) map to a `kind`, the rest as for S3.
-- * Metadata comes back as `x-goog-meta-*` (or `x-amz-meta-*`).
-- * The request id is in `x-guploader-uploadid`.
-- * Deleting a missing object answers 404 `NoSuchKey`; `delete`
--   returns `true` for it, as the S3 backend does anyway.
-- * Path-style URLs are the default (`urlStyle = "path"`).
--
-- A presigned URL lives at most 7 days, as with S3. Cloud Storage
-- answers an expired one with 400 `ExpiredToken` (S3 with 403).
--
-- Methods, results and `limits` are those of the S3 backend; the
-- limits of S3 are kept on purpose although Cloud Storage takes larger
-- single uploads.
--
-- Internal module.
-- @module lcloud.backend.gcs

local errors = require("lcloud.core.errors")
local util = require("lcloud.core.util")
local s3 = require("lcloud.backend.s3")

local M = {}

--- The XML API endpoint of Cloud Storage.
M.endpoint = "https://storage.googleapis.com"

--- The region in the signature; Cloud Storage expects `"auto"`.
M.region = "auto"

--- Limits in bytes, the same as for S3.
-- @table limits
M.limits = util.copy(s3.limits)

-- error codes of Cloud Storage beyond those of S3
local extraKinds = {
   InvalidSecurity = "Auth",
   InvalidAuthentication = "Auth",
   AuthenticationRequired = "Auth",
   RateLimitExceeded = "Throttled",
   ObjectUnderActiveHold = "Conflict",
   RetentionPolicyNotMet = "Conflict",
   BucketNameUnavailable = "Conflict",
   UserProjectAccountProblem = "AccessDenied",
   InvalidObjectName = "Invalid",
   InvalidBucketName = "Invalid",
   KeyTooLong = "Invalid",
   BadDigest = "Invalid",
   InvalidDigest = "Invalid",
   CrcMismatch = "Invalid",
   MalformedHeaderValue = "Invalid",
}

local kindOfCode = util.copy(s3.kindOfCode)
for code, kind in pairs(extraKinds) do kindOfCode[code] = kind end

--- What sets Cloud Storage apart from AWS S3; see `s3.flavor`.
-- @table flavor
M.flavor = {
   provider = "gcs",
   kindOfCode = kindOfCode,
   metaPrefixes = { "x-goog-meta-", "x-amz-meta-" },
   requestIdHeaders = { "x-guploader-uploadid", "x-amz-request-id" },
   -- the XML API has no DeleteObjects
   bulkDelete = false,
   multipartEtag = true,
}

local fields = { keyId = true, secret = true, endpoint = true,
                 urlStyle = true }

--- Make a Cloud Storage backend.
--
-- Fields of `cfg`: `keyId` and `secret` of an HMAC key (required),
-- `endpoint` (default `https://storage.googleapis.com`, e.g. for an
-- emulator), `urlStyle` (`"path"`, the default, or `"vhost"`).
--
-- Other fields raise an error. Without `cfg` the backend reads
-- `GCS_HMAC_ACCESS_ID` and `GCS_HMAC_SECRET`; when they are unset,
-- `new` fails with kind `Auth` and code `NoCredentials`.
-- @tab[opt] cfg credentials and settings
-- @tab[opt] opts `proxy`, `caInfo`, `timeout` and `retries` for `http.new`
-- @treturn ?tab the backend object
-- @treturn ?string message, when the environment has no credentials
-- @treturn ?tab info
function M.new(cfg, opts)
   if cfg ~= nil and type(cfg) ~= "table" then
      error("gcs: cfg must be a table", 2)
   end
   if cfg == nil then
      cfg = { keyId = util.var("GCS_HMAC_ACCESS_ID"),
              secret = util.var("GCS_HMAC_SECRET") }
      if not cfg.keyId or not cfg.secret then
         return errors.fail("gcs: GCS_HMAC_ACCESS_ID and "
                               .. "GCS_HMAC_SECRET are not set",
                            { provider = "gcs", kind = "Auth",
                              code = "NoCredentials" })
      end
   end
   for k in pairs(cfg) do
      if not fields[k] then
         error("gcs: unknown field cfg." .. tostring(k), 2)
      end
   end
   if cfg.keyId == nil or cfg.secret == nil then
      error("gcs: cfg.keyId and cfg.secret are required", 2)
   end
   -- s3.new raises a misuse for its caller; through pcall such an
   -- error carries no position, so it is raised again for ours; any
   -- other error stays as it is
   local s3cfg = { keyId = cfg.keyId, secret = cfg.secret,
                   region = M.region,
                   endpoint = cfg.endpoint or M.endpoint,
                   urlStyle = cfg.urlStyle or "path" }
   local ok, b, msg, info = pcall(s3.new, s3cfg, opts, M.flavor)
   if not ok then
      if type(b) == "string" and not b:find("^.-:%d+: ") then
         error(b, 2)
      end
      error(b, 0)
   end
   if not b then return nil, msg, info end
   b.limits = util.copy(M.limits)
   return b
end

return M
