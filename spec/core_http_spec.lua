-- core.http against the local test server in spec/support/server.lua,
-- which needs luv.

local http = require("lcloud.core.http")
local stream = require("lcloud.core.stream")

local okLuv, luv = pcall(require, "luv")

-- http.caBundle reads the environment through util.var; the tests
-- replace that, since OneLuaPro sets CURL_CA_INFO
describe("core.http CA bundle", function()
   local util = require("lcloud.core.util")
   local realVar, env

   before_each(function()
      env = {}
      realVar = util.var
      util.var = function(name) return env[name] end
   end)

   after_each(function() util.var = realVar end)

   -- what curl and the system report: `files` exist, nothing else
   local function probe(t)
      local files = {}
      for _, f in ipairs(t.files or {}) do files[f] = true end
      return { windows = t.windows, cainfo = t.cainfo, capath = t.capath,
               exists = function(p) return files[p] == true end }
   end

   local debian = "/etc/ssl/certs/ca-certificates.crt"
   local fedora = "/etc/pki/tls/certs/ca-bundle.crt"

   it("prefers caInfo, then CURL_CA_INFO, then CURL_CA_BUNDLE", function()
      env.CURL_CA_INFO = "C:/OneLuaPro/ca.pem"
      env.CURL_CA_BUNDLE = "/b.pem"
      local p = probe({ files = { debian } })
      assert.are.equal("/mine.pem", http.caBundle("/mine.pem", p))
      assert.are.equal("C:/OneLuaPro/ca.pem", http.caBundle(nil, p))
      env.CURL_CA_INFO = nil
      assert.are.equal("/b.pem", http.caBundle(nil, p))
   end)

   it("leaves curl alone when its own bundle exists", function()
      -- the second result names curl's bundle for messages
      local ca, used = http.caBundle(nil, probe({
         cainfo = debian, capath = "/etc/ssl/certs",
         files = { debian, "/etc/ssl/certs", fedora } }))
      assert.is_nil(ca)
      assert.are.equal(debian, used)
      ca, used = http.caBundle(nil, probe({
         capath = "/etc/ssl/certs", files = { "/etc/ssl/certs", fedora } }))
      assert.is_nil(ca)
      assert.are.equal("/etc/ssl/certs", used)
   end)

   it("falls back to the bundle of the system", function()
      -- curl knows no bundle
      assert.are.equal(fedora, http.caBundle(nil, probe({
         files = { fedora } })))
      -- curl was built for another system
      assert.are.equal(debian, http.caBundle(nil, probe({
         cainfo = fedora, files = { debian, "/etc/ssl/cert.pem" } })))
      assert.are.equal("/etc/ssl/cert.pem", http.caBundle(nil, probe({
         cainfo = "", files = { "/etc/ssl/cert.pem" } })))
      assert.is_nil(http.caBundle(nil, probe({})))
      assert.is_nil(select(2, http.caBundle(nil, probe({}))))
   end)

   it("changes nothing on Windows", function()
      assert.is_nil(http.caBundle(nil, probe({
         windows = true, files = { debian } })))
      env.CURL_CA_INFO = "C:/OneLuaPro/ca.pem"
      assert.are.equal("C:/OneLuaPro/ca.pem", http.caBundle(nil, probe({
         windows = true })))
   end)

   it("asks curl when no probe is given", function()
      local ca = http.caBundle()
      assert.is_true(ca == nil or type(ca) == "string")
   end)
end)

local function startServer()
   local exe = luv.exepath()
   local cmd = string.format('"%s" "spec/support/server.lua"', exe)
   if package.config:sub(1, 1) == "\\" then cmd = '"' .. cmd .. '"' end
   local proc = assert(io.popen(cmd, "r"))
   local port = assert(tonumber(proc:read("l")), "server did not start")
   return proc, "http://127.0.0.1:" .. port
end

if not okLuv then
   describe("core.http", function()
      pending("needs luv for the local test server")
   end)
   return
end

describe("core.http", function()
   local proc, base, client, sleeps

   setup(function()
      proc, base = startServer()
   end)

   teardown(function()
      http.new():request({ url = base .. "/quit" })
      proc:close()
   end)

   before_each(function()
      sleeps = {}
      client = http.new({ provider = "test", timeout = 2,
                          sleep = function(s) sleeps[#sleeps + 1] = s end })
   end)

   after_each(function() client:close() end)

   local function echo(req)
      req.url = base .. "/echo"
      local status, headers, body = client:request(req)
      assert.are.equal(200, status, headers)
      local method, head, reqBody = body:match("^(%u+)\n(.-)\n\n(.*)$")
      return method, head:lower(), reqBody
   end

   it("gets a body as a string with lower-case header names", function()
      local status, headers, body = client:request({ url = base
                                                        .. "/bytes/25" })
      assert.are.equal(200, status)
      assert.are.equal("0123456789012345678901234", body)
      assert.are.equal("25", headers["content-length"])
   end)

   it("sends headers as given and suppresses curl's own", function()
      local method, head = echo({ headers = { ["X-Amz-Date"] = "20130524",
                                              ["x-empty-skip"] = false } })
      assert.are.equal("GET", method)
      assert.truthy(head:find("x-amz-date: 20130524", 1, true))
      assert.falsy(head:find("x-empty-skip", 1, true))
      assert.falsy(head:find("accept:", 1, true))
      assert.falsy(head:find("expect:", 1, true))
      assert.falsy(head:find("content-type:", 1, true))
   end)

   it("sends bodies", function()
      local method, head, body = echo({ method = "PUT", body = "hello",
                                        headers = { ["Content-Type"] =
                                                       "text/plain" } })
      assert.are.equal("PUT", method)
      assert.are.equal("hello", body)
      assert.truthy(head:find("content-type: text/plain", 1, true))
      assert.truthy(head:find("content-length: 5", 1, true))

      method, head, body = echo({ method = "POST" })
      assert.are.equal("POST", method)
      assert.are.equal("", body)
      assert.truthy(head:find("content-length: 0", 1, true))
      assert.falsy(head:find("content-type:", 1, true))

      method = echo({ method = "DELETE" })
      assert.are.equal("DELETE", method)
   end)

   it("streams a source", function()
      local data = string.rep("abcdefghij", 100000)
      local method, head, body = echo({ method = "PUT",
                                        source = stream.stringSource(data) })
      assert.are.equal("PUT", method)
      assert.are.equal(#data, #body)
      assert.are.equal(data, body)
      assert.truthy(head:find("content-length: 1000000", 1, true))
      assert.falsy(head:find("expect:", 1, true))
   end)

   it("does HEAD", function()
      local status, headers, body = client:request({
            method = "HEAD", url = base .. "/bytes/7" })
      assert.are.equal(200, status)
      assert.are.equal("7", headers["content-length"])
      assert.are.equal("", body)
   end)

   it("sinks only a success", function()
      local sink, result = stream.collector()
      local status, _, body = client:request({ url = base .. "/bytes/12",
                                               sink = sink })
      assert.are.equal(200, status)
      assert.is_nil(body)
      assert.are.equal("012345678901", result())

      local wrote = false
      status, _, body = client:request({
            url = base .. "/status/404",
            sink = function() wrote = true end })
      assert.are.equal(404, status)
      assert.is_false(wrote)
      assert.truthy(body:find("Status404", 1, true))
   end)

   it("repeats idempotent requests on 503 and honors Retry-After",
      function()
         local status, headers, body = client:request({
               method = "PUT", url = base .. "/flaky/a/2",
               source = stream.stringSource("again"), idempotent = true })
         assert.are.equal(200, status)
         assert.are.equal("3", headers["x-attempts"])
         assert.are.equal("again", body)
         assert.are.same({ 0, 0 }, sleeps)
   end)

   it("does not repeat other requests", function()
      local status = client:request({ url = base .. "/flaky/b/1" })
      assert.are.equal(503, status)
      assert.are.same({}, sleeps)
   end)

   it("gives up after the retries", function()
      local status = client:request({ url = base .. "/flaky/c/10",
                                      idempotent = true })
      assert.are.equal(503, status)
      assert.are.equal(3, #sleeps)
   end)

   it("takes the repeats from a shared budget", function()
      local budget = { left = 3 }
      local status, headers = client:request({
            url = base .. "/flaky/budget1/2", idempotent = true,
            budget = budget })
      assert.are.equal(200, status)
      assert.are.equal("3", headers["x-attempts"])
      assert.are.equal(1, budget.left)
      -- the next request has one repeat left
      status = client:request({ url = base .. "/flaky/budget2/5",
                                idempotent = true, budget = budget })
      assert.are.equal(503, status)
      assert.are.equal(0, budget.left)
      assert.are.equal(3, #sleeps)
      assert.has_error(function()
            client:request({ url = base .. "/echo", budget = { left = "1" } })
      end)
   end)

   it("does not repeat with a source that cannot rewind", function()
      local src = stream.stringSource("x")
      src.rewind = nil
      local status = client:request({ method = "PUT",
                                      url = base .. "/flaky/d/1",
                                      source = src, idempotent = true })
      assert.are.equal(503, status)
   end)

   it("reports transport errors and repeats them", function()
      -- Windows answers a closed port only after retrying the SYN for
      -- about 2 s, so the connect limit must be longer than that
      local c = http.new({ provider = "test", timeout = 10, retries = 1,
                           sleep = function(s) sleeps[#sleeps + 1] = s end })
      local r, msg, info = c:request({ url = "http://127.0.0.1:1/",
                                       idempotent = true })
      c:close()
      assert.is_nil(r)
      assert.is_string(msg)
      assert.are.equal("test", info.provider)
      assert.are.equal("Transport", info.kind)
      assert.is_true(info.retryable)
      assert.are.equal(1, #sleeps)
   end)

   it("times out on a stalled transfer", function()
      local c = http.new({ provider = "test", timeout = 1, retries = 0 })
      local r, _, info = c:request({ url = base .. "/stall" })
      assert.is_nil(r)
      assert.are.equal("Timeout", info.kind)
      c:close()
   end)

   it("aborts through progress", function()
      local r, msg, info = client:request({
            url = base .. "/bytes/100000",
            progress = function() return false end, idempotent = true })
      assert.is_nil(r)
      assert.are.equal("aborted", msg)
      assert.are.equal("Aborted", info.kind)
      assert.are.same({}, sleeps)
   end)

   it("stops when the sink fails", function()
      local r, msg, info = client:request({
            url = base .. "/bytes/10",
            sink = function() return nil, "disk full" end })
      assert.is_nil(r)
      assert.are.equal("disk full", msg)
      assert.are.equal("WriteError", info.code)
      assert.are.equal("local", info.provider)
   end)

   it("stops when the source fails", function()
      local src = { size = 10, read = function() return nil, "bad disk" end }
      local r, msg, info = client:request({ method = "PUT",
                                            url = base .. "/echo",
                                            source = src })
      assert.is_nil(r)
      assert.are.equal("bad disk", msg)
      assert.are.equal("ReadError", info.code)
   end)

   it("sends dot segments of a path as they are", function()
      -- curl would turn /x/../echo into /echo; the server knows no
      -- route /x/../echo
      local status = client:request({ url = base .. "/x/../echo" })
      assert.are.equal(404, status)
      status = client:request({ url = base .. "/./echo" })
      assert.are.equal(404, status)
   end)

   it("refuses malformed requests", function()
      assert.has_error(function() client:request("http://x") end)
      assert.has_error(function() client:request({}) end)
      assert.has_error(function()
            client:request({ url = "http://x", body = "a",
                             source = stream.stringSource("b") })
      end)
      assert.has_error(function()
            client:request({ url = "http://x", source = {} })
      end)
   end)

   it("reports a bad CA bundle as Certificate", function()
      -- curl reads the bundle before the TLS handshake, so the plain
      -- test server is enough
      local ca = "no-such-dir/no-such-ca.pem"
      local c = http.new({ provider = "test", caInfo = ca, retries = 2,
                           sleep = function(s) sleeps[#sleeps + 1] = s end })
      local r, msg, info = c:request({
         url = base:gsub("^http:", "https:") .. "/bytes/3",
         idempotent = true })
      c:close()
      assert.is_nil(r)
      assert.are.equal("Certificate", info.kind)
      assert.are.equal("SSL_CACERT_BADFILE", info.code)
      assert.is_false(info.retryable)
      assert.are.equal(0, #sleeps)
      assert.is_truthy(msg:find(ca, 1, true))
   end)

   it("has a shared default client", function()
      local status, _, body = http.request({ url = base .. "/bytes/3" })
      assert.are.equal(200, status)
      assert.are.equal("012", body)
   end)
end)
