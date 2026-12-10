-- A tiny HTTP server on luv for the tests of core.http. It binds to a
-- free port on 127.0.0.1, prints the port on stdout and serves until
-- it gets /quit.
--
-- Routes:
--   /echo            200; body: method, request head, blank line, body
--   /bytes/N         200 with N bytes
--   /chunked/N       200 with N bytes in chunks, without Content-Length
--   /status/CODE     CODE with an XML error document
--   /flaky/ID/N      503 with Retry-After: 0 for the first N requests
--                    of ID, then 200 with the request body
--   /stall           promises 10 bytes, sends 3, then nothing
--   /twice           200 with the header X-Multi twice
--   /interim         100 Continue with a header, then 200
--   /quit            200, then the server stops

local uv = require("luv")

local server = uv.new_tcp()
assert(server:bind("127.0.0.1", 0))
local port = server:getsockname().port
io.stdout:write(port, "\n")
io.stdout:flush()

local counters = {}
local stalled = {}

local function respond(client, status, body, extra, isHead)
   local head = string.format("HTTP/1.1 %d X\r\nContent-Length: %d\r\n%s\r\n",
                              status, #body, extra or "")
   client:write(isHead and head or (head .. body))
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

server:listen(64, function()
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
end)

uv.run()
