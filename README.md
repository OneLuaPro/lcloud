# lcloud

Cloud storage client for OneLuaPro: AWS S3, Azure Blob Storage and
Google Cloud Storage from Lua, behind one API.

lcloud is pure Lua for Lua 5.5 on Lua-cURLv3 and lua-openssl, with luv
for the clock; all of them come with OneLuaPro. It is distributed as
part of OneLuaPro under the MIT license.

## Quick start

```lua
local lcloud = require "lcloud"
local fs = lcloud.new()
assert(fs:auth("s3"))          -- credentials from the environment

local ok, err, info = fs:upload("data.csv", "s3://bucket/in/")
if not ok then print(err, info.kind) end

for _, e in ipairs(assert(fs:ls("s3://bucket/in/"))) do
   print(e.mode, e.size, e.uri)
end
print(assert(fs:read("s3://bucket/in/data.csv", { length = 100 })))
```

URIs have the form `scheme://bucket/key`: `s3://` for AWS S3 (and
S3-compatible services), `az://container/blob` for Azure and `gs://`
for Google Cloud Storage. A URI ending in `/` names a "directory".

## Credentials

`fs:auth(provider)` reads the same environment variables as the luasql
checks; `fs:auth(provider, cfg)` takes them from a table instead.

| Provider | Environment | Fields of `cfg` |
|---|---|---|
| `"s3"` | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, optionally `AWS_SESSION_TOKEN`, `AWS_REGION`, `AWS_ENDPOINT_URL` | `keyId`, `secret`, `sessionToken`, `region`, `endpoint`, `urlStyle` |
| `"azure"` | `AZURE_STORAGE_CONNECTION_STRING`, or the service principal `AZURE_TENANT_ID`, `AZURE_CLIENT_ID`, `AZURE_CLIENT_SECRET`, `AZURE_STORAGE_ACCOUNT` | `connectionString`; or `accountName` with `accountKey` or `sasToken`; or `tenantId`, `clientId`, `clientSecret`, `accountName`; optionally `endpoint`, `authority` |
| `"gcs"` | `GCS_HMAC_ACCESS_ID`, `GCS_HMAC_SECRET` (an HMAC key) | `keyId`, `secret`, optionally `endpoint`, `urlStyle` |

In a Windows command prompt:

```
set AWS_ACCESS_KEY_ID=...
set AWS_SECRET_ACCESS_KEY=...
set AWS_REGION=eu-central-1
lua myscript.lua
```

Several accounts of one provider need one `fs` object each.

## API

```lua
local fs = lcloud.new({ timeout = 60, retries = 3, proxy = nil })
fs:exists(uri)                   -- true or false
fs:stat(uri)                     -- size, modification, mode, etag, ...
fs:ls(uri, { recursive = true }) -- list of entries
for uri in fs:glob("s3://bucket/logs/**/*.csv") do print(uri) end
fs:upload(localPath, uri, { progress = function(done, total) end })
fs:download(uri, localPath)
fs:read(uri, { offset = 0, length = 1024 })
fs:write(uri, "data", { contentType = "text/plain" })
fs:copy(srcUri, dstUri)          -- also from one provider to another
fs:rm(uri, { recursive = true })
fs:presign(uri, { expires = 3600, method = "GET" })

local file = fs:path("az://container/export") / "2026" / "data.csv"
print(file:name(), file:suffix(), file:parent())
file:uploadFrom("data.csv")
```

Large files go up in parts; a failed or aborted upload is removed
from the provider. A progress function that returns `false` aborts the
transfer.

On Azure accounts with a hierarchical namespace (ADLS Gen2), real
folders count as "directories": `fs:exists` and `fs:stat` see them,
and `fs:rm` with `recursive = true` removes them too.

## Errors

Misuse of the API (wrong arguments, a URI of a provider without
`fs:auth`) raises an error. A failure of the service, the network or a
local file returns `nil, errmsg, info`. `info.kind` is the same for
all providers: `NotFound`, `AccessDenied`, `Auth`, `Conflict`,
`Invalid`, `Throttled`, `Server`, `Timeout`, `Transport`, `Aborted`
or `NotSupported`. `info` also has `provider`, `code` (the provider's
own code), `status`, `retryable` and `requestId`. Retryable failures
of idempotent requests are repeated by lcloud before they reach the
script. Messages never contain keys or signatures.

## Documentation

- [doc/design.md](doc/design.md): the design, the interface between
  the API and the backends, and what sets the providers apart
- The reference of all modules is LDoc: `ldoc .` in the repository
  root writes it to `doc/ldoc/index.html`.

## Tests

```
busted
luacheck lua spec tests
```

`busted` runs offline against fakes of the providers. Emulators (moto,
Azurite) and real accounts are used only when environment variables
ask for it; the live scripts in `tests/live/` test one scenario at a
time. See "Running the tests" in [doc/design.md](doc/design.md).
