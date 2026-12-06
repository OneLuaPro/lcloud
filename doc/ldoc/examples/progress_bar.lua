--- Progress bar: show the progress of an upload and a download.
--
--   lua progress_bar.lua <directory URI> [size in MiB]
--
-- Writes a local file of 20 MiB (or the size given), uploads it and
-- downloads it again, each with a bar in the console:
--
--   upload   [##############..........................]  35 %   7.0 MiB
--
-- The directory URI may name any cloud service, as in basics.lua.
-- Everything below the directory is removed at the end, as are the
-- local files.

local lcloud = require("lcloud")


local MIB = 1024 * 1024
local WIDTH = 40

-- a progress function that draws a bar with a label; lcloud calls it
-- at most every 100 ms and once for the last byte
local function progressBar(label)
   local finished = false
   return function(done, total)
      if finished then return end
      local n = total > 0 and done * WIDTH // total or WIDTH
      local pct = total > 0 and done * 100 // total or 100
      io.write(("\r%-8s [%s%s] %3d %% %5.1f MiB"):format(
                  label, ("#"):rep(n), ("."):rep(WIDTH - n), pct,
                  done / MIB))
      io.flush()
      if done == total then
         io.write("\n")
         finished = true
      end
      -- returning false here would abort the transfer
   end
end

-- a path in the directory for temporary files
local function tempPath(name)
   local tmp = os.getenv("TEMP") or os.getenv("TMPDIR") or "."
   return tmp .. "/" .. name
end

-- the directory to work in, from the command line
local dir = arg[1]
if not dir then
   print("usage: lua progress_bar.lua <directory URI> [size in MiB]")
   os.exit(1)
end
if dir:sub(-1) ~= "/" then dir = dir .. "/" end
local size = math.tointeger(tonumber(arg[2] or "20")) * MIB
local fs = lcloud.new()
assert(fs:auth(lcloud.schemes[dir:match("^(%w+)://")]))

-- a local file of the given size, written in blocks of 1 MiB
local src = tempPath("lcloud_progress_up.bin")
local f = assert(io.open(src, "wb"))
local block = ("0123456789abcdef"):rep(MIB // 16)
for _ = 1, size // MIB do f:write(block) end
f:close()

local uri = dir .. "progress.bin"
assert(fs:upload(src, uri, { progress = progressBar("upload") }))
local dst = tempPath("lcloud_progress_down.bin")
assert(fs:download(uri, dst, { progress = progressBar("download") }))

-- clean up
os.remove(src)
os.remove(dst)
assert(fs:rm(dir, { recursive = true }))
