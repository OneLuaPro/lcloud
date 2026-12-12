--- Cloud URIs and the object-oriented path API.
--
-- A URI has the form `scheme://bucket/key`, e.g.
-- `s3://my-bucket/export/2026/data.csv`. The schemes are `s3`, `az`
-- (Azure; the bucket is the container) and `gs`.
--
-- A `CloudPath` wraps a URI and an `fs` object; `fs:path` makes one:
--
--     local base = fs:path("s3://my-bucket/export/2026/")
--     local file = base / "data" / "archive.zip"
--     print(file:name(), file:stem(), file:suffix())
--     file:uploadFrom("archive.zip")
--
-- The names follow Penlight's `pl.path` and Python's cloudpathlib.
-- Pure path operations send no request.
--
-- A path keeps a trailing slash: `s3://b/dir/` names a "directory" and
-- is not the same path as `s3://b/dir`. So `uploadFrom` and `copyTo`
-- to a directory path append the file name, as `fs:upload` and
-- `fs:copy` do, and `read` or `rm` without `recursive` on one raise an
-- error. Empty segments (`//`) are dropped, and a bucket has one form:
-- `s3://b/` is `s3://b`. A key with an empty segment, such as `a//b`,
-- can therefore not be named by a path; the methods of `fs` take such
-- a URI as it is.
-- @module lcloud.path

local M = {}

--- Split a URI.
-- Raises an error when `uri` is not a cloud URI.
-- @string uri
-- @treturn string scheme, e.g. `"s3"`
-- @treturn string bucket
-- @treturn string key, maybe `""`; without a leading slash, with a
-- trailing slash if `uri` has one
function M.parse(uri)
   if type(uri) ~= "string" then
      error("cloud URI expected, got " .. type(uri), 2)
   end
   local scheme, bucket, key = uri:match("^(%a[%w+.-]*)://([^/]+)/?(.*)$")
   if not scheme then
      error("not a cloud URI: '" .. uri .. "'", 2)
   end
   return scheme:lower(), bucket, key
end

--- Whether a string looks like a cloud URI.
-- @string s
-- @treturn bool
function M.isUri(s)
   return type(s) == "string" and s:match("^%a[%w+.-]*://[^/]+") ~= nil
end

local CloudPath = {}
CloudPath.__index = CloudPath

-- normalized form: no empty segments, a trailing slash kept except
-- for the bucket itself
local function normalize(uri)
   local scheme, bucket, key = M.parse(uri)
   local parts = {}
   for seg in key:gmatch("[^/]+") do parts[#parts + 1] = seg end
   local dir = #parts > 0 and key:sub(-1) == "/"
   key = table.concat(parts, "/")
   return scheme .. "://" .. bucket .. (key ~= "" and ("/" .. key) or "")
      .. (dir and "/" or "")
end

--- Make a path.
-- @tparam ?tab fs the `fs` object the methods use; `nil` is enough
-- for pure path operations
-- @string uri a cloud URI; anything else raises an error
-- @treturn CloudPath
function M.new(fs, uri)
   return setmetatable({ fs = fs, _uri = normalize(uri) }, CloudPath)
end

--- A path in a bucket, bound to an `fs` object.
--
-- The methods that call the `fs` object return what the `fs` method
-- returns, including `nil, errmsg, info` on a failure; a path made
-- without an `fs` object raises an error there.
-- @type CloudPath

--- The URI. `tostring(path)` gives the same.
-- @treturn string
function CloudPath:uri() return self._uri end

CloudPath.__tostring = CloudPath.uri

--- Two paths are equal when their URIs are.
function CloudPath.__eq(a, b)
   return getmetatable(a) == CloudPath and getmetatable(b) == CloudPath
      and a._uri == b._uri
end

--- The scheme, e.g. `"s3"`.
-- @treturn string
function CloudPath:scheme()
   return (M.parse(self._uri))
end

--- The bucket (Azure: the container).
-- @treturn string
function CloudPath:bucket()
   local _, bucket = M.parse(self._uri)
   return bucket
end

--- The key, without a leading slash; `""` for the bucket itself.
-- The key of a directory path ends in `/`.
-- @treturn string
function CloudPath:key()
   local _, _, key = M.parse(self._uri)
   return key
end

--- The last component, without a trailing slash; the bucket for the
-- bucket itself.
-- @treturn string
function CloudPath:name()
   local key = self:key()
   if key == "" then return self:bucket() end
   return key:match("([^/]+)/?$")
end

--- The name without its last suffix: `"a.tar"` for `"a.tar.gz"`.
-- @treturn string
function CloudPath:stem()
   local name = self:name()
   local stem = name:match("^(.+)%.[^.]*$")
   return stem or name
end

--- The last suffix with its dot, `".gz"` for `"a.tar.gz"`, or `""`.
-- @treturn string
function CloudPath:suffix()
   local name = self:name()
   return name:match("^.+(%.[^.]*)$") or ""
end

--- The parent, a directory path with a trailing slash. The parent of
-- a key at the top level is the bucket, which has one form without a
-- slash (`s3://b`); the bucket's parent is the bucket itself.
-- @treturn CloudPath
function CloudPath:parent()
   local scheme, bucket, key = M.parse(self._uri)
   local parent = key:match("^(.*/)[^/]+/?$") or ""
   return M.new(self.fs, scheme .. "://" .. bucket .. "/" .. parent)
end

--- Join components to this path.
-- It makes no difference whether this path ends in `/`; a last
-- component that ends in `/` makes a directory path.
-- @string ... components; each may contain slashes
-- @treturn CloudPath
function CloudPath:join(...)
   local uri = self._uri
   for i = 1, select("#", ...) do
      local part = select(i, ...)
      if type(part) ~= "string" then
         error("path component must be a string", 2)
      end
      if part:find("^/") or part:find("://", 1, true) then
         error("cannot join an absolute path: '" .. part .. "'", 2)
      end
      uri = uri .. "/" .. part
   end
   return M.new(self.fs, uri)
end

--- `path / "name"` is `path:join("name")`.
function CloudPath.__div(a, b)
   return a:join(b)
end

-- the methods below call the fs object
local function fsOf(p)
   if not p.fs then error("this path has no fs object", 3) end
   return p.fs
end

--- `fs:exists` on this path.
-- @return as `fs:exists`
function CloudPath:exists() return fsOf(self):exists(self._uri) end

--- `fs:stat` on this path.
-- @return as `fs:stat`
function CloudPath:stat() return fsOf(self):stat(self._uri) end

--- `fs:ls` on this path.
-- @tab[opt] opts as for `fs:ls`
-- @return as `fs:ls`
function CloudPath:ls(opts) return fsOf(self):ls(self._uri, opts) end

--- `fs:glob` below this path.
-- @string pattern relative to this path, e.g. `"**/*.csv"`
-- @return as `fs:glob`
function CloudPath:glob(pattern)
   local base = self._uri
   if base:sub(-1) ~= "/" then base = base .. "/" end
   return fsOf(self):glob(base .. pattern)
end

--- `fs:read` on this path.
-- @tab[opt] opts as for `fs:read`
-- @return as `fs:read`
function CloudPath:read(opts) return fsOf(self):read(self._uri, opts) end

--- `fs:write` on this path.
-- @string data
-- @tab[opt] opts as for `fs:write`
-- @return as `fs:write`
function CloudPath:write(data, opts)
   return fsOf(self):write(self._uri, data, opts)
end

--- `fs:upload` to this path.
-- A directory path gets the file name appended.
-- @string localPath
-- @tab[opt] opts as for `fs:upload`
-- @return as `fs:upload`
function CloudPath:uploadFrom(localPath, opts)
   return fsOf(self):upload(localPath, self._uri, opts)
end

--- `fs:download` from this path.
-- @string localPath
-- @tab[opt] opts as for `fs:download`
-- @return as `fs:download`
function CloudPath:downloadTo(localPath, opts)
   return fsOf(self):download(self._uri, localPath, opts)
end

--- `fs:copy` from this path.
-- @param other a `CloudPath` or a URI; a directory gets the name of
-- this path appended
-- @tab[opt] opts as for `fs:copy`
-- @return as `fs:copy`
function CloudPath:copyTo(other, opts)
   return fsOf(self):copy(self._uri, tostring(other), opts)
end

--- `fs:rm` on this path.
-- @tab[opt] opts as for `fs:rm`
-- @return as `fs:rm`
function CloudPath:rm(opts) return fsOf(self):rm(self._uri, opts) end

--- `fs:presign` on this path.
-- @tab[opt] opts as for `fs:presign`
-- @return as `fs:presign`
function CloudPath:presign(opts)
   return fsOf(self):presign(self._uri, opts)
end

-- the metatable of paths, for tests and type checks
M.CloudPath = CloudPath

return M
