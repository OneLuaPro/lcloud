--- Errors: tell misuse of the API from a failure of the service.
--
--   lua errors.lua <directory URI>
--
-- Misuse raises an error; a failure of the service, the network or a
-- local file returns nil, errmsg, info. The directory URI may name
-- any cloud service, as in basics.lua. Writes nothing.

local lcloud = require("lcloud")

-- print the fields of an info table
local function show(what, ok, err, info)
   if ok then
      print(what, "ok")
      return
   end
   print(what, err)
   print("", "provider=" .. tostring(info.provider),
         "kind=" .. tostring(info.kind),
         "code=" .. tostring(info.code),
         "status=" .. tostring(info.status),
         "retryable=" .. tostring(info.retryable))
end

-- the directory to work in, from the command line
local dir = arg[1]
if not dir then
   print("usage: lua errors.lua <directory URI>")
   os.exit(1)
end
if dir:sub(-1) ~= "/" then dir = dir .. "/" end
local scheme = dir:match("^(%w+)://")
local fs = lcloud.new({ timeout = 30, retries = 2 })
assert(fs:auth(lcloud.schemes[scheme]))

-- a missing object: kind NotFound, the code is the provider's own
show("read missing", fs:read(dir .. "no-such-object.txt"))

-- a missing bucket
local bucket = ("lcloud-no-such-bucket-%d"):format(os.time())
show("ls missing bucket", fs:ls(scheme .. "://" .. bucket .. "/"))

-- a missing local file: provider "local"
show("upload missing file", fs:upload("no-such-file.bin", dir))

-- a script usually reacts to the kind only
local data, err, info = fs:read(dir .. "settings.json")
if not data then
   if info.kind ~= "NotFound" then error(err) end
   data = "{}"
end
print("settings:", data)

-- misuse raises an error: a directory where an object is needed, and
-- a provider without fs:auth
print(pcall(fs.read, fs, dir))
local other = scheme == "s3" and "gs" or "s3"
print(pcall(fs.read, fs, other .. "://bucket/key"))
