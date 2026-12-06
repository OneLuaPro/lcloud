--- Basics: write, read, stat, list and remove small objects.
--
--   lua basics.lua <directory URI>
--
-- The directory URI, e.g. `s3://bucket/lcloud_example/`, may name any
-- cloud service (`s3://`, `az://`, `gs://`); its credentials come from
-- the environment. Everything below the directory is removed at the
-- end.

local lcloud = require("lcloud")

-- the directory to work in, from the command line
local dir = arg[1]
if not dir then
   print("usage: lua basics.lua <directory URI>")
   os.exit(1)
end
if dir:sub(-1) ~= "/" then dir = dir .. "/" end
local fs = lcloud.new()
-- the scheme selects the provider: s3 -> "s3", az -> "azure", gs -> "gcs"
assert(fs:auth(lcloud.schemes[dir:match("^(%w+)://")]))

-- write two small objects; the content type is guessed from the suffix
assert(fs:write(dir .. "hello.txt", "Hello, cloud!\n"))
assert(fs:write(dir .. "sub/data.csv", "id,name\n1,Ada\n2,Charles\n", {
   metadata = { source = "basics.lua" },
}))

-- read an object, and a range of it (bytes 0 to 4)
print(assert(fs:read(dir .. "hello.txt")))
print(assert(fs:read(dir .. "hello.txt", { offset = 0, length = 5 })))

-- attributes, named as in lfs.attributes
local st = assert(fs:stat(dir .. "sub/data.csv"))
print(st.mode, st.size, os.date("!%Y-%m-%d %H:%M:%S", st.modification),
      st.contentType, st.metadata.source)

-- a "directory" exists while an object lies below it
print("sub/ exists:", assert(fs:exists(dir .. "sub/")))

-- one level, then everything below
print("one level:")
for _, e in ipairs(assert(fs:ls(dir))) do
   print("", e.mode, e.size, e.name)
end
print("recursive:")
for _, e in ipairs(assert(fs:ls(dir, { recursive = true }))) do
   print("", e.size, e.key)
end

-- removing a missing object is not a failure
assert(fs:rm(dir .. "missing.txt"))

-- clean up: the directory and everything below it
assert(fs:rm(dir, { recursive = true }))
-- false is an answer, nil a failure
local there, err = fs:exists(dir .. "hello.txt")
assert(there ~= nil, err)
print("removed:", not there)
