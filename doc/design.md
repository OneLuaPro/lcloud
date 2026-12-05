# lcloud design: provider interface

This is the contract between the parts of lcloud. All threads of work
(core, backends, tests, documentation) follow it. A change to it comes
as a pull request like any other change.

## Purpose and layers

lcloud is pure Lua on Lua-cURLv3, lua-openssl and luv (decided
2026-12-05, backed by probes against AWS S3 and Azure on Windows 10 and
Windows 7). It has three layers: the public API, a shared core and one
backend per provider. Backends never talk to curl or OpenSSL directly,
only through the core.

- **API** (`lcloud`, `fs:*`, `CloudPath`): what user scripts see. It
  picks the backend by URI scheme (`s3://`, `az://`, `gs://`) and
  implements the strategies: single or multipart upload, recursive `ls`
  and `rm`, `glob`, copies across providers.
- **Core** (`lcloud.core.*`): HTTP, streaming, retries, progress and
  abort, XML, crypto, the error table. The same for all providers.
- **Backends** (`lcloud.backend.s3`, `.azure`, `.gcs`): signing, URLs
  and response formats of one provider. They provide exactly the
  functions of "Backend interface", nothing more.

Dependencies: only modules of OneLuaPro (Lua-cURLv3, lua-openssl, luv,
optionally lua-cjson). luv gives the clock and sleeps below a second;
without it, `util` falls back to LuaSocket or to whole seconds. No C
parts unless a measurement shows a bottleneck.

## Files and ownership

Each file has exactly one owner. Whoever needs to change a file of
someone else tells the architect.

| File | Content | Owner |
|---|---|---|
| `lua/lcloud/init.lua` | `lcloud.new`, `fs:*`, choice of backend, strategies | architect |
| `lua/lcloud/path.lua` | `CloudPath` | architect |
| `lua/lcloud/core/http.lua` | requests over Lua-cURLv3, retries, proxy, CA | architect |
| `lua/lcloud/core/stream.lua` | sources, sinks, progress | architect |
| `lua/lcloud/core/xml.lua` | small XML reader and writer | architect |
| `lua/lcloud/core/crypto.lua` | SHA-256, HMAC, MD5, Base64, hex | architect |
| `lua/lcloud/core/util.lua` | URI encoding, query strings, time formats | architect |
| `lua/lcloud/core/errors.lua` | error table, `kind` values, masking | architect |
| `lua/lcloud/backend/s3.lua` | AWS S3 and S3-compatible services | devel-aws |
| `lua/lcloud/backend/azure.lua` | Azure Blob Storage | devel-azure |
| `lua/lcloud/backend/gcs.lua` | thin layer over `s3.lua` | devel-gcs |
| `spec/core_*_spec.lua`, `spec/contract.lua`, `spec/lcloud_spec.lua`, `spec/path_spec.lua`, `spec/support/*` (except fakes) | core tests, shared contract test | architect |
| `spec/backend_<provider>_spec.lua` | offline tests of a backend | test-\<provider\> |
| `spec/support/fake<Provider>.lua` | fake of a provider behind `core.http`, for offline tests | test-\<provider\> |
| `tests/live/<provider>.lua` | live tests against real accounts | test-\<provider\> |
| `config.ld`, `README.md`, `doc/manual.md`, this document | LDoc configuration and user documentation | doc thread at the end |

Code is commented in US English, documented with LDoc and passes
luacheck without warnings (`.luacheckrc`, 80 columns). `ldoc .` in the
repository root builds the reference into `doc/ldoc/` (not committed)
and must run without warnings. Section rules in code are plain
comments (`-- ----...`), since LDoc reads a line of dashes as the start
of a doc comment.

## Shared core

The core does everything that does not depend on the provider. It is
internal (`lcloud.core.*`) and not part of the public API.

### HTTP

`local c = http.new{provider = "s3", proxy = ..., timeout = ...,
retries = ...}` makes a client; a backend makes one in `new` from its
`opts`. `c:request(req)` returns `status, headers, body`, or
`nil, errmsg, info` when no response came. Fields of `req`:

- `method`, `url`, `headers` (table, names as sent; `false` skips one)
- `body` (string) or `source` (see below); a `PUT` or `POST` without
  either sends `Content-Length: 0`
- `sink` (function for the body of a **2xx** response; without a sink,
  the body comes back as a string; an error document never reaches the
  sink, it comes back as `body`)
- `progress` (function `done, total`; `false` aborts)
- `idempotent` (set by backends; only then does the core repeat)

The core suppresses curl's own headers (`Content-Type`, `Expect`,
`Accept`), sets the CA bundle (`CURL_CA_INFO`, `CURL_CA_BUNDLE`), proxy,
time limits and buffer sizes, reuses connections and returns response
headers with lower-case names. Any HTTP status is returned as is; the
backend maps it to a failure.

**Retries.** A request is repeated when `idempotent` is set, the
failure is retryable (a `Throttled`, `Server`, `Timeout` or `Transport`
failure, or status 408, 429, 500, 502, 503, 504), no bytes went to the
`sink` yet and the source, if any, can `rewind()`. There are up to
`retries` repeats (default 3). The wait doubles from 0.5 s with some
randomness, up to 30 s; `Retry-After` wins, also capped at 30 s. A
timeout means no progress for `timeout` seconds (default 60), not a
limit on the whole transfer; the same value limits connecting.

### Sources and sinks

A source is a table `{size, read(n), rewind()}`; `read` returns a
string, `nil` at the end, or `nil, errmsg` on a local failure.
`stream.fileSource(path, offset, size, alg)` and
`stream.stringSource(s, alg)` come with the core; with `alg` (e.g.
`"sha256"`, `"md5"`) they keep a digest, available from `digest()`
after the last byte. A file source also has `close()`. A sink is a
function `sink(chunk)` that returns nothing to go on, or
`nil, errmsg[, info]` to stop. `stream.collector(limit)` and
`stream.fileSink(path)` come with the core, plus `stream.fileSize` and
`stream.localFailure` for failures of local files.

### Progress and abort

`stream.progress(fn, total)` adds up the bytes of all parts of a
transfer sequence and calls the user's function at most every 100 ms,
plus once for the last byte. `tracker:part(base)` gives the progress
function of one transfer, `tracker:at(done)` reports a position after
a part. `false` from the user's function aborts;
the result is `nil, "aborted", {kind = "Aborted"}`. The API also
removes an unfinished multipart upload.

### XML, crypto and formats

`xml.parse(s)` returns nodes `{name, kids, text}`, with `xml.find`,
`xml.text`, `xml.all`, `xml.errorOf` (code and message of an error
document), `xml.escape`, `xml.node` and `xml.write`. No DTD, no CDATA,
attributes are skipped.

`crypto.sha256`, `sha256Hex`, `hmac`, `md5`, `base64`, `unbase64`,
`hex`, `unhex`, `newDigest`, `random`; `util.uriEncode(s, keepSlash)`,
`util.uriDecode`, `util.queryString(t)`, `util.amzDate()`,
`util.httpDate()`, `util.isoDate()`, `util.parseHttpDate`,
`util.parseIsoDate`, `util.timegm`, `util.var`, `util.now`,
`util.sleep`, `util.copy`. SHA-256 with LibreSSL is slow (about
200 MB/s), so S3 signs large uploads with `UNSIGNED-PAYLOAD`.

## Backend interface

A backend is a module with `new(cfg, opts)`, which returns an object
with the methods below (called with `:`). `opts` holds `proxy`,
`timeout` and `retries` for `http.new`. Each method returns the given
value on success and `nil, errmsg, info` on a failure of the service.
Wrong arguments raise `error()`. For Azure, `bucket` is the container;
`key` is the object name without a leading slash.

| Method | Arguments | Returns |
|---|---|---|
| `new(cfg, opts)` | `cfg` from `fs:auth`, `opts` with `proxy`, `timeout`, `retries` | backend object |
| `head(bucket, key)` | | `{size, modification, etag, contentType, metadata}`; `directory = true` for a real folder (see below) |
| `get(bucket, key, o)` | `o.sink`, `o.range = {first, last}` (bytes from 0, `last` included; optional: to the end), `o.progress` | without `sink` the content as a string, else `true` |
| `put(bucket, key, src, o)` | `src` string or source; `o.contentType`, `o.metadata`, `o.progress` | `{etag}` |
| `delete(bucket, key)` | | `true`, also when the object was missing |
| `list(bucket, prefix, o)` | `o.delimiter`, `o.maxKeys`, `o.token` | `{items, prefixes, next}`; `items[i] = {key, size, modification, etag}`; `prefixes[i]` is a string ending in the delimiter; `next` is the token of the next page or `nil` |
| `copy(sb, sk, db, dk)` | source and target at the same provider | `true` (on the server) |
| `mpCreate(bucket, key, o)` | like `put` | upload handle |
| `mpPart(h, n, src, progress)` | part `n` from 1, a source of fixed size, a progress function or `nil` | `true` |
| `mpComplete(h)` | | `{etag}` |
| `mpAbort(h)` | | `true`, only once nothing is left open (Azure: see below) |
| `presign(bucket, key, o)` | `o.expires` (seconds), `o.method` (`GET` or `PUT`) | URL; no request is sent |
| `deleteTree(bucket, prefix)` (optional) | `prefix` ends in `/`, or `""` for the whole bucket | `true` once everything below `prefix` is gone, real folders included |

Plus the table `limits` with `minPart`, `maxPart`, `maxParts`,
`maxSinglePut` (bytes). The API chooses between `put` and the `mp*`
methods from it; a backend never decides that itself.

Rules for all backends:

- `modification` is a number as from `os.time()` (UTC), matching
  `lfs.attributes`; `util.parseIsoDate` and `util.parseHttpDate` give it.
- `etag` without quotes.
- `metadata` is a table `{name = value}` with lower-case names without
  the provider's prefix.
- Every request goes through `core.http`; `idempotent` is set for
  `GET`, `HEAD`, `DELETE` and for `PUT` with a source that can rewind.
- When a provider cannot do something (e.g. `presign` with an Azure AD
  token), the method returns `nil, errmsg, {kind = "NotSupported"}`.
- Secrets never show up in messages: a backend adds its keys, tokens
  and secrets to an `errors.newMasker()` and masks every `errmsg`.

**Real folders.** An Azure account with a hierarchical namespace
(ADLS Gen2) has folders as entries of their own: writing `a/b/c.txt`
creates `a` and `a/b`, a folder can only be deleted once it is empty,
and deleting the files leaves the folders behind. lcloud keeps the
object-store view (decided 2026-12-05):

- `list` returns objects only; a backend drops real folders from
  `items` (Azure: `hdi_isfolder` in the metadata). With a delimiter,
  a folder with entries still shows up in `prefixes`. Because of the
  filter a page may be empty while `next` is set.
- `head` on a real folder returns `directory = true`; `fs:stat` then
  gives `mode = "directory"` and `fs:exists` is true, also for an
  empty folder.
- A backend with real folders implements `deleteTree`, which removes
  everything below a prefix, children before parents, folders
  included, and last the real folder named by the prefix itself
  (`a/b` for `a/b/`). `fs:rm` with `recursive = true` uses it; without it, the
  API deletes the listed objects in descending key order (children
  first) and then the object itself.

**Presigned URLs.** S3 and GCS sign the URL with the key and accept
at most 7 days (`s3.maxExpires`); more raises `error()`. Azure makes a
service SAS with an account key (permission `r` for `GET`, `cw` for
`PUT`); with a SAS token it returns the URL with that token as it is,
which ignores `expires` and `method`; with a service principal it
returns `NotSupported`. A `PUT` to an Azure URL must send
`x-ms-blob-type: BlockBlob`.

Azure cannot delete single uncommitted blocks. Its `mpAbort` removes
them when no blob exists under the key (by committing an empty block
list and deleting the blob); an existing blob is left untouched, and
Azure drops its uncommitted blocks after a week.

`spec/support/memory.lua` is an in-memory backend that follows this
interface; it is the reference for the shape of the results.

## Error model

Misuse of the API raises `error()`; a failure of the service, the
network or a local file comes back as `nil, errmsg, info`. `info` is a
table:

- `provider`: `"s3"`, `"azure"`, `"gcs"`, or `"local"` for local files
- `kind`: a provider-neutral category (table below); scripts test this
- `code`: the provider's code, unchanged (`NoSuchKey`, `BlobNotFound`,
  ...)
- `status`: the HTTP status, if there was a response
- `retryable`: whether a new attempt makes sense
- `requestId`: the provider's request id, for support

| `kind` | When | `retryable` | S3 example | Azure example |
|---|---|---|---|---|
| `NotFound` | object or bucket missing | no | `NoSuchKey` | `BlobNotFound` |
| `AccessDenied` | rights missing | no | `AccessDenied` | `AuthorizationPermissionMismatch` |
| `Auth` | key or signature wrong, token expired | no | `SignatureDoesNotMatch` | `AuthenticationFailed` |
| `Conflict` | condition or state does not fit | no | `PreconditionFailed` | `ConditionNotMet` |
| `Invalid` | request rejected by the service | no | `InvalidArgument` | `InvalidHeaderValue` |
| `Throttled` | too many requests | yes | `SlowDown` | `ServerBusy` |
| `Server` | failure at the provider (5xx) | yes | `InternalError` | `InternalError` |
| `Timeout` | time limit hit | yes | | |
| `Transport` | connection, DNS, TLS, proxy | yes | | |
| `Aborted` | aborted by `progress` | no | | |
| `NotSupported` | the provider cannot do this | no | | |

The mapping of `code` and `status` to `kind` lives in the backend
(`errors.kindOfStatus` is a fallback); the core provides it for
`Timeout`, `Transport` and `Aborted` from the curl errors. Local
failures use `provider = "local"` with `NotFound`, `AccessDenied` or
`Invalid` (codes `ReadError`, `WriteError`, `TooLarge`).

## Configuration and sign-in

`fs:auth(provider, cfg)` passes `cfg` unchanged to `backend.new`. The
fields are lowerCamelCase. Without `cfg`, the backend reads the same
environment variables as the luasql checks.

| Provider | Fields of `cfg` | Without `cfg`, from the environment |
|---|---|---|
| `s3` | `keyId`, `secret`, `sessionToken`, `region`, `endpoint`, `urlStyle` (`"vhost"` or `"path"`) | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, `AWS_REGION`, `AWS_ENDPOINT_URL` |
| `azure` with key | `connectionString` (with `AccountKey` or `SharedAccessSignature`), or `accountName` + `accountKey` | `AZURE_STORAGE_CONNECTION_STRING` |
| `azure` with SAS | `accountName` + `sasToken` | |
| `azure` with service principal | `tenantId`, `clientId`, `clientSecret`, `accountName` | `AZURE_TENANT_ID`, `AZURE_CLIENT_ID`, `AZURE_CLIENT_SECRET`, `AZURE_STORAGE_ACCOUNT` |
| `gcs` | `keyId`, `secret` (HMAC key), `endpoint`, `urlStyle` | `GCS_HMAC_ACCESS_ID`, `GCS_HMAC_SECRET` |

Optional fields and fallbacks beyond this table (accepted 2026-12-05):

- `s3`: `AWS_DEFAULT_REGION` when `AWS_REGION` is unset, and
  `AWS_ENDPOINT_URL_S3` before `AWS_ENDPOINT_URL`, as the AWS SDKs do.
  `region` defaults to `"us-east-1"`. `urlStyle` defaults to `"vhost"`
  on AWS and to `"path"` with an `endpoint`; a bucket with a dot in its
  name uses path style on HTTPS, since its host name would not match
  the certificate.
- `gcs`: `endpoint` (default `https://storage.googleapis.com`, e.g.
  for an emulator) and `urlStyle` (default `"path"`). Other fields
  raise `error()`. The backend derives from `s3.lua` through
  `s3.new(cfg, opts, flavor)`; the flavor holds the provider name,
  error codes, metadata prefixes and request id headers.
- `azure`: `endpoint` (the blob endpoint URL, also in path style as
  with Azurite; needed for sovereign clouds and emulators) and
  `authority` (the Azure AD host, default
  `https://login.microsoftonline.com`). From the environment,
  `AZURE_STORAGE_CONNECTION_STRING` wins over the four variables of
  the service principal.

`cfg` of the wrong type or with wrong fields raises `error()`. When
`cfg` is missing and the environment holds no credentials, `new`
returns `nil, errmsg, {kind = "Auth", code = "NoCredentials"}`, and
`fs:auth` passes that on: a missing variable is a matter of the
machine, not a bug in the script.

### Google Cloud Storage

GCS is the S3 backend with the flavor of `lcloud.backend.gcs` against
the XML API (`https://storage.googleapis.com`, region `"auto"`, path
style), signed with an HMAC key. What differs from S3:

- `info.provider` is `"gcs"`, also for transport failures; GCS's own
  error codes (`InvalidSecurity`, `RateLimitExceeded`, ...) map to a
  `kind`, the rest as for S3.
- Metadata comes back as `x-goog-meta-*`; the request id is in
  `x-guploader-uploadid`.
- Deleting a missing object answers 404 `NoSuchKey`; `delete` returns
  `true` as for S3.
- An expired presigned URL is refused with 400 `ExpiredToken` (S3:
  403).
- The limits of S3 are kept, although GCS takes larger single uploads.
  GCS keeps the parts of an unfinished multipart upload without a time
  limit and bills them; the API aborts a failed upload, and the live
  tests check that none is left open.

The service principal is part of version 1 (decided 2026-12-05). The
probes showed that the Azure AD token takes a single request in Lua.
The backend renews it shortly before it expires. With a token,
`presign` returns `NotSupported` until a user delegation SAS is added.

## Public API

```lua
local lcloud = require "lcloud"
local fs = lcloud.new({ proxy = nil, timeout = 60, retries = 3,
                        chunkSize = 8 * 1024 * 1024,
                        maxReadBytes = 100 * 1024 * 1024 })
fs:auth("s3", cfg)                 --> true; or fs:auth("s3") for the
                                   --    environment

fs:exists(uri)                     --> boolean
fs:stat(uri)                       --> {size, modification, mode, etag,
                                   --    contentType, metadata}
fs:ls(uri, {recursive = false})    --> list of {uri, key, name, size,
                                   --    modification, etag, mode}
fs:glob(pattern)                   --> iterator over URIs (and entries)
fs:upload(localPath, uri, opts)    --> true; opts: contentType, metadata,
                                   --    progress, chunkSize
fs:download(uri, localPath, opts)  --> true; opts: progress
fs:read(uri, opts)                 --> string; opts: offset, length,
                                   --    maxBytes (maxReadBytes), progress
fs:write(uri, data, opts)          --> true; opts as for upload
fs:copy(src, dst, opts)            --> true; on the server within one
                                   --    provider, else through a temp
                                   --    file; opts: progress
fs:rm(uri, {recursive = false})    --> true; a URI ending in "/" needs
                                   --    recursive = true
fs:presign(uri, {expires = 3600, method = "GET"}) --> URL
fs:path(uri)                       --> CloudPath

local file = fs:path("s3://bucket/export/") / "data" / "a.zip"
file:scheme() file:bucket() file:key() file:join("a", "b")
file:name() file:stem() file:suffix() file:parent() file:uri()
file:exists() file:stat() file:ls() file:glob("*.csv") file:read()
file:write(data) file:uploadFrom(p) file:downloadTo(p) file:copyTo(o)
file:rm() file:presign()
```

Every method that talks to a provider returns `nil, errmsg, info` on a
failure, as in "Error model". A URI ending in `/`, or naming only the
bucket, is a "directory": `fs:read`, `write`, `download` and
`presign` raise `error()` for it, `fs:upload` and `fs:copy` append the
file name. The CloudPath methods that call `fs` return what `fs`
returns.

Several accounts of one provider use several `fs` objects. `fs:open()`
is postponed until there is a concrete use.

## Process and conformance

The threads work against this document; every change comes as a pull
request that Kritzel reviews.

- **Architect:** core, `init.lua`, `path.lua` and the contract test
  `spec/contract.lua` as the first pull request. The contract test runs
  the scenarios of the probes against a backend (basic functions,
  listing with pages, errors, presign, multipart upload, abort) and
  checks the results against the tables above.
- **devel-aws and devel-azure** (in parallel): one backend each,
  starting from `s3.lua` and `azure.lua` of the probes.
- **test-aws and test-azure** (in parallel): offline tests with busted
  against a mocked `core.http`, plus live tests through the
  environment variables, sparingly (small objects, large files only on
  request).
- **devel-gcs and test-gcs:** only once `s3.lua` is stable and a GCS
  account with an HMAC key exists.
- **doc thread** at the end: checks that LDoc and code agree.

A backend conforms when it passes `spec/contract.lua` against its live
account or its emulator (moto for S3, Azurite for Azure), passes
luacheck without warnings and uses only `core.*` instead of curl or
OpenSSL directly. The architect checks this on every pull request of
the devel threads.

The contract expects the bucket or container to exist. Creating it on
an emulator (moto, Azurite) is the job of the backend spec
(`spec/backend_<provider>_spec.lua`, test threads), not of the
contract. A backend spec runs the contract like this:

```lua
require("spec.contract")({
   name = "s3 against moto",
   provider = "s3",
   bucket = "lcloud-test",
   new = function()
      return require("lcloud.backend.s3").new({ endpoint = ..., ... }, {})
   end,
})
```

## Decisions on the former open questions (2026-12-05)

- Field names are lowerCamelCase (`keyId`, `accountName`).
- `delete` of a missing object returns `true`, as S3 does; `rm` can be
  repeated.
- `fs:auth("s3")` without a table reads the environment variables
  listed above.
- Parallel parts come after version 1, through curl's multi interface
  in the core, without Lanes.
- This document lives in the repository as `doc/design.md`.
- Proxy: not tested against a real proxy, since none is at hand. The
  live scripts of S3 and GCS have a scenario `proxy` for
  `LCLOUD_TEST_PROXY`.
- GCS (decided 2026-12-05): the HMAC key comes from
  `GCS_HMAC_ACCESS_ID` and `GCS_HMAC_SECRET`; the live tests use
  `GCS_TEST_URL` (`gs://bucket/object`), as `AWS_TEST_S3_URL` for S3.
  Google names the two parts of an HMAC key "access ID" and "secret".

## Running the tests

```
busted
luacheck lua spec tests
ldoc .
```

`spec/core_http_spec.lua` starts a small local HTTP server
(`spec/support/server.lua`) with the same Lua interpreter; it needs
luv. Without further variables, `busted` runs offline only: the
backends talk to fakes of `core.http` (`spec/support/fake*.lua`).

Emulators and real accounts are used only when variables ask for
them. Credentials come from the environment only, under the names of
the luasql checks:

| Variable | Used by |
|---|---|
| `LCLOUD_TEST_MOTO` | URL of moto (e.g. `http://127.0.0.1:5000`): contract of S3 against moto |
| `LCLOUD_TEST_AZURITE` | blob endpoint of Azurite (default `http://127.0.0.1:10000/devstoreaccount1`); `0` skips Azurite |
| `LCLOUD_TEST_LIVE` | `1`: contract against the real accounts below |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, `AWS_REGION`, `AWS_ENDPOINT_URL` | S3 key and region |
| `AWS_TEST_S3_URL` | `s3://bucket/object`: the bucket takes test objects, the object is only read; `AWS_TEST_S3_BUCKET` names the bucket instead |
| `AZURE_STORAGE_CONNECTION_STRING` | Azure account key (or SAS) |
| `AZURE_TENANT_ID`, `AZURE_CLIENT_ID`, `AZURE_CLIENT_SECRET`, `AZURE_STORAGE_ACCOUNT` | Azure service principal |
| `AZURE_TEST_CONTAINER`, `AZURE_TEST_BLOB` | the container (default `duckdbtest`) and an existing blob in it, only read |
| `GCS_HMAC_ACCESS_ID`, `GCS_HMAC_SECRET` | GCS HMAC key |
| `GCS_TEST_URL` | `gs://bucket/object`, as `AWS_TEST_S3_URL` |
| `LCLOUD_TEST_PROXY` | a proxy URL for the scenario `proxy` of the live scripts |
| `CURL_CA_INFO`, `CURL_CA_BUNDLE` | the CA bundle, when curl needs one |

The live scripts `tests/live/s3.lua`, `azure.lua` and `gcs.lua` run
scenario by scenario (`--scenario <name>`, `--size-mb <n>` for a large
file) from the repository root, e.g.
`lua tests/live/s3.lua --scenario basic`. They need argparse, keep
their objects below `lcloud_live/<random>/` and remove them at the
end. The header of each script lists its scenarios and what they
move.
