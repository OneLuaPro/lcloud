--- A stand-in for `lcloud.core.http` around a fake service.
--
-- Its clients are real clients of `core.http`; only `Client:once`, the
-- one attempt over curl, goes to `fake:handle(req, opts)` instead. So
-- the backends under test run through the checks of `Client:request`
-- (headers, budget, source) and its retry loop, as they do in real
-- use; only the waits between attempts are skipped.
--
--     f.http = require("spec.support.fakeclient")(f)
--
-- The fake needs `handle(req, opts)`, which answers like `Client:once`
-- without its last value, and a list `clients`, which gets every
-- client made, with the options in `client.opts`.
--
-- `fake:cut(n, fn)` breaks the body of the next response that reaches
-- a sink: after `n` bytes, the attempt fails as when the connection
-- closes (kind `Transport`, code `PARTIAL_FILE`, retryable), and
-- `fn()`, if given, runs at that moment (e.g. to change the object).
-- @module spec.support.fakeclient

local errors = require("lcloud.core.errors")
local realHttp = require("lcloud.core.http")

return function(fake)
   local mod = { defaults = realHttp.defaults }

   fake.cuts = {}
   function fake.cut(_, n, fn)
      fake.cuts[#fake.cuts + 1] = { left = n, fn = fn }
   end

   function mod.new(opts)
      opts = opts or {}
      local c = realHttp.new({
            provider = opts.provider, timeout = opts.timeout,
            retries = opts.retries, sleep = function() end })
      c.opts = opts
      c.fake = fake
      -- one attempt, answered by the fake; whether bytes reached the
      -- sink decides about a repeat, as with curl
      function c.once(self, req)
         local sunk = false
         local sent = req
         if req.sink then
            -- the cut of this response, false for none
            local cut
            local function sink(chunk)
               if cut == nil then
                  cut = table.remove(fake.cuts, 1) or false
               end
               local breaks = cut and #chunk >= cut.left
               if breaks then chunk = chunk:sub(1, cut.left) end
               if cut then cut.left = cut.left - #chunk end
               if chunk ~= "" then
                  sunk = true
                  local ok, msg, info = req.sink(chunk)
                  if ok == nil and msg ~= nil then return nil, msg, info end
               end
               if breaks then
                  if cut.fn then cut.fn() end
                  return errors.fail("transfer closed with outstanding"
                                        .. " read data remaining",
                                     { provider = self.provider,
                                       kind = "Transport",
                                       code = "PARTIAL_FILE" })
               end
            end
            sent = setmetatable({ sink = sink }, { __index = req })
         end
         local status, headers, body = fake:handle(sent, self.opts)
         return status, headers, body, sunk
      end
      fake.clients[#fake.clients + 1] = c
      return c
   end

   -- presigned URLs and other requests without a client
   function mod.request(req) return fake:handle(req, {}) end

   return mod
end
