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
-- @module spec.support.fakeclient

local realHttp = require("lcloud.core.http")

return function(fake)
   local mod = { defaults = realHttp.defaults }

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
            sent = setmetatable({ sink = function(chunk)
                                     sunk = true
                                     return req.sink(chunk)
                                  end }, { __index = req })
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
