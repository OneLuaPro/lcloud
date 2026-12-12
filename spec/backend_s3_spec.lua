-- Tests of the S3 backend (lcloud.backend.s3).
--
-- Offline, always:
--   * the reference SigV4 of spec/support/fakeS3.lua against the
--     examples of the AWS documentation
--   * the contract of spec/contract.lua against the fake S3, which
--     checks every signature, once virtual-hosted (AWS) and once in
--     path style with a session token (S3-compatible endpoint)
--   * what is special to S3: URLs, signing, headers, metadata, the
--     mapping of error codes, presigned URLs, masking of secrets
--
-- Against AWS, only with LCLOUD_TEST_LIVE=1: the contract against the
-- bucket of AWS_TEST_S3_URL (or AWS_TEST_S3_BUCKET), with
-- AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_REGION and optionally
-- AWS_SESSION_TOKEN. It moves about 10 MiB up and 5 MiB down and removes
-- its objects below lcloud_contract/<random>/.

local fakeS3 = require("spec.support.fakeS3")
local crypto = require("lcloud.core.crypto")
local errors = require("lcloud.core.errors")
local stream = require("lcloud.core.stream")
local util = require("lcloud.core.util")
local withHttp = require("spec.support.withhttp")

local KEY_ID = "AKIDLCLOUDTEST"
-- with "/" and "+", which must survive signing and masking
local SECRET = "lcloud/test+Secret/0123456789abcdefghijKLMN"
local TOKEN = "FQoGZXIvYXdzEXAMPLE/session+token=="
local REGION = "eu-central-1"
local BUCKET = "lcloud-test"

-- An object of the backend, or `nil, msg, info`, then the module,
-- with `httpModule` in place of lcloud.core.http while the module
-- loads and `new` runs.
local function load(httpModule, cfg, opts)
   return withHttp.backend("lcloud.backend.s3", httpModule, cfg, opts)
end

local function newFake(extra)
   local cfg = { keyId = KEY_ID, secret = SECRET, region = REGION,
                 buckets = { BUCKET, "other-bucket" } }
   for k, v in pairs(extra or {}) do cfg[k] = v end
   return fakeS3.new(cfg)
end

local function awsCfg(extra)
   local cfg = { keyId = KEY_ID, secret = SECRET, region = REGION }
   for k, v in pairs(extra or {}) do cfg[k] = v end
   return cfg
end

-- check the shape of a failure; returns info, msg
local failure = require("spec.support.failure")("s3")

----------------------------------------------------------------------

describe("s3: the reference SigV4 of the fake", function()
   -- the examples of "Authenticating Requests: Using the Authorization
   -- Header" and "Using Query Parameters" in the S3 API reference
   local secret = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
   local empty = "e3b0c44298fc1c149afbf4c8996fb924"
      .. "27ae41e4649b934ca495991b7852b855"

   it("signs GET with a range as AWS does", function()
      local sig = fakeS3.signature({
            method = "GET", path = "/test.txt", query = {},
            headers = { host = "examplebucket.s3.amazonaws.com",
                        range = "bytes=0-9",
                        ["x-amz-content-sha256"] = empty,
                        ["x-amz-date"] = "20130524T000000Z" },
            payloadHash = empty, amzDate = "20130524T000000Z",
            region = "us-east-1", secret = secret })
      assert.are.equal("f0e8bdb87c964420e857bd35b5d6ed31"
                          .. "0bd44f0170aba48dd91039c6036bdb41", sig)
   end)

   it("signs a presigned GET as AWS does", function()
      local sig = fakeS3.signature({
            method = "GET", path = "/test.txt",
            query = {
               ["X-Amz-Algorithm"] = "AWS4-HMAC-SHA256",
               ["X-Amz-Credential"] = "AKIAIOSFODNN7EXAMPLE/20130524/"
                  .. "us-east-1/s3/aws4_request",
               ["X-Amz-Date"] = "20130524T000000Z",
               ["X-Amz-Expires"] = "86400",
               ["X-Amz-SignedHeaders"] = "host",
            },
            headers = { host = "examplebucket.s3.amazonaws.com" },
            payloadHash = fakeS3.UNSIGNED, amzDate = "20130524T000000Z",
            region = "us-east-1", secret = secret })
      assert.are.equal("aeeed9bbccd4d02ee5c0109b86d86835"
                          .. "f995330da4c265957d157751f604d404", sig)
   end)
end)

----------------------------------------------------------------------

do
   local fake = newFake()
   require("spec.contract")({
      name = "s3 against the fake, virtual-hosted",
      provider = "s3",
      uploads = true,
      bucket = BUCKET,
      fetch = fake.http,
      new = function() return (load(fake.http, awsCfg())) end,
   })
end

do
   local fake = newFake({ sessionToken = TOKEN })
   require("spec.contract")({
      name = "s3 against the fake, path style with a session token",
      provider = "s3",
      uploads = true,
      bucket = BUCKET,
      fetch = fake.http,
      new = function()
         return (load(fake.http, awsCfg({
                         endpoint = "http://127.0.0.1:9000",
                         sessionToken = TOKEN })))
      end,
   })
end

----------------------------------------------------------------------

describe("s3 specifics", function()
   local fake, b

   before_each(function()
      fake = newFake()
      b = load(fake.http, awsCfg())
   end)

   describe("new", function()
      it("makes its client through core.http with the options",
         function()
            local f = newFake()
            load(f.http, awsCfg(), { proxy = "http://proxy:3128",
                                     timeout = 7, retries = 1 })
            assert.are.equal(1, #f.clients)
            local o = f.clients[1].opts
            assert.are.equal("s3", o.provider)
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

      it("reads the environment without cfg", function()
         local env = {
            AWS_ACCESS_KEY_ID = KEY_ID, AWS_SECRET_ACCESS_KEY = SECRET,
            AWS_SESSION_TOKEN = TOKEN, AWS_REGION = REGION,
            AWS_ENDPOINT_URL = "http://127.0.0.1:9000",
         }
         local f = newFake({ sessionToken = TOKEN })
         stub(util, "var", function(name) return env[name] end)
         local ok, eb = pcall(load, f.http, nil)
         util.var:revert()
         assert(ok, eb)
         assert(eb:put(BUCKET, "env.txt", "x", {}))
         local r = f:last()
         assert.are.equal("http://127.0.0.1:9000/lcloud-test/env.txt",
                          r.url)
         assert.are.equal(TOKEN, r.headers["x-amz-security-token"])
         assert.are.equal("x", eb:get(BUCKET, "env.txt"))
      end)

      it("says Auth without credentials in the environment", function()
         stub(util, "var", function() return nil end)
         local ok, eb, msg, info = pcall(function()
               local s3 = (select(4, load(fake.http, awsCfg())))
               return s3.new(nil, {})
         end)
         util.var:revert()
         assert(ok, eb)
         local i = failure("Auth", eb, msg, info)
         assert.are.equal("NoCredentials", i.code)
         assert.are.equal("s3: AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY"
                             .. " are not set", msg)
      end)
   end)

   describe("URLs", function()
      it("addresses AWS virtual-hosted", function()
         assert(b:put(BUCKET, "a/b.txt", "x", {}))
         assert.are.equal("https://lcloud-test.s3.eu-central-1"
                             .. ".amazonaws.com/a/b.txt", fake:last().url)
      end)

      it("addresses AWS in path style with urlStyle = path", function()
         local pb = load(fake.http, awsCfg({ urlStyle = "path" }))
         assert(pb:put(BUCKET, "a/b.txt", "x", {}))
         local r = fake:last()
         assert.are.equal("path", r.style)
         assert.are.equal("https", r.scheme)
         assert.are.equal("/lcloud-test/a/b.txt", r.path)
         assert.are.equal("x", pb:get(BUCKET, "a/b.txt"))
      end)

      it("uses path style for an endpoint", function()
         local eb = load(fake.http,
                         awsCfg({ endpoint = "http://127.0.0.1:9000" }))
         assert(eb:put(BUCKET, "k.txt", "x", {}))
         assert.are.equal("http://127.0.0.1:9000/lcloud-test/k.txt",
                          fake:last().url)
      end)

      it("uses virtual hosts for an endpoint with urlStyle = vhost",
         function()
            fake.endpointHost = "minio.local"
            local eb = load(fake.http,
                            awsCfg({ endpoint = "https://minio.local:9000",
                                     urlStyle = "vhost" }))
            assert(eb:put(BUCKET, "k.txt", "x", {}))
            assert.are.equal("https://lcloud-test.minio.local:9000/k.txt",
                             fake:last().url)
      end)

      it("leaves the default port out and keeps a base path", function()
         for endpoint, url in pairs({
               ["https://S3.Example.test:443"] =
                  "https://s3.example.test/lcloud-test/k.txt",
               ["http://s3.example.test:80/"] =
                  "http://s3.example.test/lcloud-test/k.txt",
               ["https://s3.example.test/base/"] =
                  "https://s3.example.test/base/lcloud-test/k.txt",
               ["http://s3.example.test:8080/base"] =
                  "http://s3.example.test:8080/base/lcloud-test/k.txt",
         }) do
            local eb = load(fake.http, awsCfg({ endpoint = endpoint }))
            -- the fake knows no base path: the URL is what counts
            fake:inject(function() return 200, { etag = '"e"' }, "" end)
            assert(eb:put(BUCKET, "k.txt", "x", {}))
            assert.are.equal(url, fake:last().url)
         end
      end)

      it("refuses an endpoint of another scheme or without host",
         function()
            assert.has_error(function()
                  load(fake.http, awsCfg({ endpoint = "ftp://h.test" }))
            end, "s3: endpoint must use http or https")
            assert.has_error(function()
                  load(fake.http, awsCfg({ endpoint = "h.test" }))
            end, "s3: endpoint must look like https://host[:port][/path]")
      end)

      it("encodes keys and gets them back unchanged", function()
         local key = "dir/a b+c%\195\188~(1)&=.txt"
         assert(b:put(BUCKET, key, "odd", {}))
         assert.are.equal("/dir/a%20b%2Bc%25%C3%BC~%281%29%26%3D.txt",
                          fake:last().path)
         assert.are.equal("odd", b:get(BUCKET, key))
         assert.are.equal(3, assert(b:head(BUCKET, key)).size)
         local r = assert(b:list(BUCKET, "dir/", {}))
         assert.are.equal(key, r.items[1].key)
         assert.is_true(b:copy(BUCKET, key, "other-bucket", key))
         assert.are.equal("odd", b:get("other-bucket", key))
         assert.is_true(b:delete(BUCKET, key))
      end)
   end)

   describe("signing", function()
      it("hashes a string body and signs a source unsigned", function()
         assert(b:put(BUCKET, "s.txt", "body", {}))
         assert.are.equal(crypto.sha256Hex("body"),
                          fake:last().headers["x-amz-content-sha256"])
         assert(b:put(BUCKET, "src.txt", stream.stringSource("body"), {}))
         assert.are.equal(fakeS3.UNSIGNED,
                          fake:last().headers["x-amz-content-sha256"])
      end)

      it("sends the session token", function()
         local f = newFake({ sessionToken = TOKEN })
         local tb = load(f.http, awsCfg({ sessionToken = TOKEN }))
         assert(tb:put(BUCKET, "t.txt", "x", {}))
         assert.are.equal(TOKEN, f:last().headers["x-amz-security-token"])
         assert.are.equal("x", tb:get(BUCKET, "t.txt"))
         local url = assert(tb:presign(BUCKET, "t.txt",
                                       { expires = 60, method = "GET" }))
         local status, _, body = f:handle({ url = url })
         assert.are.equal(200, status)
         assert.are.equal("x", body)
      end)

      it("reports a wrong secret as Auth", function()
         local wb = load(fake.http, awsCfg({ secret = "wrong-secret" }))
         -- HEAD has no body, so its 403 cannot tell Auth apart
         local _, _, info = wb:head(BUCKET, "x")
         assert.are.equal(403, info.status)
         info = failure("Auth", wb:get(BUCKET, "x"))
         assert.are.equal("SignatureDoesNotMatch", info.code)
      end)

      it("reports an unknown key id as Auth", function()
         local wb = load(fake.http, awsCfg({ keyId = "AKIDUNKNOWN" }))
         local info = failure("Auth", wb:put(BUCKET, "x", "x", {}))
         assert.are.equal("InvalidAccessKeyId", info.code)
      end)

      it("marks GET, HEAD, DELETE and PUT from a source idempotent",
         function()
            assert(b:put(BUCKET, "i.txt", stream.stringSource("i"), {}))
            assert.is_true(fake:last("PUT").idempotent)
            assert(b:head(BUCKET, "i.txt"))
            assert.is_true(fake:last("HEAD").idempotent)
            assert(b:get(BUCKET, "i.txt"))
            assert.is_true(fake:last("GET").idempotent)
            assert(b:list(BUCKET, "", {}))
            assert.is_true(fake:last("GET").idempotent)
            assert(b:delete(BUCKET, "i.txt"))
            assert.is_true(fake:last("DELETE").idempotent)
      end)
   end)

   describe("attributes", function()
      local function listing(token)
         return '<?xml version="1.0" encoding="UTF-8"?>\n'
            .. '<ListBucketResult xmlns="http://s3.amazonaws.com/'
            .. 'doc/2006-03-01/"><Name>lcloud-test</Name>'
            .. "<Prefix>p/</Prefix><KeyCount>2</KeyCount>"
            .. "<MaxKeys>2</MaxKeys><Delimiter>/</Delimiter>"
            .. "<IsTruncated>" .. (token and "true" or "false")
            .. "</IsTruncated>"
            .. (token and ("<NextContinuationToken>" .. token
                              .. "</NextContinuationToken>") or "")
            .. "<Contents><Key>p/a&amp;b.txt</Key>"
            .. "<LastModified>2009-10-12T17:50:30.000Z"
            .. "</LastModified><ETag>&quot;fba9dede5f27731c9771645"
            .. "a39863328&quot;</ETag><Size>434234</Size>"
            .. "<StorageClass>STANDARD</StorageClass></Contents>"
            .. "<CommonPrefixes><Prefix>p/sub/</Prefix>"
            .. "</CommonPrefixes></ListBucketResult>"
      end

      it("sends content type and metadata and reads them back", function()
         assert(b:put(BUCKET, "m.txt", "m", {
                         contentType = "text/csv",
                         metadata = { purpose = "test",
                                      ["two-words"] = "a b" } }))
         local h = fake:last().headers
         assert.are.equal("text/csv", h["content-type"])
         assert.are.equal("test", h["x-amz-meta-purpose"])
         assert.are.equal("a b", h["x-amz-meta-two-words"])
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
                  ["x-amz-meta-author"] = "kritzel",
                  ["x-amz-request-id"] = "R1",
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

      it("parses a listing as AWS sends it", function()
         local token = "1ueGcxLPRx1Tr/XYExHnhbYLgveDsH+t1Ezvp="
         local function answer(t)
            return function()
               return 200, { ["content-type"] = "application/xml" },
               listing(t)
            end
         end
         fake:inject(answer(token))
         local r = assert(b:list(BUCKET, "p/", { delimiter = "/",
                                                 maxKeys = 2 }))
         local q = fake:last().query
         assert.are.equal("p/", q.prefix)
         assert.are.equal("/", q.delimiter)
         assert.are.equal("2", q["max-keys"])
         assert.are.equal(1, #r.items)
         local item = r.items[1]
         -- no EncodingType in the answer: the key is as it stands
         assert.are.equal("p/a&b.txt", item.key)
         assert.are.equal(434234, item.size)
         assert.are.equal(util.timegm(2009, 10, 12, 17, 50, 30),
                          item.modification)
         assert.are.equal("fba9dede5f27731c9771645a39863328", item.etag)
         assert.are.same({ "p/sub/" }, r.prefixes)
         assert.are.equal(token, r.next)

         fake:inject(answer(nil))
         r = assert(b:list(BUCKET, "p/", { delimiter = "/", maxKeys = 2,
                                           token = r.next }))
         assert.are.equal(token, fake:last().query["continuation-token"])
         assert.is_nil(r.next)
      end)

      it("fails a truncated listing without a token", function()
         -- the answer of a service that only knows ListObjects
         -- version 1: NextMarker instead of NextContinuationToken
         local v1 = listing(nil):gsub("<IsTruncated>false</IsTruncated>",
                                      "<IsTruncated>true</IsTruncated>"
                                         .. "<NextMarker>p/a&amp;b.txt"
                                         .. "</NextMarker>")
         fake:inject(function()
               return 200, { ["x-amz-request-id"] = "R4" }, v1
         end)
         local info, msg = failure("Server", b:list(BUCKET, "p/", {}))
         assert.are.equal("BadResponse", info.code)
         assert.are.equal("R4", info.requestId)
         assert.is_truthy(msg:find("continuation token", 1, true), msg)
         -- an empty token is no token either
         fake:inject(function() return 200, {}, listing("") end)
         info = failure("Server", b:list(BUCKET, "p/", {}))
         assert.are.equal("BadResponse", info.code)
      end)

      it("deletes nothing when the listing is cut off", function()
         assert(b:put(BUCKET, "cut/a", "a", {}))
         assert(b:put(BUCKET, "cut/b", "b", {}))
         fake:inject(function() return 200, {}, listing("") end)
         local info = failure("Server", b:deleteTree(BUCKET, "cut/"))
         assert.are.equal("BadResponse", info.code)
         assert.is_table(fake.buckets[BUCKET].objects["cut/a"])
         assert.is_table(fake.buckets[BUCKET].objects["cut/b"])
      end)

      it("sends ranges as AWS expects them", function()
         assert(b:put(BUCKET, "r.txt", "0123456789", {}))
         assert.are.equal("0", b:get(BUCKET, "r.txt", { range = { 0, 0 } }))
         assert.are.equal("bytes=0-0", fake:last().headers.range)
         assert.are.equal("789", b:get(BUCKET, "r.txt", { range = { 7 } }))
         assert.are.equal("bytes=7-", fake:last().headers.range)
         local info = failure("Invalid", b:get(BUCKET, "r.txt",
                                               { range = { 20, 30 } }))
         assert.are.equal(416, info.status)
         assert.are.equal("InvalidRange", info.code)
      end)

      it("copies across buckets with the source encoded", function()
         assert(b:put(BUCKET, "c/s p+.txt", "c", { contentType = "x/y" }))
         assert.is_true(b:copy(BUCKET, "c/s p+.txt", "other-bucket",
                               "d.txt"))
         assert.are.equal("/lcloud-test/c/s%20p%2B.txt",
                          fake:last("PUT").headers["x-amz-copy-source"])
         assert.are.equal("c", b:get("other-bucket", "d.txt"))
      end)
   end)

   describe("errors", function()
      -- status, code, kind
      local cases = {
         { 404, "NoSuchKey", "NotFound" },
         { 404, "NoSuchBucket", "NotFound" },
         { 403, "AccessDenied", "AccessDenied" },
         { 403, "SignatureDoesNotMatch", "Auth" },
         { 403, "InvalidAccessKeyId", "Auth" },
         { 400, "ExpiredToken", "Auth" },
         { 412, "PreconditionFailed", "Conflict" },
         { 400, "InvalidArgument", "Invalid" },
         { 503, "SlowDown", "Throttled" },
         { 500, "InternalError", "Server" },
         { 503, "ServiceUnavailable", "Throttled" },
      }
      for _, c in ipairs(cases) do
         it(c[2] .. " is " .. c[3], function()
            -- one attempt: the mapping, not the repeats
            b.http.retries = 0
            fake:inject(function()
                  return fake:error(c[1], c[2], "message of " .. c[2])
            end)
            local info, msg = failure(c[3], b:get(BUCKET, "e.txt"))
            assert.are.equal(c[1], info.status)
            assert.are.equal(c[2], info.code)
            assert.is_string(info.requestId)
            assert.is_truthy(msg:find("message of " .. c[2], 1, true))
         end)
      end

      it("names the region of a bucket in another region", function()
         b.http.retries = 0
         fake:inject(function()
               local st, h, body = fake:error(301, "PermanentRedirect",
                                              "moved")
               h["x-amz-bucket-region"] = "us-west-2"
               return st, h, body
         end)
         local _, msg = failure("Invalid", b:get(BUCKET, "x"))
         assert.is_truthy(msg:find("(the bucket is in region us-west-2)", 1,
                                   true), msg)
      end)

      it("fails a start without UploadId or with another answer",
         function()
            fake:inject(function()
                  return 200, {}, "<InitiateMultipartUploadResult>"
                     .. "<Bucket>b</Bucket></InitiateMultipartUploadResult>"
            end)
            local info, msg = failure("Server", b:mpCreate(BUCKET, "m", {}))
            assert.are.equal("BadResponse", info.code)
            assert.are.equal("s3: no UploadId in the response", msg)
            fake:inject(function() return 200, {}, "<Other />" end)
            info, msg = failure("Server", b:mpCreate(BUCKET, "m", {}))
            assert.are.equal("BadResponse", info.code)
            assert.are.equal("s3: unexpected response, no "
                                .. "InitiateMultipartUploadResult", msg)
      end)

      it("aborts again while the upload stays open, at most 3 times",
         function()
            local h = assert(b:mpCreate(BUCKET, "open.bin", {}))
            -- ListParts still finds the upload after each DELETE
            local lists = 0
            for _ = 1, 3 do
               fake:inject(function()
                     return 204, {}, ""
               end)
               fake:inject(function()
                     lists = lists + 1
                     return 200, {}, "<ListPartsResult />"
               end)
            end
            local info = failure("Conflict", b:mpAbort(h))
            assert.are.equal("UploadStillOpen", info.code)
            assert.are.equal(3, lists)
            -- the second round finds it gone
            h = assert(b:mpCreate(BUCKET, "open2.bin", {}))
            fake:inject(function() return 204, {}, "" end)
            fake:inject(function() return 200, {}, "<ListPartsResult />" end)
            assert.is_true(b:mpAbort(h))
            assert.is_nil(fake.buckets[BUCKET].uploads[h.id])
      end)

      it("maps HEAD without a body by its status", function()
         local info = failure("NotFound", b:head(BUCKET, "missing"))
         assert.are.equal(404, info.status)
         assert.is_string(info.requestId)
         fake:inject(function() return fake:error(403, "x", "", "HEAD") end)
         failure("AccessDenied", b:head(BUCKET, "x"))
         -- some services send no request id
         fake:inject(function() return 404, {}, "" end)
         info = failure("NotFound", b:head(BUCKET, "x"))
         assert.is_nil(info.requestId)
      end)

      -- an error document with status 200, as S3 sends it for
      -- CompleteMultipartUpload and CopyObject
      local function errorIn200(code)
         return function()
            return 200, { ["x-amz-request-id"] = "R2" },
            '<?xml version="1.0" encoding="UTF-8"?>\n\n<Error><Code>'
               .. code .. "</Code><Message>message of " .. code
               .. "</Message></Error>"
         end
      end

      it("marks a completion idempotent", function()
         local h = assert(b:mpCreate(BUCKET, "mp.bin", {}))
         assert(b:mpPart(h, 1, stream.stringSource("tiny")))
         assert(b:mpComplete(h))
         assert.is_true(fake:last("POST").idempotent)
      end)

      it("repeats a completion that answers 200 with an error",
         function()
            local h = assert(b:mpCreate(BUCKET, "mp.bin", {}))
            assert(b:mpPart(h, 1, stream.stringSource("tiny")))
            local before = #fake.requests
            fake:inject(errorIn200("InternalError"))
            local r = assert(b:mpComplete(h))
            assert.is_string(r.etag)
            assert.are.equal(before + 2, #fake.requests)
            assert.are.equal("tiny", b:get(BUCKET, "mp.bin"))
      end)

      it("fails a completion that answers 200 with an error each time",
         function()
            local h = assert(b:mpCreate(BUCKET, "mp.bin", {}))
            assert(b:mpPart(h, 1, stream.stringSource("tiny")))
            local before = #fake.requests
            for _ = 1, 4 do fake:inject(errorIn200("InternalError")) end
            local info = failure("Server", b:mpComplete(h))
            assert.are.equal("InternalError", info.code)
            assert.are.equal("R2", info.requestId)
            -- the first attempt and three repeats
            assert.are.equal(before + 4, #fake.requests)
            assert.is_true(b:mpAbort(h))
      end)

      it("shares one budget of repeats with the client", function()
         -- a real core.http client whose single attempts are replaced:
         -- 500 and 200 with an error document by turns; the repeats of
         -- the client (500) and of the backend (200) together stay
         -- within retries
         local real = require("lcloud.core.http")
         local rb = load(real, awsCfg({ endpoint = "http://127.0.0.1:9" }))
         local sent = 0
         rb.http.sleep = function() end
         rb.http.once = function()
            sent = sent + 1
            local doc = "<Error><Code>InternalError</Code>"
               .. "<Message>again</Message></Error>"
            if sent % 2 == 1 then return 500, {}, doc, false end
            return 200, {}, doc, false
         end
         failure("Server", rb:mpComplete({ bucket = BUCKET, key = "k",
                                           id = "u",
                                           etags = { [1] = '"a"' } }))
         assert.are.equal(rb.http.retries + 1, sent)
         sent = 0
         failure("Server", rb:copy(BUCKET, "a", BUCKET, "b"))
         assert.are.equal(rb.http.retries + 1, sent)
      end)

      it("does not repeat an error in a 200 that cannot pass",
         function()
            local h = assert(b:mpCreate(BUCKET, "mp.bin", {}))
            assert(b:mpPart(h, 1, stream.stringSource("tiny")))
            local before = #fake.requests
            fake:inject(errorIn200("InvalidPart"))
            failure("Invalid", b:mpComplete(h))
            assert.are.equal(before + 1, #fake.requests)
            assert.is_true(b:mpAbort(h))
      end)

      it("repeats a copy that answers 200 with an error", function()
         assert(b:put(BUCKET, "c.txt", "c", {}))
         local before = #fake.requests
         fake:inject(errorIn200("SlowDown"))
         assert.is_true(b:copy(BUCKET, "c.txt", BUCKET, "c2.txt"))
         assert.are.equal(before + 2, #fake.requests)
         assert.are.equal("c", b:get(BUCKET, "c2.txt"))
      end)

      it("fails a copy that answers 200 with an error each time",
         function()
            assert(b:put(BUCKET, "c.txt", "c", {}))
            for _ = 1, 4 do fake:inject(errorIn200("SlowDown")) end
            failure("Throttled",
                    b:copy(BUCKET, "c.txt", BUCKET, "c2.txt"))
      end)

      it("fails a part whose answer has no ETag", function()
         local h = assert(b:mpCreate(BUCKET, "mp.bin", {}))
         fake:inject(function() return 200, {}, "" end)
         local info = failure("Server", b:mpPart(h, 1, "data"))
         assert.are.equal("BadResponse", info.code)
         assert.is_nil(next(h.etags))
         assert.is_true(b:mpAbort(h))
      end)

      it("passes failures of the transport on, masked", function()
         b.http.retries = 0               -- one attempt
         fake:inject(function()
               return errors.fail("connect failed: " .. SECRET,
                                  { provider = "s3", kind = "Transport",
                                    code = "COULDNT_CONNECT" })
         end)
         local _, msg = failure("Transport", b:get(BUCKET, "t.txt"))
         assert.is_nil(msg:find(SECRET, 1, true))
      end)

      it("masks the secret in messages of the service", function()
         fake:inject(function()
               return fake:error(403, "AccessDenied", "denied for "
                                    .. SECRET)
         end)
         local _, msg = failure("AccessDenied", b:get(BUCKET, "x"))
         assert.is_nil(msg:find(SECRET, 1, true))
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
      it("signs GET for the host only, with the expiry", function()
         assert(b:put(BUCKET, "p q.txt", "presigned", {}))
         local url = assert(b:presign(BUCKET, "p q.txt",
                                      { expires = 600, method = "GET" }))
         local scheme, host, path, qs = fakeS3.splitUrl(url)
         assert.are.equal("https", scheme)
         assert.are.equal("lcloud-test.s3.eu-central-1.amazonaws.com", host)
         assert.are.equal("/p%20q.txt", path)
         assert.is_truthy(qs:find("X-Amz-Expires=600", 1, true))
         assert.is_truthy(qs:find("X-Amz-SignedHeaders=host", 1, true))
         assert.is_nil(url:find(SECRET, 1, true))
         local status, _, body = fake:handle({ url = url })
         assert.are.equal(200, status)
         assert.are.equal("presigned", body)
         status = fake:handle({ method = "DELETE", url = url })
         assert.are.equal(403, status)
         assert.are.equal("presigned", b:get(BUCKET, "p q.txt"))
      end)

      it("gives a URL that AWS refuses with 403 once expired", function()
         -- a PUT through a URL is part of the contract
         assert(b:put(BUCKET, "e.txt", "e", {}))
         local url = assert(b:presign(BUCKET, "e.txt", { expires = 60 }))
         assert.are.equal(200, (fake:handle({ url = url })))
         fake.skew = 61
         local status, _, body = fake:handle({ url = url })
         assert.are.equal(403, status)
         assert.is_truthy(body:find("<Code>AccessDenied</Code>", 1, true))
         assert.is_truthy(body:find("Request has expired", 1, true))
      end)
   end)

   describe("a lost answer to the completion", function()
      local P1 = string.rep("a", 5 * 1024 * 1024)
      local P2 = "the last part"

      -- an upload of two parts, ready to complete
      local function upload(key)
         local h = assert(b:mpCreate(BUCKET, key, {}))
         assert(b:mpPart(h, 1, stream.stringSource(P1)))
         assert(b:mpPart(h, 2, P2))
         return h
      end

      -- the first completion goes through on the server, but what comes
      -- back is the answer to a repeat: NoSuchUpload; change(object)
      -- may alter the object before the answer
      local function finishedButLost(key, change)
         fake:inject(function(req, r)
               fake:route(r, req, r.body)
               if change then change(fake.buckets[BUCKET].objects[key]) end
               return fake:error(404, "NoSuchUpload", "The specified"
                                    .. " upload does not exist.")
         end)
      end

      local function heads()
         local n = 0
         for _, r in ipairs(fake.requests) do
            if r.method == "HEAD" then n = n + 1 end
         end
         return n
      end

      local function md5Hex(s) return crypto.hex(crypto.md5(s)) end
      local multipartEtag = crypto.hex(crypto.md5(
                                          crypto.md5(P1) .. crypto.md5(P2)))
         .. "-2"

      it("succeeds when the object of the parts is there", function()
         local h = upload("lost.bin")
         finishedButLost()
         local r = assert(b:mpComplete(h))
         assert.are.equal(multipartEtag, r.etag)
         assert.are.equal(1, heads())
         assert.are.equal(P1 .. P2, b:get(BUCKET, "lost.bin"))
      end)

      it("keeps NoSuchUpload when there is no object", function()
         local h = upload("gone.bin")
         fake:inject(function()
               return fake:error(404, "NoSuchUpload", "The specified"
                                    .. " upload does not exist.")
         end)
         local info = failure("NotFound", b:mpComplete(h))
         assert.are.equal("NoSuchUpload", info.code)
         assert.are.equal(1, heads())
      end)

      it("keeps NoSuchUpload when the size differs", function()
         local h = upload("size.bin")
         finishedButLost("size.bin", function(o) o.data = o.data .. "x" end)
         local info = failure("NotFound", b:mpComplete(h))
         assert.are.equal("NoSuchUpload", info.code)
      end)

      it("keeps NoSuchUpload when the ETag differs", function()
         local h = upload("etag.bin")
         -- someone else wrote the same size in one PUT
         finishedButLost("etag.bin", function(o) o.etag = md5Hex(P1 .. P2) end)
         local info = failure("NotFound", b:mpComplete(h))
         assert.are.equal("NoSuchUpload", info.code)
      end)

      it("goes by size and time without MD5 part ETags", function()
         local function kmsUpload(key, age)
            local h = upload(key)
            -- SSE-KMS: the part ETags are no MD5 of the data
            h.etags[1], h.etags[2] = '"kms-1"', '"kms-2"'
            fake:inject(function()
                  local u = next(fake.buckets[BUCKET].uploads)
                  fake.buckets[BUCKET].uploads[u] = nil
                  fake.buckets[BUCKET].objects[key] = {
                     data = P1 .. P2, etag = "opaque", metadata = {},
                     contentType = "application/octet-stream",
                     mtime = fake:now() - age }
                  return fake:error(404, "NoSuchUpload", "The specified"
                                       .. " upload does not exist.")
            end)
            return h
         end
         -- written before the upload started: not ours
         local info = failure("NotFound",
                              b:mpComplete(kmsUpload("old.bin", 120)))
         assert.are.equal("NoSuchUpload", info.code)
         -- written after the start
         local r = assert(b:mpComplete(kmsUpload("new.bin", 0)))
         assert.are.equal("opaque", r.etag)
      end)

      it("takes the start from the clock of the server", function()
         -- the clock of the server is an hour ahead of the local one
         fake.skew = 3600
         local h = upload("skew.bin")
         assert.is_true(h.started > os.time() + 3000)
         finishedButLost()
         assert(b:mpComplete(h))
      end)

      it("does not check when the completion fails otherwise",
         function()
            local h = upload("other.bin")
            fake:inject(function()
                  return fake:error(400, "InvalidPart", "One or more of"
                                       .. " the specified parts could not"
                                       .. " be found.")
            end)
            failure("Invalid", b:mpComplete(h))
            assert.are.equal(0, heads())
      end)
   end)

   describe("deleteTree", function()
      -- objects straight into the fake, without requests
      local function fill(keys)
         for _, key in ipairs(keys) do
            fake.buckets[BUCKET].objects[key] = {
               data = "x", etag = crypto.hex(crypto.md5("x")),
               mtime = os.time(), contentType = "text/plain",
               metadata = {} }
         end
      end

      local function posts()
         local out = {}
         for _, r in ipairs(fake.requests) do
            if r.method == "POST" and r.query.delete then
               out[#out + 1] = r
            end
         end
         return out
      end

      it("deletes in batches of at most 1000 keys", function()
         local keys = {}
         for i = 1, 2500 do keys[i] = string.format("t/%04d", i) end
         keys[#keys + 1] = "t/sub/a & <b>.txt"
         keys[#keys + 1] = "t/"
         fill(keys)
         fill({ "keep/t/1", "t.txt" })
         assert.is_true(b:deleteTree(BUCKET, "t/"))
         local p = posts()
         assert.are.equal(3, #p)
         for _, r in ipairs(p) do
            assert.is_true(r.idempotent)
            assert.is_string(r.headers["content-md5"])
            assert.is_truthy(r.body:find("<Quiet>true</Quiet>", 1, true))
         end
         local left = {}
         for key in pairs(fake.buckets[BUCKET].objects) do
            left[#left + 1] = key
         end
         table.sort(left)
         assert.are.same({ "keep/t/1", "t.txt" }, left)
      end)

      it("deletes a whole bucket with an empty prefix", function()
         fill({ "a", "b/c" })
         assert.is_true(b:deleteTree(BUCKET, ""))
         assert.is_nil(next(fake.buckets[BUCKET].objects))
      end)

      it("sends nothing to delete for an empty prefix", function()
         assert.is_true(b:deleteTree(BUCKET, "nothing/"))
         assert.are.equal(0, #posts())
      end)

      it("deletes a key that XML cannot carry on its own", function()
         fill({ "c/bell\7.txt", "c/plain.txt" })
         assert.is_true(b:deleteTree(BUCKET, "c/"))
         assert.is_nil(next(fake.buckets[BUCKET].objects))
         assert.are.equal(1, #posts())
         assert.is_falsy(posts()[1].body:find("bell", 1, true))
      end)

      it("names the keys that were not deleted", function()
         fill({ "f/a", "f/b", "f/c" })
         fake.deleteErrors = { ["f/b"] = "AccessDenied" }
         local info, msg = failure("AccessDenied", b:deleteTree(BUCKET, "f/"))
         assert.are.equal("AccessDenied", info.code)
         assert.is_truthy(msg:find("1 of 3", 1, true), msg)
         assert.is_truthy(msg:find("f/b", 1, true), msg)
         assert.are.same({ { key = "f/b", code = "AccessDenied",
                             message = "message of AccessDenied" } },
                         info.failed)
         assert.is_nil(fake.buckets[BUCKET].objects["f/a"])
         assert.is_table(fake.buckets[BUCKET].objects["f/b"])
      end)

      it("counts a key that is gone already as deleted", function()
         fill({ "g/a", "g/b" })
         fake.deleteErrors = { ["g/b"] = "NoSuchKey" }
         assert.is_true(b:deleteTree(BUCKET, "g/"))
      end)

      it("passes a failure of the listing on", function()
         failure("NotFound", b:deleteTree("no-bucket", "x/"))
      end)

      it("serves fs:rm with recursive", function()
         fill({ "api/a", "api/b/c" })
         withHttp(fake.http, function()
               local fs = require("lcloud").new()
               assert(fs:auth("s3", awsCfg()))
               assert.is_true(fs:rm("s3://" .. BUCKET .. "/api",
                                    { recursive = true }))
         end)
         assert.is_nil(next(fake.buckets[BUCKET].objects))
         assert.are.equal(1, #posts())
      end)

      it("refuses a prefix without a trailing slash", function()
         assert.has_error(function() b:deleteTree(BUCKET, "t") end,
                          "s3: deleteTree needs a prefix ending in '/'")
      end)
   end)

   describe("an error raised in a progress function of fs", function()
      local lcloud = require("lcloud")
      local fs

      before_each(function()
         -- parts of 4 bytes, so that 10 bytes go up in three parts
         b.limits.minPart, b.limits.maxSinglePut = 4, 8
         fs = lcloud.new({ chunkSize = 4 })
         fs.backends.s3 = b
         -- a clock that runs fast, so that every call of progress comes
         -- through and the error comes from inside the backend
         local t = 0
         stub(util, "now", function() t = t + 1; return t end)
      end)

      after_each(function() util.now:revert() end)

      local function boom(done)
         if done > 4 then error("boom", 0) end
      end

      it("aborts the multipart upload", function()
         assert.has_error(function()
               fs:write("s3://" .. BUCKET .. "/m.bin", "0123456789",
                        { progress = boom })
         end, "boom")
         assert.is_nil(next(fake.buckets[BUCKET].uploads))
         assert.truthy(fake:last("DELETE").url:find("uploadId=", 1, true))
         assert.is_false(fs:exists("s3://" .. BUCKET .. "/m.bin"))
      end)

      it("reaches the caller of read", function()
         assert(b:put(BUCKET, "r.bin", "0123456789", {}))
         assert.has_error(function()
               fs:read("s3://" .. BUCKET .. "/r.bin", { progress = boom })
         end, "boom")
      end)
   end)

   describe("repeats through core.http", function()
      -- the clients of the fake are real ones (spec/support/fakeclient)

      it("repeats a GET after 503 and gets the object", function()
         assert(b:put(BUCKET, "r.txt", "again", {}))
         local before = #fake.requests
         fake:inject(function() return fake:error(503, "SlowDown", "slow") end)
         assert.are.equal("again", b:get(BUCKET, "r.txt"))
         assert.are.equal(before + 2, #fake.requests)
      end)

      it("repeats a put from a source that can go back", function()
         local before = #fake.requests
         fake:inject(function()
               return fake:error(500, "InternalError", "oops")
         end)
         assert(b:put(BUCKET, "s.txt", stream.stringSource("src"), {}))
         assert.are.equal(before + 2, #fake.requests)
         assert.are.equal("src", b:get(BUCKET, "s.txt"))
      end)

      it("does not repeat the start of a multipart upload", function()
         local before = #fake.requests
         fake:inject(function() return fake:error(503, "SlowDown", "slow") end)
         failure("Throttled", b:mpCreate(BUCKET, "m.bin", {}))
         assert.are.equal(before + 1, #fake.requests)
         assert.is_nil(next(fake.buckets[BUCKET].uploads))
      end)

      it("gives up after the retries of the client", function()
         local before = #fake.requests
         for _ = 1, 4 do
            fake:inject(function()
                  return fake:error(500, "InternalError", "oops")
            end)
         end
         failure("Server", b:get(BUCKET, "x.txt"))
         assert.are.equal(before + b.http.retries + 1, #fake.requests)
      end)

      it("refuses a header that would break the request", function()
         -- the check of core.http, below the API
         assert.has_error(function()
               b:put(BUCKET, "h.txt", "x",
                     { contentType = "text/plain\r\nX-Evil: 1" })
         end, "request header Content-Type has a CR, LF or NUL in its"
            .. " value")
      end)
   end)

   describe("a get that resumes", function()
      local data = "0123456789"

      before_each(function()
         assert(b:put(BUCKET, "v.txt", data, {}))
      end)

      -- the version from onMeta of a plain get
      local function versionOf(key)
         local version
         assert(b:get(BUCKET, key, { onMeta = function(m)
                                        version = m.version
                                        return true
         end }))
         return version
      end

      it("sends ifVersion as If-Match with quotes", function()
         local version = versionOf("v.txt")
         assert.are.equal(crypto.hex(crypto.md5(data)), version)
         assert.are.equal("3456789", b:get(BUCKET, "v.txt", {
                                              range = { 3 },
                                              ifVersion = version }))
         local h = fake:last("GET").headers
         assert.are.equal('"' .. version .. '"', h["if-match"])
         assert.are.equal("bytes=3-", h["range"])
      end)

      it("reports another version as Conflict with 412", function()
         local info = failure("Conflict", b:get(BUCKET, "v.txt", {
                                                   ifVersion = "abc" }))
         assert.are.equal(412, info.status)
         assert.are.equal("PreconditionFailed", info.code)
      end)

      it("refuses the whole object for a range before any byte",
         function()
            fake:inject(function()
                  return 200, { etag = '"x"', ["content-length"] = "10" },
                     data
            end)
            local sink, result = stream.collector()
            local r, msg, info = b:get(BUCKET, "v.txt", { sink = sink,
                                                          range = { 3 } })
            assert.is_nil(r)
            assert.are.equal("Server", info.kind)
            assert.are.equal("BadResponse", info.code)
            assert.is_false(info.retryable)
            assert.are.equal("s3: asked for bytes from 3, got status 200",
                             msg)
            assert.are.equal("", result())
      end)

      it("takes the whole object for bytes=0-, not for a part",
         function()
            -- RFC 9110 lets a server ignore Range; for {0} the whole
            -- object is just what was asked for
            for _ = 1, 2 do
               fake:inject(function()
                     return 200, { etag = '"x"', ["content-length"] = "10" },
                        data
               end)
            end
            assert.are.equal(data, b:get(BUCKET, "v.txt",
                                         { range = { 0 } }))
            local r, _, info = b:get(BUCKET, "v.txt", { range = { 0, 4 } })
            assert.is_nil(r)
            assert.are.equal("BadResponse", info.code)
      end)

      it("refuses a range that starts elsewhere", function()
         fake:inject(function()
               return 206, { etag = '"x"', ["content-length"] = "10",
                             ["content-range"] = "bytes 0-9/10" }, data
         end)
         local r, msg, info = b:get(BUCKET, "v.txt", { range = { 3 } })
         assert.is_nil(r)
         assert.are.equal("BadResponse", info.code)
         assert.are.equal("s3: asked for bytes from 3, got bytes from 0",
                          msg)
      end)

      it("gives no version for a weak ETag", function()
         fake:inject(function()
               return 200, { etag = 'W/"x"', ["content-length"] = "10" },
                  data
         end)
         local meta
         assert(b:get(BUCKET, "v.txt", { onMeta = function(m)
                                            meta = m
                                            return true
         end }))
         assert.are.same({ size = 10, first = 0 }, meta)
      end)

      it("waits before each resume, not before a start over",
         function()
            local fs = require("lcloud").new()
            fs.backends.s3 = b
            local sleeps = {}
            b.http.sleep = function(s) sleeps[#sleeps + 1] = s end
            -- two breaks: two waits, the second longer (0.25-0.5 s,
            -- then 0.5-1 s)
            fake:cut(3)
            fake:cut(3)
            assert.are.equal(data, fs:read("s3://" .. BUCKET .. "/v.txt"))
            assert.are.equal(2, #sleeps)
            assert.is_true(sleeps[1] >= 0.25 and sleeps[1] <= 0.5)
            assert.is_true(sleeps[2] >= 0.5 and sleeps[2] <= 1)
            -- a break, the object changes, the resume gets 412: one
            -- wait before the resume, none before the start over
            sleeps = {}
            fake:cut(3, function()
                  fake.buckets[BUCKET].objects["v.txt"].etag = "changed"
            end)
            assert.are.equal(data, fs:read("s3://" .. BUCKET .. "/v.txt"))
            assert.are.equal(1, #sleeps)
      end)

      it("resumes a download of fs with Range and If-Match", function()
         local lcloud = require("lcloud")
         local fs = lcloud.new()
         fs.backends.s3 = b
         fake:cut(4)
         local before = #fake.requests
         assert.are.equal(data, fs:read("s3://" .. BUCKET .. "/v.txt"))
         assert.are.equal(before + 2, #fake.requests)
         local h = fake.requests[before + 2].headers
         assert.are.equal("bytes=4-", h["range"])
         assert.are.equal('"' .. crypto.hex(crypto.md5(data)) .. '"',
                          h["if-match"])
      end)
   end)

   describe("misuse", function()
      it("refuses bad names, sources, ranges, handles and options",
         function()
            assert.has_error(function() b:head(nil, "k") end,
                             "s3: bucket must be a non-empty string")
            assert.has_error(function()
                  b:get(BUCKET, "k", { ifVersion = "" })
            end, "s3: ifVersion must be a non-empty string")
            assert.has_error(function()
                  b:get(BUCKET, "k", { onMeta = true })
            end, "s3: onMeta must be a function")
            assert.has_error(function() b:head(BUCKET, nil) end,
                             "s3: key must be a non-empty string")
            assert.has_error(function() b:put(BUCKET, "k", 42, {}) end,
                             "s3: source must be a string or have read()"
                                .. " and size")
            assert.has_error(function() b:get(BUCKET, {}, {}) end,
                             "s3: key must be a non-empty string")
            local range = "s3: range must be {first[, last]} with 0 <= first"
               .. " <= last"
            for _, r in ipairs({ { -1 }, { 2, 1 }, { 1.5 }, { 0, "9" } }) do
               assert.has_error(function()
                     b:get(BUCKET, "k", { range = r })
               end, range)
            end
            for _, n in ipairs({ 0, 1.5, "2" }) do
               assert.has_error(function()
                     b:list(BUCKET, "", { maxKeys = n })
               end, "s3: maxKeys must be a positive integer")
            end
            for _, h in ipairs({ "id", {}, { id = 1, etags = {} } }) do
               assert.has_error(function() b:mpAbort(h) end,
                                "s3: not an upload handle")
            end
            local h = { bucket = BUCKET, key = "k", id = "u", etags = {} }
            for _, n in ipairs({ 0, 10001, 1.5 }) do
               assert.has_error(function() b:mpPart(h, n, "x") end,
                                "s3: part number must be an integer from 1"
                                   .. " to 10000")
            end
            assert.has_error(function()
                  b:presign(BUCKET, "k", { method = "DELETE" })
            end, 's3: method must be "GET" or "PUT"')
            for _, e in ipairs({ 0, 7 * 24 * 3600 + 1, 1.5 }) do
               assert.has_error(function()
                     b:presign(BUCKET, "k", { expires = e })
               end, "s3: expires must be an integer from 1 to 604800")
            end
            assert.are.equal(0, #fake.requests)
      end)

      it("refuses a bucket name that would change the host", function()
         -- vhost style: "evil.example#.s3..." would go to evil.example
         local n = #fake.requests
         for _, bucket in ipairs({ "evil.example#", "a?b", "u@h", "h:1",
                                   "a b", "a%2Fb" }) do
            local ok, err = pcall(b.head, b, bucket, "k")
            assert.is_false(ok)
            assert.is_truthy(tostring(err):find("bucket name", 1, true),
                             err)
            assert.has_error(function() b:presign(bucket, "k", {}) end,
                             "s3: bucket name '" .. bucket .. "' has a"
                                .. " character other than A-Z, a-z, 0-9,"
                                .. " '.', '_' or '-'")
         end
         assert.are.equal(n, #fake.requests)
         -- GCS allows "_", S3 allows upper case in old buckets
         assert.has_no_error(function() b:head("a_b.C-1", "k") end)
      end)

      it("refuses an unknown field of cfg", function()
         assert.has_error(function()
               load(fake.http, awsCfg({ regoin = "eu-west-1" }))
         end, "s3: unknown field cfg.regoin")
         -- the fields of the environment stay valid
         assert.is_table(load(fake.http, awsCfg({
                                 sessionToken = TOKEN, urlStyle = "path",
                                 endpoint = "http://127.0.0.1:9" })))
      end)
   end)
end)

----------------------------------------------------------------------

local live = util.var("LCLOUD_TEST_LIVE") == "1"
local liveBucket = util.var("AWS_TEST_S3_BUCKET")
   or (util.var("AWS_TEST_S3_URL") or ""):match("^s3://([^/]+)")
if live and liveBucket then
   require("spec.contract")({
      name = "s3 against AWS, bucket " .. liveBucket,
      provider = "s3",
      uploads = true,
      bucket = liveBucket,
      new = function()
         return (load(require("lcloud.core.http"), nil))
      end,
   })
else
   describe("s3 against AWS", function()
      pending("set LCLOUD_TEST_LIVE=1 and AWS_TEST_S3_URL")
   end)
end
