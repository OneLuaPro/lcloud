-- Temporary files for the specs. os.tmpname() points to the root of
-- the drive on Windows, where writing is often not allowed, so the
-- names go below TEMP.

local M = {}

local dir = (os.getenv("TEMP") or os.getenv("TMP") or os.getenv("TMPDIR")
                or "/tmp"):gsub("[/\\]+$", "")
local counter = 0
-- every name given out, for removeAll
local given = {}

--- A fresh file name; with content, the file is written.
function M.tmpFile(content)
   counter = counter + 1
   local name = string.format("%s/lcloud-spec-%d-%d-%d.tmp", dir,
                              os.time(), math.random(0, 999999), counter)
   given[#given + 1] = name
   if content then
      local f = assert(io.open(name, "wb"))
      f:write(content)
      f:close()
   end
   return name
end

--- The content of a file, or nil.
function M.readFile(name)
   local f = io.open(name, "rb")
   if not f then return nil end
   local s = f:read("a")
   f:close()
   return s
end

--- Remove the files of all names given out so far, also after a
-- failed test; for after_each.
function M.removeAll()
   for _, name in ipairs(given) do os.remove(name) end
   given = {}
end

return M
