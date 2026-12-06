--- Transfer: upload a local file and download it again.
--
--   lua transfer.lua <directory URI>
--
-- Writes a local file of 1 MiB, uploads it, downloads it again and
-- compares both. The directory URI may name any cloud service, as in
-- basics.lua. Everything below the directory is removed at the end, as
-- are the local files. progress_bar.lua shows the same with progress.

local lcloud = require("lcloud")

-- a path in the directory for temporary files
local function tempPath(name)
   local tmp = os.getenv("TEMP") or os.getenv("TMPDIR") or "."
   return tmp .. "/" .. name
end

-- read a whole local file
local function slurp(path)
   local f = assert(io.open(path, "rb"))
   local s = f:read("a")
   f:close()
   return s
end

-- the directory to work in, from the command line
local dir = arg[1]
if not dir then
   print("usage: lua transfer.lua <directory URI>")
   os.exit(1)
end
if dir:sub(-1) ~= "/" then dir = dir .. "/" end
local fs = lcloud.new()
assert(fs:auth(lcloud.schemes[dir:match("^(%w+)://")]))

-- a local file of 1 MiB
local src = tempPath("lcloud_transfer.bin")
local f = assert(io.open(src, "wb"))
f:write(string.rep("0123456789abcdef", 64 * 1024))
f:close()

-- a target ending in "/" keeps the local file name:
-- the object is <dir>lcloud_transfer.bin
assert(fs:upload(src, dir))
local uri = dir .. "lcloud_transfer.bin"
local st = assert(fs:stat(uri))
print("uploaded:", st.size, "bytes,", st.contentType)

-- download into another local file
local dst = tempPath("lcloud_transfer_back.bin")
assert(fs:download(uri, dst))
print("same content:", slurp(src) == slurp(dst))

-- clean up
os.remove(src)
os.remove(dst)
assert(fs:rm(dir, { recursive = true }))
