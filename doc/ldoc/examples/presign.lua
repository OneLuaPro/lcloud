--- Presigned URLs: grant access to an object without credentials.
--
--   lua presign.lua <directory URI>
--
-- Makes a presigned PUT URL, uploads through it with Lua-cURLv3 alone,
-- then reads the object back through a presigned GET URL. The directory
-- URI may name any cloud service, as in basics.lua. Azure presigns
-- only with an account key; with a SAS token or a service principal,
-- presigning is not supported and the example says so. Everything
-- below the directory is removed at the end.

local lcloud = require("lcloud")


local cURL = require("cURL")

-- one request with plain curl, as anyone holding the URL could send it;
-- returns the HTTP status and the body of the response
local function fetch(url, method, body, headers)
   local chunks = {}
   local e = cURL.easy({
      url = url,
      writefunction = function(s) chunks[#chunks + 1] = s end,
   })
   local ca = os.getenv("CURL_CA_INFO") or os.getenv("CURL_CA_BUNDLE")
   if ca then e:setopt_cainfo(ca) end
   if method == "PUT" then
      e:setopt_customrequest("PUT")
      e:setopt_postfields(body)
      e:setopt_httpheader(headers or {})
   end
   e:perform()
   local status = e:getinfo_response_code()
   e:close()
   return status, table.concat(chunks)
end

-- the directory to work in, from the command line
local dir = arg[1]
if not dir then
   print("usage: lua presign.lua <directory URI>")
   os.exit(1)
end
if dir:sub(-1) ~= "/" then dir = dir .. "/" end
local scheme = dir:match("^(%w+)://")
local fs = lcloud.new()
assert(fs:auth(lcloud.schemes[scheme]))
local uri = dir .. "presigned.txt"

-- a URL to write the object, valid for 5 minutes
local putUrl, err, info = fs:presign(uri, { method = "PUT", expires = 300 })
if not putUrl then
   if info.kind == "NotSupported" then
      print("presigned URLs are not supported here: " .. err)
      return
   end
   error(err)
end
-- Azure needs the type of the blob on every PUT
local headers = { "Content-Type: text/plain" }
if scheme == "az" then
   headers[#headers + 1] = "x-ms-blob-type: BlockBlob"
end
local status = fetch(putUrl, "PUT", "written through a presigned URL\n",
                     headers)
print("PUT", status)

-- a URL to read it, valid for 1 minute; S3 and Cloud Storage accept at
-- most 7 days
local getUrl = assert(fs:presign(uri, { expires = 60 }))
local body
status, body = fetch(getUrl, "GET")
print("GET", status, body)

-- a URL for another method does not read the object
status = fetch(putUrl, "GET")
print("GET with the PUT URL", status)

-- clean up
assert(fs:rm(dir, { recursive = true }))
