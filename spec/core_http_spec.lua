-- core.http against the local test server in spec/support/server.lua,
-- which needs luv.

local http = require("lcloud.core.http")
local stream = require("lcloud.core.stream")

local okLuv = pcall(require, "luv")

-- http.caBundle reads the environment through util.var; the tests
-- replace that, since OneLuaPro sets CURL_CA_INFO
describe("core.http CA bundle", function()
   local util = require("lcloud.core.util")
   local env

   before_each(function()
      env = {}
      stub(util, "var", function(name) return env[name] end)
   end)

   after_each(function() util.var:revert() end)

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
      -- the variables are empty here, so curl and the system decide
      local ca, used = http.caBundle()
      local function readable(p)
         local f = io.open(p, "rb")
         if f then f:close() end
         return f ~= nil
      end
      if package.config:sub(1, 1) == "\\" then
         assert.is_nil(ca)
         assert.is_nil(used)
      elseif ca then
         -- a bundle of the system, from the list
         local listed = false
         for _, f in ipairs(http.caFiles) do
            if f == ca then listed = true end
         end
         assert.is_true(listed, ca)
         assert.is_true(readable(ca), ca)
      elseif used then
         -- curl's own bundle, which exists
         assert.is_true(readable(used), used)
      end
   end)
end)

describe("core.http without a server", function()
   it("refuses CR, LF and NUL in headers", function()
      local c = http.new({ provider = "test" })
      local function send(h)
         c:request({ url = "http://127.0.0.1:9/", headers = h })
      end
      local value = "request header X-A has a CR, LF or NUL in its value"
      for _, v in ipairs({ "a\r\nX-B: b", "a\n", "a\0b" }) do
         assert.has_error(function() send({ ["X-A"] = v }) end, value)
      end
      assert.has_error(function() send({ ["X-A\r\nX-B"] = "b" }) end,
                       'request header name "X-A\\13\\\nX-B" is not a'
                          .. " valid name")
      assert.has_error(function() send({ ["X A"] = "b" }) end,
                       'request header name "X A" is not a valid name')
      assert.has_error(function() send({ ["X-A:"] = "b" }) end,
                       'request header name "X-A:" is not a valid name')
      assert.has_error(function() send({ [""] = "b" }) end,
                       'request header name "" is not a valid name')
   end)

   it("refuses a body that is not a string", function()
      local c = http.new({ provider = "test" })
      assert.has_error(function()
            c:request({ url = "http://127.0.0.1:9/", body = 42 })
      end, "request body must be a string")
   end)

   describe("delay", function()
      local c

      before_each(function()
         c = http.new({ provider = "test", maxDelay = 4 })
      end)

      it("doubles from 0.5 s, half of it random, up to maxDelay",
         function()
            for n, full in ipairs({ 0.5, 1, 2, 4, 4, 4 }) do
               for _ = 1, 20 do
                  local d = c:delay(n)
                  assert.is_true(d >= full / 2 and d <= full,
                                 n .. ": " .. d)
               end
            end
      end)

      it("honors Retry-After in seconds, up to maxDelay", function()
         assert.are.equal(3, c:delay(1, { ["retry-after"] = "3" }))
         assert.are.equal(4, c:delay(1, { ["retry-after"] = "120" }))
         assert.are.equal(0, c:delay(5, { ["retry-after"] = "0" }))
      end)

      it("honors Retry-After as an HTTP date", function()
         local util = require("lcloud.core.util")
         local d = c:delay(1, { ["retry-after"] =
                                   util.httpDate(os.time() + 2) })
         -- a second may pass between the two clocks
         assert.is_true(d >= 1 and d <= 2, d)
         -- a date in the past means now, a far one maxDelay
         assert.are.equal(0, c:delay(1, { ["retry-after"] =
                                             util.httpDate(os.time() - 60) }))
         assert.are.equal(4, c:delay(1, { ["retry-after"] =
                                             util.httpDate(os.time() + 600) }))
         -- anything else counts as no header
         local g = c:delay(1, { ["retry-after"] = "soon" })
         assert.is_true(g >= 0.25 and g <= 0.5, g)
      end)
   end)
end)

if not okLuv then
   describe("core.http", function()
      pending("needs luv for the local test server")
   end)
   return
end

local testserver = require("spec.support.testserver")

describe("the test server", function()
   local luv = require("luv")
   local util = require("lcloud.core.util")
   local files = require("spec.support.files")
   local exepath = luv.exepath
   local env

   before_each(function()
      env = {}
      stub(util, "var", function(name) return env[name] end)
   end)

   after_each(function()
      luv.exepath = exepath
      util.var:revert()
   end)

   it("runs in lua, not in the busted launcher", function()
      -- the launcher busted.exe of OneLuaPro is what luv.exepath names
      -- there; lua.exe (Windows) or lua next to it takes its place
      local windows = package.config:sub(1, 1) == "\\"
      local dir = files.tmpFile():match("^(.*)[/\\]")
      local lua = dir .. (windows and "/lua.exe" or "/lua")
      local f = assert(io.open(lua, "wb"))
      f:close()
      luv.exepath = function() return dir .. "/busted.exe" end
      local ok, got = pcall(testserver.interpreter)
      os.remove(lua)
      assert(ok, got)
      assert.are.equal(lua, got)
      -- a Lua interpreter stays itself
      for _, name in ipairs({ "lua", "lua.exe", "lua5.4", "LUA54.EXE" }) do
         luv.exepath = function() return dir .. "/" .. name end
         assert.are.equal(dir .. "/" .. name, testserver.interpreter())
      end
      -- without lua next to the launcher, a message that says what
      -- to do
      luv.exepath = function() return dir .. "/busted.exe" end
      assert.has_error(function() testserver.interpreter() end,
                       "no Lua interpreter for the test server next to "
                          .. dir .. "/busted.exe; set LCLOUD_TEST_LUA")
      -- LCLOUD_TEST_LUA wins
      env.LCLOUD_TEST_LUA = "C:\\x\\lua.exe"
      assert.are.equal("C:\\x\\lua.exe", testserver.interpreter())
   end)
end)

describe("core.http", function()
   local proc, base, client, sleeps

   setup(function()
      proc, base = testserver.start()
   end)

   teardown(function()
      testserver.stop(proc, base)
   end)

   before_each(function()
      sleeps = {}
      -- on a busy computer the server may need seconds to answer; a
      -- test that waits for a timeout makes a client of its own
      client = http.new({ provider = "test", timeout = 10,
                          sleep = function(s) sleeps[#sleeps + 1] = s end })
   end)

   after_each(function() client:close() end)

   -- a port that was free a moment ago, so that nothing answers there
   local function closedPort()
      local luv = require("luv")
      local tcp = luv.new_tcp()
      assert(tcp:bind("127.0.0.1", 0))
      local port = tcp:getsockname().port
      tcp:close()
      luv.run("nowait")
      return port
   end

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
      assert.are.equal(200, status, headers)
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

   it("joins repeated header lines with a comma", function()
      local status, headers = client:request({ url = base .. "/twice" })
      assert.are.equal(200, status)
      assert.are.equal("a, b", headers["x-multi"])
   end)

   it("keeps only the last of several responses", function()
      -- as after the CONNECT of a proxy: a first response, then the
      -- real one
      local status, headers, body = client:request({
            url = base .. "/interim" })
      assert.are.equal(201, status)
      assert.are.equal("final", body)
      assert.are.equal("yes", headers["x-final"])
      assert.is_nil(headers["x-interim"])
   end)

   it("reports the progress of an upload", function()
      local data = string.rep("u", 300000)
      local seen = {}
      local status = client:request({
            method = "PUT", url = base .. "/echo",
            source = stream.stringSource(data),
            progress = function(done, total)
               seen[#seen + 1] = { done, total }
            end })
      assert.are.equal(200, status)
      assert.is_true(#seen > 0)
      assert.are.same({ #data, #data }, seen[#seen])
      for i = 2, #seen do
         assert.is_true(seen[i][1] >= seen[i - 1][1])
      end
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
      end, "request budget must be {left = <integer>}")
   end)

   it("does not repeat with a source that cannot rewind", function()
      local src = stream.stringSource("x")
      src.rewind = nil
      local status = client:request({ method = "PUT",
                                      url = base .. "/flaky/d/1",
                                      source = src, idempotent = true })
      assert.are.equal(503, status)
   end)

   it("reports a refused connection as Transport", function()
      -- Windows answers a closed port only after retrying the SYN for
      -- about 2 s, so the connect limit must be longer than that; one
      -- attempt only, the repeat has a test of its own
      local c = http.new({ provider = "test", timeout = 10, retries = 0,
                           sleep = function(s) sleeps[#sleeps + 1] = s end })
      local r, msg, info = c:request({
            url = "http://127.0.0.1:" .. closedPort() .. "/",
            idempotent = true })
      c:close()
      assert.is_nil(r)
      assert.is_string(msg)
      assert.are.equal("test", info.provider)
      assert.are.equal("Transport", info.kind)
      assert.is_true(info.retryable)
   end)

   it("does not repeat once bytes reached the sink", function()
      -- a repeat would write the first bytes into the sink again
      local c = http.new({ provider = "test", timeout = 1, retries = 2,
                           sleep = function(s) sleeps[#sleeps + 1] = s end })
      local got = {}
      local r, _, info = c:request({
            url = base .. "/stall", idempotent = true,
            sink = function(chunk) got[#got + 1] = chunk; return true end })
      c:close()
      assert.is_nil(r)
      assert.are.equal("Timeout", info.kind)
      assert.is_true(info.retryable)
      assert.are.equal("123", table.concat(got))
      assert.are.same({}, sleeps)
   end)

   it("does not repeat when the source cannot go back", function()
      -- rewind gives false, or nil and a message
      for _, case in ipairs({ { false }, {} }) do
         local back = case[1]
         local src = stream.stringSource("x")
         local calls = 0
         src.rewind = function()
            calls = calls + 1
            return back, "cannot seek"
         end
         local status = client:request({ method = "PUT",
                                         url = base .. "/flaky/r"
                                            .. tostring(back) .. "/1",
                                         source = src, idempotent = true })
         assert.are.equal(503, status)
         assert.are.equal(1, calls)
      end
      assert.are.same({}, sleeps)
   end)

   it("repeats after a transport error and then succeeds", function()
      -- the first attempt fails as a broken connection would
      local once, n = client.once, 0
      client.once = function(self, req)
         n = n + 1
         if n == 1 then
            return nil, "connection reset", require("lcloud.core.errors")
               .info({ provider = "test", kind = "Transport" })
         end
         return once(self, req)
      end
      local status, _, body = client:request({ url = base .. "/bytes/3",
                                               idempotent = true })
      client.once = nil
      assert.are.equal(200, status)
      assert.are.equal("012", body)
      assert.are.equal(2, n)
      assert.are.equal(1, #sleeps)
   end)

   -- the number of requests the test server got for an id of /cut
   local function hits(id)
      local _, _, body = client:request({ url = base .. "/hits/" .. id })
      return tonumber(body)
   end

   it("hands the headers of a success to onHeaders first", function()
      local events = {}
      local status = client:request({
            url = base .. "/cut/first", idempotent = true,
            onHeaders = function(st, h)
               events[#events + 1] = st .. " " .. tostring(h["etag"])
               return true
            end,
            sink = function(chunk)
               if #events == 1 then events[#events + 1] = "body" end
               events[#events + 1] = #chunk > 0
               return true
            end })
      assert.are.equal(200, status)
      assert.are.same({ '200 "cut-v1"', "body" },
                      { events[1], events[2] })
      -- also without a body, after the transfer
      events = {}
      status = client:request({
            url = base .. "/bytes/0", onHeaders = function(st)
               events[#events + 1] = st
               return true
            end })
      assert.are.equal(200, status)
      assert.are.same({ 200 }, events)
   end)

   it("stops before the first byte when onHeaders fails", function()
      local sunk = 0
      local r, msg, info = client:request({
            url = base .. "/cut/refused", idempotent = true,
            onHeaders = function()
               return nil, "not the range", { provider = "test",
                                              kind = "Server",
                                              code = "BadResponse",
                                              retryable = false }
            end,
            sink = function(chunk) sunk = sunk + #chunk; return true end })
      assert.is_nil(r)
      assert.are.equal("not the range", msg)
      assert.are.equal("BadResponse", info.code)
      assert.are.equal(0, sunk)
      assert.are.equal(1, hits("refused"))
      assert.are.same({}, sleeps)
   end)

   it("does not call onHeaders for an error status", function()
      local called = false
      local status = client:request({
            url = base .. "/status/404",
            onHeaders = function() called = true; return true end })
      assert.are.equal(404, status)
      assert.is_false(called)
   end)

   it("hands on every byte before a break and does not repeat",
      function()
         -- the connection closes after 50000 of 100000 bytes; curl
         -- passes all of them on before it reports the break (T7 of
         -- review 2)
         local got = {}
         local r, _, info = client:request({
               url = base .. "/cut/half?after=50000&times=5",
               idempotent = true,
               sink = function(chunk)
                  got[#got + 1] = chunk
                  return true
               end })
         assert.is_nil(r)
         assert.are.equal("Transport", info.kind)
         assert.are.equal("PARTIAL_FILE", info.code)
         assert.is_true(info.retryable)
         assert.are.equal(string.rep("0123456789", 5000),
                          table.concat(got))
         assert.are.equal(1, hits("half"))
         assert.are.same({}, sleeps)
   end)

   it("repeats a broken body that went to no sink", function()
      local status, _, body = client:request({
            url = base .. "/cut/nosink?after=10", idempotent = true })
      assert.are.equal(200, status)
      assert.are.equal(100000, #body)
      assert.are.equal(2, hits("nosink"))
   end)

   it("answers ranges and If-Match at /cut", function()
      local status, h, body = client:request({
            url = base .. "/cut/range",
            headers = { Range = "bytes=99990-", ["If-Match"] = '"cut-v1"' } })
      assert.are.equal(206, status)
      assert.are.equal("bytes 99990-99999/100000", h["content-range"])
      assert.are.equal("0123456789", body)
      status = client:request({
            url = base .. "/cut/range",
            headers = { Range = "bytes=10-", ["If-Match"] = '"other"' } })
      assert.are.equal(412, status)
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
      assert.has_error(function() client:request("http://x") end,
                       "request must be a table")
      assert.has_error(function() client:request({}) end,
                       "request needs a url")
      assert.has_error(function()
            client:request({ url = "http://x", body = "a",
                             source = stream.stringSource("b") })
      end, "request has both body and source")
      assert.has_error(function()
            client:request({ url = "http://x", source = {} })
      end, "request source needs read() and size")
      assert.has_error(function()
            client:request({ url = "http://x", onHeaders = true })
      end, "request onHeaders must be a function")
   end)

   it("reports a bad CA bundle as Certificate", function()
      -- curl with OpenSSL (Linux, OneLuaPro) reads the bundle before
      -- the TLS handshake, so the plain test server is enough; other
      -- TLS backends of curl may fail differently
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

   it("asks curl for no signals", function()
      -- a wrapper around the real handle records setopt_nosignal
      local seen
      local handle = client.handle
      client.handle = function(self)
         local e = handle(self)
         return setmetatable({}, { __index = function(_, k)
                                     return function(_, ...)
                                        if k == "setopt_nosignal" then
                                           seen = ...
                                        end
                                        return e[k](e, ...)
                                     end
         end })
      end
      local status = client:request({ url = base .. "/bytes/3" })
      client.handle = nil
      assert.are.equal(200, status)
      assert.is_true(seen)
   end)

   it("has a shared default client", function()
      local status, _, body = http.request({ url = base .. "/bytes/3" })
      assert.are.equal(200, status)
      assert.are.equal("012", body)
   end)
end)
