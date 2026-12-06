--- Large upload: a multipart upload with progress, and an aborted one.
--
--   lua large_upload.lua <directory URI> [size in MiB]
--
-- Uploads a local file of 12 MiB (or the size given) in parts of
-- 5 MiB, shows the progress, checks the size in the cloud, then aborts
-- a second upload halfway and shows that lcloud left nothing behind.
-- The directory URI may name any cloud service, as in basics.lua.
-- Everything below the directory is removed at the end, as is the
-- local file.

local lcloud = require("lcloud")


local MIB = 1024 * 1024

-- the directory to work in, from the command line
local dir = arg[1]
if not dir then
   print("usage: lua large_upload.lua <directory URI> [size in MiB]")
   os.exit(1)
end
if dir:sub(-1) ~= "/" then dir = dir .. "/" end
local size = math.tointeger(tonumber(arg[2] or "12")) * MIB
-- parts of 5 MiB, the smallest part of S3 and Cloud Storage
local fs = lcloud.new({ chunkSize = 5 * MIB })
assert(fs:auth(lcloud.schemes[dir:match("^(%w+)://")]))

-- a local file of the given size, written in blocks of 1 MiB
local path = (os.getenv("TEMP") or os.getenv("TMPDIR") or ".")
   .. "/lcloud_large_upload.bin"
local f = assert(io.open(path, "wb"))
local block = string.rep("lcloud large upload example\n", MIB // 28 + 1)
   :sub(1, MIB)
for _ = 1, size // MIB do f:write(block) end
f:close()

-- upload with progress; the time between two calls is at least 100 ms
local uri = dir .. "large.bin"
assert(fs:upload(path, uri, {
   progress = function(done, total)
      io.write(("\rupload %6.1f of %.1f MiB"):format(done / MIB,
                                                  total / MIB))
   end,
}))
print()
print("size in the cloud:", assert(fs:stat(uri)).size == size)

-- abort a second upload halfway: progress returns false
local aborted = dir .. "aborted.bin"
local ok, err, info = fs:upload(path, aborted, {
   progress = function(done, total)
      if done >= total // 2 then return false end
   end,
})
print("aborted upload:", ok, err, info and info.kind)
-- the unfinished multipart upload was removed from the cloud service
local there = fs:exists(aborted)
print("object exists:", there)

-- clean up
os.remove(path)
assert(fs:rm(dir, { recursive = true }))
