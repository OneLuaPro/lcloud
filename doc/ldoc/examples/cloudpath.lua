--- CloudPath: compose URIs like paths and work on them.
--
--   lua cloudpath.lua <directory URI>
--
-- The directory URI may name any cloud service, as in basics.lua.
-- Everything below the directory is removed at the end.

local lcloud = require("lcloud")

-- the directory to work in, from the command line
local dir = arg[1]
if not dir then
   print("usage: lua cloudpath.lua <directory URI>")
   os.exit(1)
end
if dir:sub(-1) ~= "/" then dir = dir .. "/" end
local fs = lcloud.new()
assert(fs:auth(lcloud.schemes[dir:match("^(%w+)://")]))

-- pure path operations send no request
local root = fs:path(dir)
local file = root / "reports" / "2026" / "summary.tar.gz"
print(file:uri())
print(file:scheme(), file:bucket(), file:key())
-- summary.tar.gz, summary.tar and .gz
print(file:name(), file:stem(), file:suffix())
print(file:parent():uri())
print(root:join("a/b", "c.txt"):uri())          -- slashes are fine
print(file == root:join("reports/2026/summary.tar.gz"))

-- the methods of fs, on the URI of the path
for month = 1, 3 do
   local p = root / "reports" / ("2026-%02d.csv"):format(month)
   assert(p:write(("month,%d\n"):format(month)))
end
for uri in assert((root / "reports"):glob("*.csv")) do
   print("found", uri)
end
local first = root / "reports" / "2026-01.csv"
print(assert(first:read()))
assert(first:copyTo(root / "archive" / first:name()))
print("copied:", assert((root / "archive" / "2026-01.csv"):exists()))

-- clean up
assert(root:rm({ recursive = true }))
