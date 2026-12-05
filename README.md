# lcloud
Cloud storage client for OneLuaPro: AWS S3, Azure Blob Storage and Google Cloud Storage from Lua.

lcloud is pure Lua on Lua-cURLv3, lua-openssl and luv, all part of
OneLuaPro.

```lua
local lcloud = require "lcloud"
local fs = lcloud.new()
assert(fs:auth("s3"))          -- credentials from the environment
local ok, err, info = fs:upload("data.csv", "s3://bucket/in/")
if not ok then print(err, info.kind) end
```

Status: the shared core and the public API are in place; the backends
for S3 and Azure are under way. The design and the interface between
the parts are in [doc/design.md](doc/design.md).

Tests: `busted` and `luacheck lua spec tests` in the repository root.
