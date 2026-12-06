local util = require("lcloud.core.util")

describe("core.util", function()
   it("encodes URIs as AWS and Azure sign them", function()
      assert.are.equal("dir/a%20b%2B%C3%A4~.txt",
                       util.uriEncode("dir/a b+ä~.txt", true))
      assert.are.equal("dir%2Fa", util.uriEncode("dir/a"))
      assert.are.equal("A-Z_a.z~09", util.uriEncode("A-Z_a.z~09"))
      assert.are.equal("dir/a b+ä", util.uriDecode("dir/a%20b%2B%C3%A4"))
   end)

   it("builds sorted query strings", function()
      assert.are.equal("lifecycle=", util.queryString({ lifecycle = "" }))
      assert.are.equal("max-keys=2&prefix=J",
                       util.queryString({ prefix = "J", ["max-keys"] = 2 }))
      assert.are.equal("a=&b=x%2Fy",
                       util.queryString({ b = "x/y", a = true }))
      assert.are.equal("", util.queryString({}))
   end)

   it("formats times in UTC", function()
      local t = util.timegm(2013, 5, 24)
      assert.are.equal(1369353600, t)
      assert.are.equal("20130524T000000Z", util.amzDate(t))
      assert.are.equal("2013-05-24T00:00:00Z", util.isoDate(t))
      local t2 = util.timegm(2025, 12, 5, 12, 0, 0)
      assert.are.equal("Fri, 05 Dec 2025 12:00:00 GMT", util.httpDate(t2))
   end)

   it("parses HTTP and ISO dates", function()
      local t = util.timegm(2025, 12, 5, 12, 0, 0)
      assert.are.equal(t, util.parseHttpDate("Fri, 05 Dec 2025 12:00:00 GMT"))
      assert.are.equal(t, util.parseIsoDate("2025-12-05T12:00:00Z"))
      assert.are.equal(t, util.parseIsoDate("2025-12-05T12:00:00.123Z"))
      assert.are.equal(t, util.parseIsoDate("2025-12-05T13:00:00+01:00"))
      assert.is_nil(util.parseIsoDate("yesterday"))
      assert.is_nil(util.parseHttpDate("soon"))
   end)

   it("agrees with os.time for UTC dates", function()
      local now = os.time()
      local d = os.date("!*t", now)
      assert.are.equal(now, util.timegm(d.year, d.month, d.day, d.hour,
                                        d.min, d.sec))
      assert.are.equal(0, util.timegm(1970, 1, 1))
      assert.are.equal(951782400, util.timegm(2000, 2, 29))
   end)

   it("has a clock and sleeps", function()
      local t0 = util.now()
      util.sleep(0.05)
      assert.is_true(util.now() >= t0)
      util.sleep(0)
   end)

   it("reads the environment", function()
      assert.is_nil(util.var("LCLOUD_SURELY_UNSET_VARIABLE"))
   end)
end)
