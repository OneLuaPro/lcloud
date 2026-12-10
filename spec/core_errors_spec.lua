local errors = require("lcloud.core.errors")

describe("core.errors", function()
   it("makes info tables with the default for retryable", function()
      local info = errors.info({ provider = "s3", kind = "Throttled",
                                 code = "SlowDown", status = 503 })
      assert.is_true(info.retryable)
      assert.are.equal("SlowDown", info.code)
      info = errors.info({ provider = "s3", kind = "Server",
                           retryable = false })
      assert.is_false(info.retryable)
   end)

   it("refuses unknown kinds and a missing provider", function()
      assert.has_error(function()
            errors.info({ provider = "s3", kind = "Oops" })
      end, "unknown error kind 'Oops'")
      assert.has_error(function() errors.info({ kind = "NotFound" }) end,
                       "error info needs a provider")
   end)

   it("returns failures", function()
      local r, msg, info = errors.fail("gone", { provider = "azure",
                                                 kind = "NotFound" })
      assert.is_nil(r)
      assert.are.equal("gone", msg)
      assert.are.equal("NotFound", info.kind)
      assert.is_false(info.retryable)
      r, msg, info = errors.aborted("s3")
      assert.is_nil(r)
      assert.are.equal("aborted", msg)
      assert.are.equal("Aborted", info.kind)
   end)

   it("maps HTTP statuses", function()
      assert.are.equal("NotFound", errors.kindOfStatus(404))
      assert.are.equal("AccessDenied", errors.kindOfStatus(403))
      assert.are.equal("Auth", errors.kindOfStatus(401))
      assert.are.equal("Conflict", errors.kindOfStatus(412))
      assert.are.equal("Throttled", errors.kindOfStatus(503))
      assert.are.equal("Server", errors.kindOfStatus(500))
      assert.are.equal("Invalid", errors.kindOfStatus(400))
      assert.are.equal("Conflict", errors.kindOfStatus(409))
      assert.are.equal("Throttled", errors.kindOfStatus(429))
      assert.are.equal("Timeout", errors.kindOfStatus(408))
      assert.are.equal("Timeout", errors.kindOfStatus(504))
      assert.are.equal("Server", errors.kindOfStatus(502))
      for _, s in ipairs({ 408, 429, 500, 502, 503, 504 }) do
         assert.is_true(errors.isRetryableStatus(s), s)
      end
      for _, s in ipairs({ 200, 400, 401, 403, 404, 409, 412, 501 }) do
         assert.is_false(errors.isRetryableStatus(s), s)
      end
   end)

   it("maps curl errors", function()
      local _, msg, info = errors.fromCurl(
         "[CURL-EASY][OPERATION_TIMEDOUT] Timeout was reached (28)", "s3")
      assert.are.equal("Timeout", info.kind)
      assert.are.equal("OPERATION_TIMEDOUT", info.code)
      assert.is_true(info.retryable)
      assert.is_string(msg)
      _, _, info = errors.fromCurl(
         "[CURL-EASY][COULDNT_CONNECT] Couldn't connect (7)", "s3")
      assert.are.equal("Transport", info.kind)
      assert.is_true(info.retryable)
      _, msg, info = errors.fromCurl(
         "[CURL-EASY][ABORTED_BY_CALLBACK] aborted (42)", "azure")
      assert.are.equal("aborted", msg)
      assert.are.equal("Aborted", info.kind)
      _, _, info = errors.fromCurl(
         "[CURL-EASY][PEER_FAILED_VERIFICATION] bad cert (60)", "s3")
      assert.are.equal("Certificate", info.kind)
      assert.are.equal("PEER_FAILED_VERIFICATION", info.code)
      assert.is_false(info.retryable)
   end)

   it("maps the error objects of Lua-cURLv3 and more names", function()
      local err = { name = function() return "OPERATION_TIMEDOUT" end,
                    msg = function() return "Timeout was reached" end }
      local r, msg, info = errors.fromCurl(err, "s3")
      assert.is_nil(r)
      assert.are.equal("Timeout was reached", msg)
      assert.are.equal("Timeout", info.kind)
      assert.are.equal("OPERATION_TIMEDOUT", info.code)
      -- a failed write into the sink is not repeated
      info = select(3, errors.fromCurl(
         "[CURL-EASY][WRITE_ERROR] Failed writing (23)", "s3"))
      assert.are.equal("Transport", info.kind)
      assert.is_false(info.retryable)
      info = select(3, errors.fromCurl(
         "[CURL-EASY][URL_MALFORMAT] bad URL (3)", "s3"))
      assert.are.equal("Invalid", info.kind)
      assert.is_false(info.retryable)
      -- an unknown name or none at all: Transport, repeated
      info = select(3, errors.fromCurl("something odd", "s3"))
      assert.are.equal("Transport", info.kind)
      assert.is_nil(info.code)
      assert.is_true(info.retryable)
   end)

   it("maps every certificate error of curl to Certificate", function()
      for _, name in ipairs({ "PEER_FAILED_VERIFICATION", "SSL_CACERT",
                              "SSL_CACERT_BADFILE", "SSL_CERTPROBLEM",
                              "SSL_ISSUER_ERROR", "SSL_CRL_BADFILE" }) do
         local _, _, info = errors.fromCurl(
            "[CURL-EASY][" .. name .. "] certificate (1)", "gcs")
         assert.are.equal("Certificate", info.kind, name)
         assert.are.equal(name, info.code)
         assert.is_false(info.retryable)
      end
      -- other TLS failures stay Transport and are repeated
      local _, _, info = errors.fromCurl(
         "[CURL-EASY][SSL_CONNECT_ERROR] handshake (35)", "s3")
      assert.are.equal("Transport", info.kind)
      assert.is_true(info.retryable)
   end)

   it("masks secrets", function()
      local m = errors.newMasker()
      m:add("wJalrXUtnFEMI/K7MDENG")
      m:add("abc")                     -- too short to be a secret
      assert.are.equal("key *** used", m:mask("key wJalrXUtnFEMI/K7MDENG used"))
      assert.are.equal("abc", m:mask("abc"))
      assert.are.equal("https://h/o?X-Amz-Signature=***&x=1",
                       m:mask("https://h/o?X-Amz-Signature=aeeed9bb&x=1"))
      assert.are.equal("https://h/o?sv=1&sig=***",
                       m:mask("https://h/o?sv=1&sig=3Lz%2BhQu8%3D"))
      assert.are.equal("Authorization: Bearer ***",
                       m:mask("Authorization: Bearer eyJ0eXAi.abc-def"))
      assert.are.equal("SharedKey acc:***",
                       m:mask("SharedKey acc:Z80W8dVcapiwoeM62C+/="))
   end)

   it("masks a secret that contains another one whole", function()
      local m = errors.newMasker()
      -- added short first: the longer one must still go as a whole
      m:add("token")
      m:add("session-token-value")
      assert.are.equal("a *** and a ***",
                       m:mask("a session-token-value and a token"))
      assert.are.equal("******", m:mask("tokentoken"))
   end)

   it("masks secrets that overlap in the text as one", function()
      for _, order in ipairs({ { "abcdefgh", "efghijkl" },
                               { "efghijkl", "abcdefgh" } }) do
         local m = errors.newMasker()
         m:add(order[1])
         m:add(order[2])
         assert.are.equal("x *** y", m:mask("x abcdefghijkl y"))
         assert.are.equal("*** and ***",
                          m:mask("abcdefgh and efghijkl"))
      end
      -- a secret that overlaps itself
      local m = errors.newMasker()
      m:add("aaaa")
      assert.are.equal("<***>", m:mask("<aaaaaa>"))
   end)
end)
