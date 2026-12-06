# lcloud

Cloud storage client for Lua: AWS S3, Azure Blob Storage and Google
Cloud Storage behind one API.

lcloud is pure Lua for Lua 5.5. It needs Lua-cURLv3 and lua-openssl;
luv is optional and gives a finer clock for retries. It is released
under the MIT license.

## Quick start

```lua
local lcloud = require("lcloud")
local fs = lcloud.new()
assert(fs:auth("s3"))          -- credentials from the environment

local ok, err, info = fs:upload("data.csv", "s3://bucket/in/")
if not ok then print(err, info.kind) end

for _, e in ipairs(assert(fs:ls("s3://bucket/in/"))) do
   print(e.mode, e.size, e.uri)
end
```

URIs have the form `scheme://bucket/key`: `s3://` for AWS S3 (and
S3-compatible services), `az://container/blob` for Azure and `gs://`
for Google Cloud Storage.

## Documentation

The documentation is published at
<https://oneluapro.github.io/lcloud/>: a manual (Introduction,
Credentials, Common tasks, Error handling, Cloud services, Testing,
Design), the reference of the public API and examples. Its sources
are in `doc/ldoc`.

CMake builds it with LDoc and installs it to `share/doc/lcloud`
(option `LCLOUD_BUILD_DOC`, default on). To build it by hand in the
root of the repository:

```
ldoc -c doc/ldoc/config.ld -d build/doc .
```

## Tests

```
busted
luacheck lua spec tests doc/ldoc/examples
```

`busted` runs offline against fakes of the cloud services. Emulators and
real accounts are used only when environment variables ask for it; see
the topic "Testing" of the manual.
