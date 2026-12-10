--- Run a function while `lcloud.core.http` is another module, such as
-- a fake.
--
--     local withHttp = require("spec.support.withhttp")
--     local b = withHttp(fake.http, function()
--        return require("lcloud.backend.s3").new(cfg, {})
--     end)
--
-- The backends load afresh inside, so they take the module, and are
-- forgotten afterwards; the real module comes back also when the
-- function raises an error, which is raised again.
--
--     local b, msg, info, s3 = withHttp.backend("lcloud.backend.s3",
--                                               fake.http, cfg)
-- @module spec.support.withhttp

local backends = { "lcloud.backend.s3", "lcloud.backend.gcs",
                   "lcloud.backend.azure" }

local function forget()
   for _, name in ipairs(backends) do package.loaded[name] = nil end
end

-- Run `fn(...)` with `httpModule` in place of `lcloud.core.http`.
local function run(httpModule, fn, ...)
   local saved = package.loaded["lcloud.core.http"]
   package.loaded["lcloud.core.http"] = httpModule
   forget()
   local r = table.pack(pcall(fn, ...))
   package.loaded["lcloud.core.http"] = saved
   forget()
   if not r[1] then error(r[2], 0) end
   return table.unpack(r, 2, r.n)
end

local M = {}

--- A backend object made with `httpModule` in place of
-- `lcloud.core.http`.
-- @string name the backend module, e.g. `"lcloud.backend.s3"`
-- @tab httpModule
-- @tab[opt] cfg the settings for `new`
-- @tab[opt] opts the options for `new` (default `{}`)
-- @return what `new` returns (the object, or `nil, msg, info`), then
-- the backend module
function M.backend(name, httpModule, cfg, opts)
   return run(httpModule, function()
         local mod = require(name)
         local b, msg, info = mod.new(cfg, opts or {})
         return b, msg, info, mod
   end)
end

-- `withHttp(httpModule, fn, ...)` runs `fn(...)` with `httpModule` in
-- place of `lcloud.core.http` and returns what `fn` returns.
return setmetatable(M, {
   __call = function(_, httpModule, fn, ...)
      return run(httpModule, fn, ...)
   end,
})
