local crypto = require("lcloud.core.crypto")

describe("core.crypto", function()
   it("hashes", function()
      assert.are.equal("e3b0c44298fc1c149afbf4c8996fb92427ae41e4"
                          .. "649b934ca495991b7852b855",
                       crypto.sha256Hex(""))
      assert.are.equal("900150983cd24fb0d6963f7d28e17f72",
                       crypto.hex(crypto.md5("abc")))
      assert.are.equal(32, #crypto.sha256("abc"))
   end)

   it("computes HMAC-SHA256 (RFC 4231, case 2)", function()
      assert.are.equal("5bdcc146bf60754e6a042426089575c7"
                          .. "5a003f089d2739839dec58b964ec3843",
                       crypto.hex(crypto.hmac("Jefe",
                                              "what do ya want for nothing?")))
   end)

   it("encodes Base64 and hex", function()
      assert.are.equal("bGNsb3VkAP8=", crypto.base64("lcloud\0\255"))
      assert.are.equal("lcloud\0\255", crypto.unbase64("bGNsb3VkAP8="))
      assert.are.equal("", crypto.base64(""))
      assert.are.equal("", crypto.unbase64(""))
      local long = string.rep("x", 200)
      assert.is_nil(crypto.base64(long):find("\n"))
      assert.are.equal(long, crypto.unbase64(crypto.base64(long)))
      assert.are.equal("\1\171", crypto.unhex("01ab"))
   end)

   it("digests incrementally", function()
      local d = crypto.newDigest()
      d:update("a"); d:update("bc")
      assert.are.equal(crypto.sha256("abc"), d:final())
      local m = crypto.newDigest("md5")
      m:update("abc")
      assert.are.equal(crypto.md5("abc"), m:final())
   end)

   it("makes random bytes", function()
      assert.are.equal(16, #crypto.random(16))
      assert.are_not.equal(crypto.random(16), crypto.random(16))
   end)
end)
