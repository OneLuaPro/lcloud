--- HTTP for lcloud over Lua-cURLv3, with retries.
--
-- Every request of every backend goes through a client of this module.
-- A client keeps one curl handle, so connections are reused.
--
-- The client suppresses the headers curl adds on its own
-- (`Content-Type`, `Expect`, `Accept`), which would break signatures,
-- and sends the path as is, `.` and `..` segments included. It sets
-- the CA bundle (see `caBundle`), the proxy, time limits and buffer
-- sizes, and returns response headers with lower-case names.
--
-- Internal module.
-- @module lcloud.core.http

local cURL = require("cURL.safe")
local errors = require("lcloud.core.errors")
local util = require("lcloud.core.util")

local M = {}

--- Defaults of a client.
-- @table defaults
-- @field timeout seconds without progress before a transfer fails, and
-- the limit for connecting
-- @field retries how many times a failed request is repeated
-- @field bufferSize receive buffer in bytes
-- @field uploadBufferSize send buffer in bytes
-- @field maxDelay the longest wait between two attempts, in seconds
M.defaults = {
   timeout = 60,
   retries = 3,
   bufferSize = 512 * 1024,
   uploadBufferSize = 2 * 1024 * 1024,
   maxDelay = 30,
}

-- -------------------------------------------------------------------
-- CA bundle

--- Bundle files of the common systems, in the order they are tried
-- when curl knows none (the list of Go's crypto/x509).
-- @table caFiles
M.caFiles = {
   "/etc/ssl/certs/ca-certificates.crt",    -- Debian, Ubuntu, Gentoo
   "/etc/pki/tls/certs/ca-bundle.crt",      -- Fedora, RHEL 6
   "/etc/ssl/ca-bundle.pem",                -- openSUSE
   "/etc/pki/tls/cacert.pem",               -- OpenELEC
   "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem", -- RHEL 7
   "/etc/ssl/cert.pem",                     -- Alpine, macOS
}

-- io.open also opens a directory on Linux and macOS, so this finds
-- the capath of curl too; do not narrow it to regular files
local function exists(path)
   local f = io.open(path, "rb")
   if f then f:close() end
   return f ~= nil
end

local isWindows = package.config:sub(1, 1) == "\\"

-- what curl and the system report, asked once per process; Windows
-- needs no answer from curl, see caBundle
local probed
local function curlProbe()
   if probed then return probed end
   local vi = {}
   if not isWindows then
      local ok, v = pcall(cURL.version_info)
      if ok and type(v) == "table" then vi = v end
   end
   probed = { windows = isWindows, cainfo = vi.cainfo,
              capath = vi.capath, exists = exists }
   return probed
end

--- The CA bundle that a client hands to curl.
--
-- The first of these wins:
--
-- 1. `caInfo`, the file the caller names;
-- 2. the variable `CURL_CA_INFO`, then `CURL_CA_BUNDLE`;
-- 3. nothing, when curl was built with a bundle file or directory
--    that exists, as a libcurl of a Linux distribution is;
-- 4. outside Windows, the first file of `caFiles` that exists.
--
-- Otherwise nothing is set, and curl does what it was built to do
-- (on Windows, OneLuaPro sets `CURL_CA_INFO`).
-- @string[opt] caInfo the bundle the caller names
-- @tab[opt] probe replaces what curl and the system report (for
-- tests): `windows`, `cainfo`, `capath` and `exists(path)`
-- @treturn ?string the bundle file to set; `nil` leaves it to curl
-- @treturn ?string with step 3, the bundle file or directory that
-- curl uses, for messages
function M.caBundle(caInfo, probe)
   if caInfo then return caInfo end
   local v = util.var("CURL_CA_INFO") or util.var("CURL_CA_BUNDLE")
   if v then return v end
   probe = probe or curlProbe()
   if probe.windows then return nil end
   local function found(p)
      return type(p) == "string" and p ~= "" and probe.exists(p)
   end
   if found(probe.cainfo) then return nil, probe.cainfo end
   if found(probe.capath) then return nil, probe.capath end
   for _, f in ipairs(M.caFiles) do
      if probe.exists(f) then return f end
   end
   return nil
end

local Client = {}
Client.__index = Client

--- Make a client.
-- @tab[opt] opts
-- @string[opt] opts.provider the provider for `info.provider`
-- @string[opt] opts.proxy proxy URL; without it, curl reads
-- `http_proxy`, `https_proxy` and `no_proxy`
-- @int[opt] opts.timeout see `defaults`
-- @int[opt] opts.retries see `defaults`
-- @string[opt] opts.caInfo CA bundle file; see `caBundle`
-- @func[opt] opts.sleep replaces `util.sleep` (for tests)
-- @treturn tab client
function M.new(opts)
   opts = opts or {}
   local c = setmetatable({}, Client)
   c.provider = opts.provider or "lcloud"
   c.proxy = opts.proxy
   c.timeout = opts.timeout or M.defaults.timeout
   c.retries = opts.retries or M.defaults.retries
   c.bufferSize = opts.bufferSize or M.defaults.bufferSize
   c.uploadBufferSize = opts.uploadBufferSize
      or M.defaults.uploadBufferSize
   c.maxDelay = opts.maxDelay or M.defaults.maxDelay
   -- caUsed only names the bundle of curl in messages
   c.caInfo, c.caUsed = M.caBundle(opts.caInfo)
   c.sleep = opts.sleep or util.sleep
   return c
end

local function checkRequest(req)
   if type(req) ~= "table" then
      error("request must be a table", 3)
   end
   if type(req.url) ~= "string" then
      error("request needs a url", 3)
   end
   if req.body ~= nil and req.source ~= nil then
      error("request has both body and source", 3)
   end
   if req.body ~= nil and type(req.body) ~= "string" then
      error("request body must be a string", 3)
   end
   -- a CR or LF in a header would start a header of its own (values
   -- like contentType or metadata may come from foreign data)
   for k, v in pairs(req.headers or {}) do
      if type(k) ~= "string" or k:find("[\0-\31\127: ]") or k == "" then
         error("request header name " .. string.format("%q", tostring(k))
                  .. " is not a valid name", 3)
      end
      if v ~= nil and v ~= false and tostring(v):find("[\r\n\0]") then
         error("request header " .. k .. " has a CR, LF or NUL in its"
                  .. " value", 3)
      end
   end
   if req.budget ~= nil and (type(req.budget) ~= "table"
                             or math.type(req.budget.left) ~= "integer") then
      error("request budget must be {left = <integer>}", 3)
   end
   if req.source ~= nil and (type(req.source) ~= "table"
                             or type(req.source.read) ~= "function"
                             or type(req.source.size) ~= "number") then
      error("request source needs read() and size", 3)
   end
   if req.onHeaders ~= nil and type(req.onHeaders) ~= "function" then
      error("request onHeaders must be a function", 3)
   end
end

-- the curl handle, reset for a new request
function Client:handle()
   if self.easy then
      self.easy:reset()
   else
      self.easy = cURL.easy()
   end
   return self.easy
end

--- One attempt, without retries.
-- @tab req as for `request`
-- @return status, headers, body; or nil, msg, info
-- @treturn bool whether bytes reached the user's sink
-- @local
function Client:once(req)
   local e = self:handle()
   local method = req.method or "GET"
   local hlist, has = {}, {}
   for k, v in pairs(req.headers or {}) do
      if v ~= nil and v ~= false then
         hlist[#hlist + 1] = k .. ": " .. tostring(v)
         has[k:lower()] = true
      end
   end
   for _, h in ipairs({ "content-type", "expect", "accept" }) do
      if not has[h] then hlist[#hlist + 1] = h .. ":" end
   end

   e:setopt_url(req.url)
   -- keys like "a/../b" are legal; curl must not squash dot segments
   e:setopt_path_as_is(true)
   e:setopt_httpheader(hlist)
   e:setopt_followlocation(false)
   -- no signals for timeouts (a libcurl without a threaded resolver
   -- would use SIGALRM, which disturbs luv or Lanes)
   e:setopt_nosignal(true)
   e:setopt_connecttimeout(self.timeout)
   e:setopt_low_speed_limit(1)
   e:setopt_low_speed_time(self.timeout)
   e:setopt_buffersize(self.bufferSize)
   if self.caInfo then e:setopt_cainfo(self.caInfo) end
   if self.proxy then e:setopt_proxy(self.proxy) end

   local source = req.source
   local body = req.body
   if body == nil and source == nil
      and (method == "PUT" or method == "POST") then
      body = ""                -- sends Content-Length: 0
   end
   if method == "HEAD" then
      e:setopt_nobody(true)
   elseif source then
      e:setopt_upload(true)
      e:setopt_infilesize_large(source.size)
      e:setopt_upload_buffersize(self.uploadBufferSize)
      if method ~= "PUT" then e:setopt_customrequest(method) end
   elseif body then
      e:setopt_postfields(body)
      if method ~= "POST" then e:setopt_customrequest(method) end
   elseif method ~= "GET" then
      e:setopt_customrequest(method)
   end

   -- why a transfer stopped, when it was us
   local stop
   if source then
      e:setopt_readfunction(function(n)
            local s, rerr = source.read(n)
            if s == nil and rerr ~= nil then
               stop = { errors.fail(tostring(rerr), {
                                       provider = "local",
                                       kind = "Invalid",
                                       code = "ReadError" }) }
               return false
            end
            return s or ""
      end)
   end

   local status, headers, chunks, sunk = nil, {}, {}, false
   -- req.onHeaders sees the headers of a success once, before its
   -- first byte; its failure stops the transfer with nothing sunk
   local seen = false
   local function headersDone()
      if seen or not req.onHeaders then return true end
      seen = true
      local ok, msg, info = req.onHeaders(status, headers)
      if ok == nil and msg ~= nil then
         stop = { nil, msg, info or errors.info({
                                provider = self.provider, kind = "Server",
                                code = "BadResponse", retryable = false }) }
         return false
      end
      return true
   end
   e:setopt_headerfunction(function(line)
         local code = line:match("^HTTP/[%d%.]+%s+(%d+)")
         if code then
            -- a new response, e.g. after a proxy's CONNECT
            status, headers = tonumber(code), {}
            return
         end
         local k, v = line:match("^([^:]+):%s*(.-)%s*$")
         if k then
            k = k:lower()
            headers[k] = headers[k] and (headers[k] .. ", " .. v) or v
         end
   end)
   e:setopt_writefunction(function(chunk)
         -- only a success goes to the user's sink; an error document is
         -- collected for the backend
         local success = status and status >= 200 and status < 300
         if success and not headersDone() then return false end
         if req.sink and success then
            sunk = true
            local ok, msg, info = req.sink(chunk)
            if ok == nil and msg ~= nil then
               stop = { nil, msg, info or errors.info({
                                      provider = "local",
                                      kind = "Invalid",
                                      code = "WriteError" }) }
               return false
            end
         else
            chunks[#chunks + 1] = chunk
         end
         return true
   end)
   if req.progress then
      e:setopt_noprogress(false)
      e:setopt_progressfunction(function(dlTotal, dlNow, ulTotal, ulNow)
            local done, total = dlNow, dlTotal
            if source or ulTotal > 0 then done, total = ulNow, ulTotal end
            if req.progress(math.floor(done), math.floor(total)) == false
            then
               stop = { errors.aborted(self.provider) }
               return false
            end
            return true
      end)
   end

   local ok, err = e:perform()
   if not ok then
      if stop then
         return stop[1], stop[2], stop[3], sunk
      end
      local _, msg, info = errors.fromCurl(err, self.provider)
      if info.kind == "Certificate" then
         msg = msg .. " (CA bundle: "
            .. (self.caInfo or self.caUsed or "the default of curl")
            .. "; if the CA is missing, set caInfo or CURL_CA_INFO)"
      end
      return nil, msg, info, sunk
   end
   status = e:getinfo_response_code()
   -- a success without a body
   if status >= 200 and status < 300 and not headersDone() then
      return stop[1], stop[2], stop[3], sunk
   end
   local respBody
   if not (req.sink and status >= 200 and status < 300) then
      respBody = table.concat(chunks)
   end
   return status, headers, respBody, sunk
end

-- seconds to wait before attempt n + 1
function Client:delay(n, headers)
   local after = headers and headers["retry-after"]
   if after then
      local s = tonumber(after)
      if not s then
         local t = util.parseHttpDate(after)
         s = t and (t - os.time()) or nil
      end
      if s then return math.max(0, math.min(s, self.maxDelay)) end
   end
   local d = math.min(0.5 * 2 ^ (n - 1), self.maxDelay)
   return d / 2 + math.random() * d / 2
end

--- Send a request, with retries.
--
-- A request is repeated only when `req.idempotent` is set, the failure
-- is retryable (a `Throttled`, `Server`, `Timeout` or `Transport`
-- failure, or a status of 408, 429, 500, 502, 503 or 504), no bytes
-- reached `req.sink` yet and the source, if any, can `rewind()`.
-- `Retry-After` is honored up to `defaults.maxDelay`; otherwise the
-- wait doubles from 0.5 s with some randomness, up to the same limit.
--
-- The repeats come from a budget, `retries` by default. A backend that
-- repeats some answers itself (S3 answers 200 with an error document
-- now and then) passes one budget to all its requests, so that one
-- operation sends at most `retries + 1` requests in all.
--
-- An HTTP status is not a failure here: any response is returned, and
-- the backend maps it.
--
-- @tab req the request
-- @string[opt="GET"] req.method
-- @string req.url the full URL
-- @tab[opt] req.headers `{name = value}`, names as sent
-- @string[opt] req.body the request body
-- @tab[opt] req.source a source for the request body, see
-- `lcloud.core.stream`
-- @func[opt] req.sink receives the body of a 2xx response; without
-- it, the body is returned as a string
-- @func[opt] req.progress `function(done, total)`; `false` aborts
-- @func[opt] req.onHeaders `function(status, headers)`, called once
-- for a 2xx response when its headers are complete, before the first
-- byte of its body goes on (or after the transfer, when there is no
-- body); `nil, msg, info` from it stops the transfer, and the request
-- fails with that (no bytes reached `req.sink` then)
-- @bool[opt] req.idempotent whether the request may be repeated
-- @tab[opt] req.budget `{left = n}`, the repeats still allowed, shared
-- with other requests; each repeat takes one; default a fresh budget
-- of `retries`
-- @treturn ?int status
-- @treturn tab|string headers with lower-case names, or the message
-- @treturn ?string|tab body (`nil` when sunk), or the info table
function Client:request(req)
   checkRequest(req)
   local budget = req.budget or { left = self.retries }
   while true do
      local status, headers, body, sunk = self:once(req)
      local retryable
      if status then
         retryable = errors.isRetryableStatus(status)
      else
         retryable = body.retryable
      end
      local canRetry = retryable and req.idempotent and not sunk
         and budget.left > 0
      if canRetry and req.source then
         canRetry = type(req.source.rewind) == "function"
            and req.source.rewind() == true
      end
      if not canRetry then
         if status then return status, headers, body end
         return nil, headers, body
      end
      budget.left = budget.left - 1
      -- the wait grows with the repeats taken from the budget so far
      self.sleep(self:delay(math.max(1, self.retries - budget.left),
                            status and headers or nil))
   end
end

--- Close the curl handle; the client makes a new one when needed.
function Client:close()
   if self.easy then
      self.easy:close()
      self.easy = nil
   end
end

local default

--- Send a request with a shared default client.
-- @tab req as for `Client:request`
-- @return as for `Client:request`
function M.request(req)
   default = default or M.new()
   return default:request(req)
end

return M
