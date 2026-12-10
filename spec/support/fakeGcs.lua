--- A fake Google Cloud Storage (XML API with an HMAC key) in memory,
-- for the offline tests of the GCS backend.
--
-- It is the fake S3 of `spec.support.fakeS3` (same requests, same
-- check of every SigV4 signature) with the answers changed to what
-- Cloud Storage sends where it differs from AWS:
--
-- * the host is `storage.googleapis.com` (path style) or
--   `<bucket>.storage.googleapis.com`; the credential scope must name
--   the region `auto` (any other region is refused)
-- * no `x-amz-request-id`: each answer carries `x-guploader-uploadid`,
--   plus `x-goog-generation`, `x-goog-metageneration`, `x-goog-hash`,
--   `x-goog-stored-content-length` and `x-goog-storage-class` for an
--   object
-- * custom metadata comes back as `x-goog-meta-*`, even when it was
--   sent as `x-amz-meta-*`
-- * an error document has `Code`, `Message` and maybe `Details`, but
--   no `RequestId`
-- * `DELETE` of a missing object is `404 NoSuchKey` (S3: `204`)
-- * a listing names each object's `Generation` and `MetaGeneration`
--   and uses the namespace `http://doc.s3.amazonaws.com/2006-03-01`
-- * an object without a type is `application/octet-stream`
-- * there is no `DeleteObjects` (`POST ?delete`)
-- * an expired presigned URL is `400 ExpiredToken` (S3: `403`); set
--   `fake.skew` to move the clock of the fake
--
--     local fake = fakeGcs.new{keyId = ..., secret = ...,
--                              buckets = {"bucket"}}
--
-- Everything else (`fake.http`, `requests`, `inject`, `last`,
-- `handle`, `error`) works as in `spec.support.fakeS3`.
--
-- Owned by test-gcs.
-- @module spec.support.fakeGcs

local fakeS3 = require("spec.support.fakeS3")
local crypto = require("lcloud.core.crypto")
local util = require("lcloud.core.util")
local xml = require("lcloud.core.xml")

local M = {}

--- The host of the XML API.
M.HOST = "storage.googleapis.com"

--- The region the credential scope must name.
M.REGION = "auto"

M.UNSIGNED = fakeS3.UNSIGNED
M.splitUrl = fakeS3.splitUrl
M.signature = fakeS3.signature

-- an upload id as GCS sends it in x-guploader-uploadid
local function uploaderId()
   return "ABPtcPp" .. crypto.hex(crypto.random(24))
end

--- Make a fake service.
-- @tab cfg `keyId`, `secret`, `buckets` (list of names), `minPart`
-- @return the fake
function M.new(cfg)
   local f = fakeS3.new({ keyId = cfg.keyId, secret = cfg.secret,
                          region = M.REGION, buckets = cfg.buckets,
                          minPart = cfg.minPart })
   f.endpointHost = M.HOST
   f.generation = 1733400000000000
   -- seconds added to the clock of the fake, to test expiry
   f.skew = 0
   -- the XML API has no DeleteObjects
   f.noBulkDelete = true

   -- an error document of GCS: no request id in body or headers
   function f.error(self, status, code, msg, method)
      local headers = { ["x-guploader-uploadid"] = uploaderId(),
                        ["content-type"] = "application/xml; charset=UTF-8" }
      if method == "HEAD" then return status, headers, "" end
      return status, headers,
         "<?xml version='1.0' encoding='UTF-8'?><Error><Code>" .. code
         .. "</Code><Message>" .. xml.escape(msg or code)
         .. "</Message><Details>" .. xml.escape(self.details or code)
         .. "</Details></Error>"
   end

   -- a 2xx answer with the headers of GCS
   function f.ok(self, status, headers, body)
      headers = headers or {}
      local out = { ["x-guploader-uploadid"] = uploaderId(),
                    date = util.httpDate(self:now()) }
      for k, v in pairs(headers) do
         local name = k:match("^x%-amz%-meta%-(.+)$")
         if name then
            out["x-goog-meta-" .. name] = v
         else
            out[k] = v
         end
      end
      if out["last-modified"] and out["etag"] then
         -- an object: the headers that only GCS sends
         self.generation = self.generation + 1
         out["x-goog-generation"] = tostring(self.generation)
         out["x-goog-metageneration"] = "1"
         out["x-goog-stored-content-encoding"] = "identity"
         out["x-goog-storage-class"] = "STANDARD"
         -- the MD5 of a simple object is its ETag; a composite object
         -- has none (the CRC32C is a fixed stand-in)
         out["x-goog-hash"] = "crc32c=n03x6A=="
         local hex = out["etag"]:match('^"?(%x+)"?$')
         if hex and #hex == 32 then
            local raw = hex:gsub("%x%x", function(x)
                                    return string.char(tonumber(x, 16))
            end)
            out["x-goog-hash"] = out["x-goog-hash"] .. ", md5="
               .. crypto.base64(raw)
         end
         if status == 200 then
            out["x-goog-stored-content-length"] = out["content-length"]
         end
      end
      body = body or ""
      if body:find("<ListBucketResult", 1, true) then
         body = body
            :gsub("<ListBucketResult[^>]*>",
                  "<ListBucketResult xmlns='http://doc.s3.amazonaws.com/"
                     .. "2006-03-01'>")
            :gsub("(<Contents>%s*<Key>.-</Key>)",
                  "%1<Generation>" .. self.generation
                     .. "</Generation><MetaGeneration>1</MetaGeneration>")
      end
      return status, out, body
   end

   -- an expired presigned URL is 400 ExpiredToken at GCS (AWS: 403
   -- AccessDenied)
   local checkPresigned = f.checkPresigned
   function f.checkPresigned(self, req, host, path, query)
      local d = query["X-Amz-Date"] or ""
      local expires = tonumber(query["X-Amz-Expires"])
      if d:match("^%d+T%d+Z$") and expires
         and self:now() > self:timeOf(d) + expires then
         return { 400, "ExpiredToken", "Invalid argument." }
      end
      return checkPresigned(self, req, host, path, query)
   end

   -- DELETE of a missing object is 404 at GCS
   local route = f.route
   function f.route(self, r, req, body)
      local bucket = self.buckets[r.bucket or ""]
      if r.method == "DELETE" and bucket and r.key ~= ""
         and not r.query.uploadId and not bucket.objects[r.key] then
         return self:error(404, "NoSuchKey", "The specified key does not"
                              .. " exist.")
      end
      local status, headers, resp = route(self, r, req, body)
      if r.method == "PUT" and status == 200 and r.key ~= ""
         and bucket and bucket.objects[r.key]
         and bucket.objects[r.key].contentType == "binary/octet-stream"
      then
         bucket.objects[r.key].contentType = "application/octet-stream"
      end
      return status, headers, resp
   end

   return f
end

return M
