-- LuaRocks package of lcloud, mainly for Linux and macOS. On Windows,
-- lcloud comes with OneLuaPro and is installed by its CMake build.

rockspec_format = "3.0"
package = "lcloud"
version = "scm-1"

source = {
   url = "git+https://github.com/OneLuaPro/lcloud.git",
   branch = "master",
}

description = {
   summary = "Cloud storage for Lua: AWS S3, Azure Blob Storage and "
      .. "Google Cloud Storage behind one API",
   detailed = [[
lcloud reads, writes, lists, copies and removes objects in AWS S3,
Azure Blob Storage and Google Cloud Storage through one API, with
multipart uploads, retries, progress and presigned URLs. It is pure
Lua on top of Lua-cURLv3 and lua-openssl. luv (or LuaSocket) for a
better clock and sleep, and lua-cjson for the token of an Azure
service principal, are used when they are installed.
]],
   homepage = "https://github.com/OneLuaPro/lcloud",
   license = "MIT",
   labels = { "cloud", "s3", "azure", "gcs", "storage" },
}

dependencies = {
   "lua >= 5.4",
   "lua-curl >= 0.3.13",
   "openssl >= 0.7",
}

build = {
   type = "builtin",
   modules = {
      ["lcloud"] = "lua/lcloud/init.lua",
      ["lcloud.path"] = "lua/lcloud/path.lua",
      ["lcloud.core.crypto"] = "lua/lcloud/core/crypto.lua",
      ["lcloud.core.errors"] = "lua/lcloud/core/errors.lua",
      ["lcloud.core.http"] = "lua/lcloud/core/http.lua",
      ["lcloud.core.stream"] = "lua/lcloud/core/stream.lua",
      ["lcloud.core.util"] = "lua/lcloud/core/util.lua",
      ["lcloud.core.xml"] = "lua/lcloud/core/xml.lua",
      ["lcloud.backend.azure"] = "lua/lcloud/backend/azure.lua",
      ["lcloud.backend.gcs"] = "lua/lcloud/backend/gcs.lua",
      ["lcloud.backend.s3"] = "lua/lcloud/backend/s3.lua",
   },
}
