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
-- @module spec.support.withhttp

local backends = { "lcloud.backend.s3", "lcloud.backend.gcs",
                   "lcloud.backend.azure" }

local function forget()
   for _, name in ipairs(backends) do package.loaded[name] = nil end
end

--- Run `fn(...)` with `httpModule` in place of `lcloud.core.http`.
-- @tab httpModule
-- @func fn
-- @return what `fn` returns
return function(httpModule, fn, ...)
   local saved = package.loaded["lcloud.core.http"]
   package.loaded["lcloud.core.http"] = httpModule
   forget()
   local r = table.pack(pcall(fn, ...))
   package.loaded["lcloud.core.http"] = saved
   forget()
   if not r[1] then error(r[2], 0) end
   return table.unpack(r, 2, r.n)
end
