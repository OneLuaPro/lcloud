--- A recorder in place of `lcloud.core.http`, for the offline tests of
-- the Azure backend.
--
-- It records each request and answers it with `fake.route(rec)`,
-- which returns `status, headers, body` (or `nil, msg, info`); headers
-- are given with lower-case names, as the core returns them. The
-- bodies of sources are read like curl reads them, progress is called
-- once. Each request with `Authorization: SharedKey` is checked against
-- the reference signer of spec/support/fakeAzure.lua, so no test can
-- forget it; `keys` names the key of each account.
--
--     local fake = require("spec.support.recorder").new({ acc = KEY })
--     local b = require("spec.support.withhttp")(fake.module, function()
--        return require("lcloud.backend.azure").new(cfg, {})
--     end)
--
-- @module spec.support.recorder

local errors = require("lcloud.core.errors")
local realHttp = require("lcloud.core.http")
local fakeAzure = require("spec.support.fakeAzure")

local M = {}

--- A header of a request, by name in any case.
-- @tab headers
-- @string name
-- @treturn ?string the value
function M.hdr(headers, name)
   name = name:lower()
   for k, v in pairs(headers or {}) do
      if k:lower() == name and v ~= false then return tostring(v) end
   end
end

-- fails unless a request with a Shared Key header is signed right
local function checkSigned(keys, rec)
   local auth = M.hdr(rec.headers, "Authorization")
   local acc, sig = (auth or ""):match("^SharedKey ([^:]+):(.+)$")
   if not acc then return end
   local key = keys[acc]
   if not key then
      error("recorder: no key for the account " .. acc, 0)
   end
   local want = fakeAzure.sharedKey(acc, key, rec.method, rec.url,
                                    rec.headers, rec.body and #rec.body)
   if sig ~= want then
      error("recorder: bad Shared Key signature of " .. rec.method .. " "
               .. rec.url, 0)
   end
end

--- A new recorder.
-- @tab keys the account key by account name
-- @treturn tab the recorder: `module` (the stand-in for core.http),
-- `route`, `requests`, `opts` (of the last client made), `find`,
-- `last` and `blobRequests`
function M.new(keys)
   local fake = { requests = {}, provider = "azure" }

   function fake.route() return 200, {}, "" end

   local function send(req)
      assert(type(req) == "table", "request must be a table")
      assert(type(req.url) == "string", "request without URL")
      local body = req.body
      if req.source then
         local parts = {}
         while true do
            local s = req.source.read(65536)
            if not s then break end
            parts[#parts + 1] = s
         end
         body = table.concat(parts)
      end
      local rec = { method = req.method or "GET", url = req.url,
                    headers = req.headers or {}, body = body,
                    idempotent = req.idempotent, req = req }
      fake.requests[#fake.requests + 1] = rec
      checkSigned(keys, rec)
      if req.progress then
         local n = body and #body or 0
         if req.progress(n, n) == false then
            return errors.aborted(fake.provider)
         end
      end
      local status, headers, rbody = fake.route(rec)
      if status == nil then return nil, headers, rbody end
      headers, rbody = headers or {}, rbody or ""
      if rec.method == "HEAD" then rbody = "" end
      if req.onHeaders and status >= 200 and status < 300 then
         local ok, msg, info = req.onHeaders(status, headers)
         if ok == nil and msg ~= nil then return nil, msg, info end
      end
      if req.sink and status >= 200 and status < 300 then
         if #rbody > 0 then
            local ok, msg, info = req.sink(rbody)
            if ok == nil and msg ~= nil then return nil, msg, info end
         end
         return status, headers, nil
      end
      return status, headers, rbody
   end

   local Client = {}
   Client.__index = Client
   function Client.request(_, req) return send(req) end
   function Client.close() end

   fake.module = {
      defaults = realHttp.defaults,
      new = function(opts)
         fake.opts = opts
         fake.provider = opts and opts.provider or "lcloud"
         return setmetatable({}, Client)
      end,
      request = send,
   }

   -- the recorded requests whose URL contains `pattern` (plain)
   function fake.find(pattern)
      local out = {}
      for _, r in ipairs(fake.requests) do
         if r.url:find(pattern, 1, true) then out[#out + 1] = r end
      end
      return out
   end

   function fake.last() return fake.requests[#fake.requests] end

   -- the requests to the blob service, without token requests
   function fake.blobRequests()
      local out = {}
      for _, r in ipairs(fake.requests) do
         if not r.url:find("/oauth2/", 1, true) then out[#out + 1] = r end
      end
      return out
   end

   return fake
end

return M
