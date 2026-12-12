--- Cross cloud: copy objects between two cloud services with one fs.
--
--   lua cross_cloud.lua <source directory URI> <target directory URI>
--
-- for example
--
--   lua cross_cloud.lua s3://bucket/example/ az://container/example/
--
-- One fs object holds the credentials of both cloud services. The
-- example writes an object at the source, copies it on the server
-- within the source, then to the target (through a temporary local
-- file) and compares the result. Everything below both directories is
-- removed at the end.

local lcloud = require("lcloud")

-- the two directories from the command line, with a trailing slash
local src, dst = arg[1], arg[2]
if not (src and dst) then
   print("usage: lua cross_cloud.lua <source directory URI>"
            .. " <target directory URI>")
   os.exit(1)
end
if src:sub(-1) ~= "/" then src = src .. "/" end
if dst:sub(-1) ~= "/" then dst = dst .. "/" end
local fs = lcloud.new()
-- one fs:auth per cloud service; with the same service twice, only
-- one account is used
local seen = {}
for _, dir in ipairs({ src, dst }) do
   local provider = lcloud.schemes[dir:match("^(%w+)://")]
   if not seen[provider] then
      assert(fs:auth(provider))
      seen[provider] = true
   end
end

-- 256 KiB of data at the source
local data = string.rep("cross cloud copy\n", 256 * 1024 // 17)
local original = fs:path(src) / "original.txt"
assert(original:write(data, { metadata = { origin = "cross_cloud" } }))

-- within one cloud service the copy happens on the server, without progress
local twin = fs:path(src) / "twin.txt"
assert(original:copyTo(twin))
print("server copy:", assert(twin:stat()).size == #data)

-- to the target: at another cloud service, the data goes through a
-- temporary local file and progress sees the download, then the upload;
-- at the same cloud service, the server copies and progress is not called
assert(original:copyTo(dst, {
   progress = function(done, total)
      io.write(("\rcopy %d of %d bytes"):format(done, total))
   end,
}))
print()
local copy = fs:path(dst) / "original.txt"
print("same content:", assert(copy:read()) == data)

-- clean up both sides
assert(fs:rm(src, { recursive = true }))
assert(fs:rm(dst, { recursive = true }))
