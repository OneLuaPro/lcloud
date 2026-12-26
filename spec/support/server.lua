-- A tiny HTTP server on luv for the tests of core.http. It binds to a
-- free port on 127.0.0.1, prints the port on stdout as soon as it
-- accepts connections and serves until it gets /quit.
--
-- Routes:
--   /echo            200; body: method, request head, blank line, body
--   /bytes/N         200 with N bytes
--   /chunked/N       200 with N bytes in chunks, without Content-Length
--   /status/CODE     CODE with an XML error document
--   /flaky/ID/N      503 with Retry-After: 0 for the first N requests
--                    of ID, then 200 with the request body
--   /stall           promises 10 bytes, sends 3, then nothing
--   /cut/ID?after=N  an object of 100000 bytes with an ETag; the first
--                    `times` requests of ID (default 1) break after N
--                    bytes of the body (the connection closes). It
--                    answers `Range: bytes=A-[B]` with 206 and
--                    `If-Match` with 412 when the ETag differs. More
--                    parameters: `norange=1` ignores Range (200),
--                    `noetag=1` sends no ETag, `change=1` gives a new
--                    object (other bytes, other ETag) from the second
--                    request of ID on
--   /hits/ID         200; the body is the number of requests of ID
--   /twice           200 with the header X-Multi twice
--   /interim         100 Continue with a header, then 200
--   /quit            200, then the server stops

local uv = require("luv")

local server = uv.new_tcp()
assert(server:bind("127.0.0.1", 0))

local counters = {}
local stalled = {}

local function respond(client, status, body, extra, isHead)
   local head = string.format("HTTP/1.1 %d X\r\nContent-Length: %d\r\n%s\r\n",
                              status, #body, extra or "")
   client:write(isHead and head or (head .. body))
end

-- the object of /cut, version 1 or 2
local function cutObject(version)
   local unit = version == 1 and "0123456789" or "abcdefghij"
   return string.rep(unit, 10000), '"cut-v' .. version .. '"'
end

-- /cut/ID?...: see the routes above
local function cut(client, head, target, isHead)
   local id, qs = target:match("^/cut/([^/?]+)%??(.*)$")
   local q = {}
   for k, v in qs:gmatch("([^&=]+)=([^&]*)") do q[k] = v end
   counters[id] = (counters[id] or 0) + 1
   local n = counters[id]
   local data, etag = cutObject((q.change and n > 1) and 2 or 1)
   local lower = head:lower()
   local match = lower:match("\r\nif%-match:%s*([^\r]*)")
   if match and match ~= etag then
      respond(client, 412, "<Error><Code>PreconditionFailed</Code></Error>",
              nil, isHead)
      return
   end
   local status, extra = 200, ""
   local a, b = lower:match("\r\nrange:%s*bytes=(%d+)%-(%d*)")
   if a and not q.norange then
      a, b = tonumber(a), tonumber(b) or #data - 1
      b = math.min(b, #data - 1)
      extra = string.format("Content-Range: bytes %d-%d/%d\r\n", a, b,
                            #data)
      status, data = 206, data:sub(a + 1, b + 1)
   end
   if not q.noetag then extra = extra .. "ETag: " .. etag .. "\r\n" end
   extra = extra .. "Accept-Ranges: bytes\r\n"
   local after = tonumber(q.after)
   if not after or n > (tonumber(q.times) or 1) or isHead then
      respond(client, status, data, extra, isHead)
      return
   end
   -- the head promises the whole body; the connection closes early
   client:write(string.format("HTTP/1.1 %d X\r\nContent-Length: %d\r\n"
                                 .. "%s\r\n", status, #data, extra)
                   .. data:sub(1, after))
   client:shutdown(function()
         if not client:is_closing() then client:close() end
   end)
end

local function handle(client, head, body)
   local method, target = head:match("^(%u+)%s+(%S+)")
   local isHead = method == "HEAD"
   local n
   if target == "/echo" then
      respond(client, 200, method .. "\n" .. head .. "\n\n" .. body,
              nil, isHead)
   elseif target:match("^/bytes/%d+$") then
      n = tonumber(target:match("%d+"))
      respond(client, 200, string.rep("0123456789", n // 10 + 1):sub(1, n),
              nil, isHead)
   elseif target:match("^/chunked/%d+$") then
      -- the size is unknown until the end, as with some servers
      n = tonumber(target:match("%d+"))
      local data = string.rep("0123456789", n // 10 + 1):sub(1, n)
      local out = { "HTTP/1.1 200 X\r\nTransfer-Encoding: chunked\r\n\r\n" }
      for i = 1, n, 65536 do
         local part = data:sub(i, i + 65535)
         out[#out + 1] = string.format("%x\r\n%s\r\n", #part, part)
      end
      out[#out + 1] = "0\r\n\r\n"
      client:write(isHead and out[1] or table.concat(out))
   elseif target:match("^/status/%d+$") then
      n = tonumber(target:match("%d+"))
      respond(client, n, "<Error><Code>Status" .. n .. "</Code>"
                 .. "<Message>status " .. n .. "</Message></Error>",
              nil, isHead)
   elseif target:match("^/flaky/") then
      local id, limit = target:match("^/flaky/([^/]+)/(%d+)$")
      counters[id] = (counters[id] or 0) + 1
      if counters[id] <= tonumber(limit) then
         respond(client, 503, "<Error><Code>SlowDown</Code></Error>",
                 "Retry-After: 0\r\n", isHead)
      else
         respond(client, 200, body, "X-Attempts: " .. counters[id]
                    .. "\r\n", isHead)
      end
   elseif target:match("^/cut/") then
      cut(client, head, target, isHead)
   elseif target:match("^/hits/") then
      respond(client, 200, tostring(counters[target:match("^/hits/(.*)$")]
                                       or 0), nil, isHead)
   elseif target == "/twice" then
      respond(client, 200, "two", "X-Multi: a\r\nX-Multi: b\r\n", isHead)
   elseif target == "/interim" then
      client:write("HTTP/1.1 100 Continue\r\nX-Interim: yes\r\n\r\n")
      respond(client, 201, "final", "X-Final: yes\r\n", isHead)
   elseif target == "/stall" then
      client:write("HTTP/1.1 200 X\r\nContent-Length: 10\r\n\r\n123")
      stalled[#stalled + 1] = client
   elseif target == "/quit" then
      respond(client, 200, "bye")
      local t = uv.new_timer()
      t:start(50, 0, function()
                 t:close()
                 server:close()
                 uv.stop()
      end)
   else
      respond(client, 404, "<Error><Code>NoRoute</Code></Error>")
   end
end

assert(server:listen(64, function()
   local client = uv.new_tcp()
   server:accept(client)
   local buf = ""
   client:read_start(function(err, chunk)
      if err or not chunk then
         if not client:is_closing() then client:close() end
         return
      end
      buf = buf .. chunk
      while true do
         local headEnd = buf:find("\r\n\r\n", 1, true)
         if not headEnd then return end
         local head = buf:sub(1, headEnd - 1)
         local len = tonumber(head:lower():match("content%-length:%s*(%d+)"))
            or 0
         if #buf < headEnd + 3 + len then return end
         local body = buf:sub(headEnd + 4, headEnd + 3 + len)
         buf = buf:sub(headEnd + 4 + len)
         handle(client, head, body)
      end
   end)
end))

-- the parent process sends its first request when it has read the port
io.stdout:write(server:getsockname().port, "\n")
io.stdout:flush()

uv.run()
