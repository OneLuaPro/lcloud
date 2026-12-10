-- Tests of the GCS backend (lcloud.backend.gcs), the S3 backend
-- configured for the XML API of Google Cloud Storage with an HMAC key.
--
-- Offline, always:
--   * the contract of spec/contract.lua against the fake GCS of
--     spec/support/fakeGcs.lua, which checks every signature, once in
--     path style (the default) and once with virtual hosts
--   * what differs from S3: the endpoint and the region "auto", the
--     environment variables, info.provider "gcs" everywhere, the
--     request id from x-guploader-uploadid, metadata as x-goog-meta-*,
--     DELETE of a missing object as 404, the error codes of GCS,
--     error documents without a request id, listings with
--     generations, presigned URLs
--
-- Against GCS, only with LCLOUD_TEST_LIVE=1: the contract against the
-- bucket of GCS_TEST_URL (gs://<bucket>/<object>), with
-- GCS_HMAC_ACCESS_ID and GCS_HMAC_SECRET. It moves about 11 MB up and
-- 5 MB down (about 40 write operations) and removes its objects below
-- lcloud_contract/<random>/.

local fakeGcs = require("spec.support.fakeGcs")
local crypto = require("lcloud.core.crypto")
local errors = require("lcloud.core.errors")
local stream = require("lcloud.core.stream")
local util = require("lcloud.core.util")

local KEY_ID = "GOOG1ELCLOUDTESTACCESSID0123456789"
-- with "/" and "+", which must survive signing and masking
local SECRET = "lcloud/gcs+Secret/0123456789abcdefghijKL"
local BUCKET = "lcloud-test"

if not package.searchpath("lcloud.backend.gcs", package.path) then
   describe("gcs backend", function()
      pending("lua/lcloud/backend/gcs.lua is not there yet")
   end)
   return
end

-- The backend module and an object of it, with `httpModule` in place
-- of lcloud.core.http while gcs.lua and s3.lua load and `new` runs.
local function load(httpModule, cfg, opts)
   local saved = package.loaded["lcloud.core.http"]
   package.loaded["lcloud.core.http"] = httpModule
   package.loaded["lcloud.backend.gcs"] = nil
   package.loaded["lcloud.backend.s3"] = nil
   local ok, gcs = pcall(require, "lcloud.backend.gcs")
   local b, msg, info
   if ok then
      ok, b, msg, info = pcall(gcs.new, cfg, opts or {})
   end
   package.loaded["lcloud.core.http"] = saved
   package.loaded["lcloud.backend.gcs"] = nil
   package.loaded["lcloud.backend.s3"] = nil
   if not ok then error(ok == false and b or gcs, 0) end
   return b, msg, info, gcs
end

local function newFake()
   return fakeGcs.new({ keyId = KEY_ID, secret = SECRET,
                        buckets = { BUCKET, "other-bucket",
                                    "dotted.bucket.example" } })
end

local function gcsCfg(extra)
   local cfg = { keyId = KEY_ID, secret = SECRET }
   for k, v in pairs(extra or {}) do cfg[k] = v end
   return cfg
end

-- check the shape of a failure and return its info
local function failure(kind, r, msg, info)
   assert.is_nil(r)
   assert.is_string(msg)
   assert.is_table(info, "a failure needs an info table")
   assert.are.equal("gcs", info.provider)
   assert.are.equal(kind, info.kind, msg)
   assert.are.equal(errors.kinds[kind], info.retryable)
   if info.requestId ~= nil then assert.is_string(info.requestId) end
   if info.code ~= nil then assert.is_string(info.code) end
   return info, msg
end

-- the environment variables in `env` only, for the time of fn
local function withEnv(env, fn)
   stub(util, "var", function(name) return env[name] end)
   local ok, a, b, c = pcall(fn)
   util.var:revert()
   assert(ok, a)
   return a, b, c
end

----------------------------------------------------------------------

do
   local fake = newFake()
   require("spec.contract")({
      name = "gcs against the fake, path style",
      provider = "gcs",
      bucket = BUCKET,
      fetch = fake.http,
      new = function() return (load(fake.http, gcsCfg())) end,
   })
end

do
   local fake = newFake()
   require("spec.contract")({
      name = "gcs against the fake, virtual-hosted",
      provider = "gcs",
      bucket = BUCKET,
      fetch = fake.http,
      new = function()
         return (load(fake.http, gcsCfg({ urlStyle = "vhost" })))
      end,
   })
end

----------------------------------------------------------------------

describe("gcs specifics", function()
   local fake, b

   before_each(function()
      fake = newFake()
      b = load(fake.http, gcsCfg())
   end)

   describe("new", function()
      it("sends every request through a client of provider gcs",
         function()
            local f = newFake()
            local gb = load(f.http, gcsCfg(), { proxy = "http://proxy:3128",
                                                timeout = 7, retries = 1 })
            assert(gb:put(BUCKET, "c.txt", "x", {}))
            local o = f:last().opts
            assert.are.equal("gcs", o.provider)
            assert.are.equal("http://proxy:3128", o.proxy)
            assert.are.equal(7, o.timeout)
            assert.are.equal(1, o.retries)
      end)

      it("has the limits of S3", function()
         assert.are.same({ minPart = 5 * 1024 ^ 2, maxPart = 5 * 1024 ^ 3,
                           maxParts = 10000, maxSinglePut = 5 * 1024 ^ 3 },
                         { minPart = b.limits.minPart,
                           maxPart = b.limits.maxPart,
                           maxParts = b.limits.maxParts,
                           maxSinglePut = b.limits.maxSinglePut })
      end)

      it("reads GCS_HMAC_ACCESS_ID and GCS_HMAC_SECRET without cfg",
         function()
            local f = newFake()
            local eb = withEnv({ GCS_HMAC_ACCESS_ID = KEY_ID,
                                 GCS_HMAC_SECRET = SECRET },
               function() return (load(f.http, nil)) end)
            assert(eb:put(BUCKET, "env.txt", "x", {}))
            assert.are.equal("https://storage.googleapis.com/lcloud-test/"
                                .. "env.txt", f:last().url)
            assert.are.equal("x", eb:get(BUCKET, "env.txt"))
      end)

      it("does not take the AWS key from the environment", function()
         local f = newFake()
         local r, msg, info = withEnv({
               AWS_ACCESS_KEY_ID = KEY_ID, AWS_SECRET_ACCESS_KEY = SECRET,
               GCS_HMAC_ACCESS_ID = KEY_ID },
            function() return load(f.http, nil) end)
         info = failure("Auth", r, msg, info)
         assert.are.equal("NoCredentials", info.code)
         assert.is_truthy(msg:find("GCS_HMAC_SECRET", 1, true))
         assert.are.equal(0, #f.requests)
      end)

      it("raises errors for a wrong cfg", function()
         local f = newFake()
         assert.has_error(function() load(f.http, "key") end,
                          "gcs: cfg must be a table")
         assert.has_error(function() load(f.http, { keyId = KEY_ID }) end,
                          "gcs: cfg.keyId and cfg.secret are required")
         assert.has_error(function()
               load(f.http, { keyId = 42, secret = SECRET })
         end, "gcs: cfg.keyId must be a non-empty string")
         assert.has_error(function()
               load(f.http, gcsCfg({ urlStyle = "sideways" }))
         end, "gcs: cfg.urlStyle must be \"vhost\" or \"path\"")
      end)
   end)

   describe("URLs and signing", function()
      it("addresses storage.googleapis.com in path style", function()
         assert(b:put(BUCKET, "a/b.txt", "x", {}))
         local r = fake:last()
         assert.are.equal("https://storage.googleapis.com/lcloud-test/"
                             .. "a/b.txt", r.url)
         assert.are.equal("path", r.style)
      end)

      it("signs for the region auto and the service s3", function()
         assert(b:put(BUCKET, "s.txt", "x", {}))
         local auth = fake:last().headers.authorization
         assert.is_truthy(auth:find("^AWS4%-HMAC%-SHA256 Credential="
                                       .. KEY_ID .. "/%d+/auto/s3/"
                                       .. "aws4_request, "))
      end)

      it("addresses virtual hosts with urlStyle = vhost", function()
         local vb = load(fake.http, gcsCfg({ urlStyle = "vhost" }))
         assert(vb:put(BUCKET, "k.txt", "x", {}))
         assert.are.equal("https://lcloud-test.storage.googleapis.com/"
                             .. "k.txt", fake:last().url)
         assert.are.equal("x", vb:get(BUCKET, "k.txt"))
      end)

      it("keeps a bucket with dots in path style", function()
         local vb = load(fake.http, gcsCfg({ urlStyle = "vhost" }))
         assert(vb:put("dotted.bucket.example", "k.txt", "x", {}))
         assert.are.equal("https://storage.googleapis.com/"
                             .. "dotted.bucket.example/k.txt",
                          fake:last().url)
      end)

      it("takes another endpoint", function()
         fake.endpointHost = "gcs.internal.example"
         local eb = load(fake.http, gcsCfg({
                            endpoint = "https://gcs.internal.example" }))
         assert(eb:put(BUCKET, "k.txt", "x", {}))
         assert.are.equal("https://gcs.internal.example/lcloud-test/k.txt",
                          fake:last().url)
      end)

      it("encodes keys and gets them back unchanged", function()
         local key = "dir/a b+c%\195\188~(1)&=.txt"
         assert(b:put(BUCKET, key, "odd", {}))
         assert.are.equal("/lcloud-test/dir/a%20b%2Bc%25%C3%BC~%281%29"
                             .. "%26%3D.txt", fake:last().path)
         assert.are.equal("odd", b:get(BUCKET, key))
         local r = assert(b:list(BUCKET, "dir/", {}))
         assert.are.equal(key, r.items[1].key)
         assert.is_true(b:copy(BUCKET, key, "other-bucket", key))
         assert.are.equal("odd", b:get("other-bucket", key))
         assert.is_true(b:delete(BUCKET, key))
      end)

      it("reports a wrong secret as Auth", function()
         local wb = load(fake.http, gcsCfg({ secret = "wrong-secret" }))
         local info = failure("Auth", wb:get(BUCKET, "x"))
         assert.are.equal("SignatureDoesNotMatch", info.code)
         assert.are.equal(403, info.status)
      end)

      it("reports an unknown access id as Auth", function()
         local wb = load(fake.http, gcsCfg({ keyId = "GOOG1EUNKNOWN" }))
         local info = failure("Auth", wb:put(BUCKET, "x", "x", {}))
         assert.are.equal("InvalidAccessKeyId", info.code)
      end)

      it("marks GET, HEAD, DELETE and PUT from a source idempotent",
         function()
            assert(b:put(BUCKET, "i.txt", stream.stringSource("i"), {}))
            assert.is_true(fake:last("PUT").idempotent)
            assert.are.equal(fakeGcs.UNSIGNED,
                             fake:last("PUT").headers
                                ["x-amz-content-sha256"])
            assert(b:head(BUCKET, "i.txt"))
            assert.is_true(fake:last("HEAD").idempotent)
            assert(b:get(BUCKET, "i.txt"))
            assert.is_true(fake:last("GET").idempotent)
            assert(b:delete(BUCKET, "i.txt"))
            assert.is_true(fake:last("DELETE").idempotent)
      end)
   end)

   describe("attributes", function()
      it("reads metadata from x-goog-meta-*", function()
         assert(b:put(BUCKET, "m.txt", "m", {
                         contentType = "text/csv",
                         metadata = { purpose = "test",
                                      ["two-words"] = "a b" } }))
         local st = assert(b:head(BUCKET, "m.txt"))
         assert.are.equal("text/csv", st.contentType)
         assert.are.same({ purpose = "test", ["two-words"] = "a b" },
                         st.metadata)
      end)

      it("takes size, time and etag from the headers of HEAD", function()
         fake:inject(function()
               return 200, {
                  ["content-length"] = "1234",
                  ["last-modified"] = "Wed, 21 Oct 2015 07:28:00 GMT",
                  ["etag"] = '"9b2cf535f27731c974343645a3985328"',
                  ["content-type"] = "application/zip",
                  ["x-goog-meta-author"] = "kritzel",
                  ["x-goog-generation"] = "1445412480000000",
                  ["x-goog-metageneration"] = "1",
                  ["x-goog-hash"] = "crc32c=n03x6A==, "
                     .. "md5=myz1NfJ3McmXQ2RFo5hTKA==",
                  ["x-goog-stored-content-length"] = "1234",
                  ["x-guploader-uploadid"] = "ABPtcPpX",
               }, ""
         end)
         local st = assert(b:head(BUCKET, "h.zip"))
         assert.are.equal(1234, st.size)
         assert.are.equal(util.timegm(2015, 10, 21, 7, 28, 0),
                          st.modification)
         assert.are.equal("9b2cf535f27731c974343645a3985328", st.etag)
         assert.are.equal("application/zip", st.contentType)
         assert.are.same({ author = "kritzel" }, st.metadata)
      end)

      it("takes metadata also as x-amz-meta-*", function()
         fake:inject(function()
               return 200, {
                  ["content-length"] = "1",
                  ["last-modified"] = "Wed, 21 Oct 2015 07:28:00 GMT",
                  ["etag"] = '"0cc175b9c0f1b6a831c399e269772661"',
                  ["x-amz-meta-origin"] = "s3-style",
               }, ""
         end)
         local st = assert(b:head(BUCKET, "h.txt"))
         assert.are.same({ origin = "s3-style" }, st.metadata)
      end)

      it("parses a listing as GCS sends it", function()
         local function listing(token)
            return "<?xml version='1.0' encoding='UTF-8'?>"
               .. "<ListBucketResult xmlns='http://doc.s3.amazonaws.com/"
               .. "2006-03-01'><Name>lcloud-test</Name>"
               .. "<Prefix>p/</Prefix><MaxKeys>2</MaxKeys>"
               .. "<Delimiter>/</Delimiter><EncodingType>url"
               .. "</EncodingType><IsTruncated>"
               .. (token and "true" or "false") .. "</IsTruncated>"
               .. (token and ("<NextContinuationToken>" .. token
                                 .. "</NextContinuationToken>") or "")
               .. "<KeyCount>2</KeyCount>"
               .. "<Contents><Key>p/a%26b+c.txt</Key>"
               .. "<Generation>1733400000123456</Generation>"
               .. "<MetaGeneration>1</MetaGeneration>"
               .. "<LastModified>2026-12-05T10:11:12.345Z</LastModified>"
               .. "<ETag>\"fba9dede5f27731c9771645a39863328\"</ETag>"
               .. "<Size>434234</Size></Contents>"
               .. "<CommonPrefixes><Prefix>p/sub/</Prefix>"
               .. "</CommonPrefixes></ListBucketResult>"
         end
         local token = "CgpwL2EmYitjLnR4dA=="
         fake:inject(function()
               return 200, { ["content-type"] = "application/xml" },
               listing(token)
         end)
         local r = assert(b:list(BUCKET, "p/", { delimiter = "/",
                                                 maxKeys = 2 }))
         local q = fake:last().query
         assert.are.equal("2", q["list-type"])
         assert.are.equal(1, #r.items)
         local item = r.items[1]
         assert.are.equal("p/a&b c.txt", item.key)
         assert.are.equal(434234, item.size)
         assert.are.equal(util.timegm(2026, 12, 5, 10, 11, 12),
                          item.modification)
         assert.are.equal("fba9dede5f27731c9771645a39863328", item.etag)
         assert.are.same({ "p/sub/" }, r.prefixes)
         assert.are.equal(token, r.next)

         fake:inject(function()
               return 200, {}, listing(nil)
         end)
         r = assert(b:list(BUCKET, "p/", { token = r.next }))
         assert.are.equal(token, fake:last().query["continuation-token"])
         assert.is_nil(r.next)
      end)

      it("copies across buckets", function()
         assert(b:put(BUCKET, "c/s p+.txt", "c", { contentType = "x/y" }))
         assert.is_true(b:copy(BUCKET, "c/s p+.txt", "other-bucket",
                               "d.txt"))
         assert.are.equal("/lcloud-test/c/s%20p%2B.txt",
                          fake:last("PUT").headers["x-amz-copy-source"])
         assert.are.equal("c", b:get("other-bucket", "d.txt"))
         failure("NotFound", b:copy(BUCKET, "c/missing", BUCKET, "e"))
      end)

      it("uploads in parts and gets an etag with the part count",
         function()
            local min = b.limits.minPart
            local h = assert(b:mpCreate(BUCKET, "mp.bin",
                                        { contentType = "x/test" }))
            assert(b:mpPart(h, 1, stream.stringSource(
                               string.rep("a", min))))
            assert(b:mpPart(h, 2, stream.stringSource("tail")))
            local r = assert(b:mpComplete(h))
            assert.is_truthy(r.etag:match("^%x+%-2$"))
            local st = assert(b:head(BUCKET, "mp.bin"))
            assert.are.equal(min + 4, st.size)
            assert.are.equal("x/test", st.contentType)
            assert.is_nil(next(fake.buckets[BUCKET].uploads))
      end)
   end)

   describe("errors", function()
      -- status, code, kind: the codes of GCS (S3 codes are tested in
      -- backend_s3_spec.lua)
      local cases = {
         { 404, "NoSuchKey", "NotFound" },
         { 404, "NoSuchBucket", "NotFound" },
         { 404, "NoSuchUpload", "NotFound" },
         { 403, "AccessDenied", "AccessDenied" },
         { 403, "UserProjectAccountProblem", "AccessDenied" },
         { 403, "SignatureDoesNotMatch", "Auth" },
         { 403, "InvalidAccessKeyId", "Auth" },
         { 403, "InvalidSecurity", "Auth" },
         { 403, "RequestTimeTooSkewed", "Auth" },
         { 400, "InvalidAuthentication", "Auth" },
         { 401, "AuthenticationRequired", "Auth" },
         { 400, "ExpiredToken", "Auth" },
         { 400, "MissingSecurityHeader", "Auth" },
         { 403, "ObjectUnderActiveHold", "Conflict" },
         { 403, "RetentionPolicyNotMet", "Conflict" },
         { 409, "BucketNameUnavailable", "Conflict" },
         { 412, "PreconditionFailed", "Conflict" },
         { 400, "InvalidArgument", "Invalid" },
         { 400, "InvalidObjectName", "Invalid" },
         { 400, "InvalidBucketName", "Invalid" },
         { 400, "KeyTooLong", "Invalid" },
         { 400, "BadDigest", "Invalid" },
         { 400, "InvalidDigest", "Invalid" },
         { 400, "CrcMismatch", "Invalid" },
         { 400, "MalformedHeaderValue", "Invalid" },
         { 400, "EntityTooSmall", "Invalid" },
         { 416, "InvalidRange", "Invalid" },
         { 429, "RateLimitExceeded", "Throttled" },
         { 429, "SlowDown", "Throttled" },
         { 503, "SlowDown", "Throttled" },
         { 500, "InternalError", "Server" },
      }
      for _, c in ipairs(cases) do
         it(c[1] .. " " .. c[2] .. " is " .. c[3], function()
            -- one attempt: the mapping, not the repeats
            b.http.retries = 0
            fake:inject(function()
                  return fake:error(c[1], c[2], "message of " .. c[2])
            end)
            local info, msg = failure(c[3], b:get(BUCKET, "e.txt"))
            assert.are.equal(c[1], info.status)
            assert.are.equal(c[2], info.code)
            assert.is_truthy(msg:find("message of " .. c[2], 1, true))
         end)
      end

      it("maps an unknown code by its status", function()
         b.http.retries = 0               -- one attempt each
         for status, kind in pairs({ [429] = "Throttled", [500] = "Server",
                                     [400] = "Invalid",
                                     [404] = "NotFound",
                                     [403] = "AccessDenied" }) do
            fake:inject(function()
                  return fake:error(status, "SomethingNew", "new")
            end)
            local info = failure(kind, b:get(BUCKET, "e.txt"))
            assert.are.equal("SomethingNew", info.code)
         end
      end)

      it("takes the request id from x-guploader-uploadid", function()
         fake:inject(function()
               return 404, { ["x-guploader-uploadid"] = "ABPtcPpUPLOADER" },
               "<?xml version='1.0' encoding='UTF-8'?><Error><Code>"
                  .. "NoSuchKey</Code><Message>The specified key does"
                  .. " not exist.</Message><Details>No such object:"
                  .. " lcloud-test/e.txt</Details></Error>"
         end)
         local info = failure("NotFound", b:get(BUCKET, "e.txt"))
         assert.are.equal("ABPtcPpUPLOADER", info.requestId)
         assert.are.equal("NoSuchKey", info.code)
         info = failure("NotFound", b:head(BUCKET, "e.txt"))
         assert.are.equal(404, info.status)
         assert.is_string(info.requestId)
      end)

      it("deletes a missing object although GCS answers 404", function()
         assert.is_true(b:delete(BUCKET, "never-there.txt"))
         assert.are.equal(404, fake:last("DELETE").status)
         assert(b:put(BUCKET, "d.txt", "d", {}))
         assert.is_true(b:delete(BUCKET, "d.txt"))
         assert.is_true(b:delete(BUCKET, "d.txt"))
         failure("NotFound", b:head(BUCKET, "d.txt"))
      end)

      it("does not hide other failures of DELETE", function()
         fake:inject(function()
               return fake:error(403, "AccessDenied", "no delete right")
         end)
         failure("AccessDenied", b:delete(BUCKET, "d.txt"))
         failure("NotFound", b:delete("no-bucket", "d.txt"))
      end)

      it("reports a missing bucket as NotFound", function()
         local info = failure("NotFound", b:list("no-bucket", "", {}))
         assert.are.equal("NoSuchBucket", info.code)
         failure("NotFound", b:put("no-bucket", "k", "x", {}))
      end)

      it("passes failures of the transport on as gcs, masked", function()
         b.http.retries = 0               -- one attempt
         fake:inject(function(_, r)
               return errors.fail("connect failed: " .. SECRET,
                                  { provider = r.opts.provider,
                                    kind = "Transport",
                                    code = "COULDNT_CONNECT" })
         end)
         local _, msg = failure("Transport", b:get(BUCKET, "t.txt"))
         assert.is_nil(msg:find(SECRET, 1, true))
      end)

      it("masks the secret in messages of the service", function()
         fake.details = "StringToSign with " .. SECRET
         fake:inject(function()
               return fake:error(403, "AccessDenied", "denied for "
                                    .. SECRET)
         end)
         local _, msg = failure("AccessDenied", b:get(BUCKET, "x"))
         assert.is_nil(msg:find(SECRET, 1, true))
      end)

      it("aborts a put through progress as gcs", function()
         failure("Aborted", b:put(BUCKET, "ab.txt",
                                  stream.stringSource(string.rep("x",
                                                                 70000)),
                                  { progress = function() return false end
                                  }))
      end)

      it("aborts a part through progress and leaves nothing open",
         function()
            local h = assert(b:mpCreate(BUCKET, "ab.bin", {}))
            failure("Aborted", b:mpPart(h, 1, stream.stringSource(
                                           string.rep("x", 70000)),
                                        function() return false end))
            assert.is_true(b:mpAbort(h))
            assert.is_nil(next(fake.buckets[BUCKET].uploads))
      end)
   end)

   describe("presign", function()
      it("signs GET for storage.googleapis.com and the region auto",
         function()
            assert(b:put(BUCKET, "p q.txt", "presigned", {}))
            local url = assert(b:presign(BUCKET, "p q.txt",
                                         { expires = 600, method = "GET" }))
            local scheme, host, path, qs = fakeGcs.splitUrl(url)
            assert.are.equal("https", scheme)
            assert.are.equal("storage.googleapis.com", host)
            assert.are.equal("/lcloud-test/p%20q.txt", path)
            assert.is_truthy(qs:find("X%-Amz%-Credential=" .. KEY_ID
                                        .. "%%2F%d+%%2Fauto%%2Fs3%%2F"
                                        .. "aws4_request"))
            assert.is_truthy(qs:find("X-Amz-Expires=600", 1, true))
            assert.is_nil(url:find(SECRET, 1, true))
            local status, _, body = fake:handle({ url = url })
            assert.are.equal(200, status)
            assert.are.equal("presigned", body)
            status = fake:handle({ method = "DELETE", url = url })
            assert.are.equal(403, status)
      end)

      it("signs PUT", function()
         local url = assert(b:presign(BUCKET, "up.txt",
                                      { expires = 60, method = "PUT" }))
         local status = fake:handle({ method = "PUT", url = url,
                                      body = "uploaded" })
         assert.are.equal(200, status)
         assert.are.equal("uploaded", b:get(BUCKET, "up.txt"))
      end)

      it("gives a URL that GCS refuses with 400 once expired",
         function()
            assert(b:put(BUCKET, "e.txt", "e", {}))
            local url = assert(b:presign(BUCKET, "e.txt", { expires = 60 }))
            assert.are.equal(200, (fake:handle({ url = url })))
            fake.skew = 61
            local status, _, body = fake:handle({ url = url })
            assert.are.equal(400, status)
            assert.is_truthy(body:find("<Code>ExpiredToken</Code>", 1,
                                       true))
      end)

      it("allows at most 7 days", function()
         assert(b:presign(BUCKET, "k", { expires = 7 * 24 * 3600 }))
         assert.has_error(function()
               b:presign(BUCKET, "k", { expires = 7 * 24 * 3600 + 1 })
         end, "gcs: expires must be an integer from 1 to 604800")
      end)
   end)

   describe("what it inherits from s3", function()
      it("recognizes its upload after a lost answer to the completion",
         function()
            local p1, p2 = string.rep("g", 5 * 1024 * 1024), "end"
            local h = assert(b:mpCreate(BUCKET, "lost.bin", {}))
            assert.is_number(h.started)
            assert(b:mpPart(h, 1, stream.stringSource(p1)))
            assert(b:mpPart(h, 2, p2))
            fake:inject(function(req, r)
                  fake:route(r, req, r.body)
                  return fake:error(404, "NoSuchUpload", "No such upload")
            end)
            local r = assert(b:mpComplete(h))
            assert.are.equal(crypto.hex(crypto.md5(crypto.md5(p1)
                                                   .. crypto.md5(p2)))
                                .. "-2", r.etag)
      end)

      it("deletes a tree one object at a time, children first",
         function()
            for _, key in ipairs({ "t/", "t/a", "t/b/", "t/b/c", "t/b/c/d",
                                   "t/z", "keep" }) do
               assert(b:put(BUCKET, key, "x", {}))
            end
            -- pages of two keys: the order must hold across pages
            local list = b.list
            b.list = function(self, bucket, prefix, o)
               o.maxKeys = 2
               return list(self, bucket, prefix, o)
            end
            local before = #fake.requests
            assert.is_true(b:deleteTree(BUCKET, "t/"))
            local deleted = {}
            for i = before + 1, #fake.requests do
               local r = fake.requests[i]
               assert.are_not.equal("POST", r.method)
               if r.method == "DELETE" then
                  deleted[#deleted + 1] = r.key
               end
            end
            -- a key goes before every key that is a prefix of it
            assert.are.same({ "t/z", "t/b/c/d", "t/b/c", "t/b/", "t/a",
                              "t/" }, deleted)
            assert.is_table(fake.buckets[BUCKET].objects["keep"])
            assert.is_nil(fake.buckets[BUCKET].objects["t/a"])
      end)
   end)

   describe("misuse", function()
      it("raises errors for wrong arguments", function()
         assert.has_error(function() b:head(nil, "k") end,
                          "gcs: bucket must be a non-empty string")
         assert.has_error(function() b:head(BUCKET, nil) end,
                          "gcs: key must be a non-empty string")
         assert.has_error(function() b:put(BUCKET, "k", 42, {}) end,
                          "gcs: source must be a string or have read()"
                             .. " and size")
         assert.has_error(function() b:get(BUCKET, {}, {}) end,
                          "gcs: key must be a non-empty string")
      end)
   end)
end)

----------------------------------------------------------------------

describe("gcs through the API", function()
   it("serves gs:// URIs with fs:auth('gcs', cfg)", function()
      local fake = newFake()
      local saved = package.loaded["lcloud.core.http"]
      package.loaded["lcloud.core.http"] = fake.http
      package.loaded["lcloud.backend.gcs"] = nil
      package.loaded["lcloud.backend.s3"] = nil
      local ok, err = pcall(function()
            local fs = require("lcloud").new()
            assert(fs:auth("gcs", gcsCfg()))
            local u = "gs://" .. BUCKET .. "/api/a.txt"
            assert.is_true(fs:write(u, "via the API"))
            assert.are.equal("via the API", fs:read(u))
            assert.is_true(fs:exists(u))
            local list = assert(fs:ls("gs://" .. BUCKET .. "/api/"))
            assert.are.equal(1, #list)
            assert.are.equal(u, list[1].uri)
            assert.is_true(fs:rm(u))
            assert.is_false(fs:exists(u))
      end)
      package.loaded["lcloud.core.http"] = saved
      package.loaded["lcloud.backend.gcs"] = nil
      package.loaded["lcloud.backend.s3"] = nil
      assert(ok, err)
   end)
end)

----------------------------------------------------------------------

local live = util.var("LCLOUD_TEST_LIVE") == "1"
local liveBucket = (util.var("GCS_TEST_URL") or ""):match("^gs://([^/]+)")
if live and liveBucket then
   require("spec.contract")({
      name = "gcs against Google Cloud Storage, bucket " .. liveBucket,
      provider = "gcs",
      bucket = liveBucket,
      new = function()
         return (load(require("lcloud.core.http"), nil))
      end,
   })
else
   describe("gcs against Google Cloud Storage", function()
      pending("set LCLOUD_TEST_LIVE=1 and GCS_TEST_URL")
   end)
end
