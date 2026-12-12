# Design

This topic is for contributors: how lcloud is built and what a backend
has to provide. Scripts need only the public API in the modules
`lcloud` and `lcloud.path`.

## Layers

lcloud is pure Lua on Lua-cURLv3 and lua-openssl. It has three
layers:

- **API** (`lcloud`, `lcloud.path`): what scripts see. It picks the
  backend by the scheme of the URI and implements everything that is
  the same for all providers: single or multipart upload, recursive
  `ls` and `rm`, `glob`, copies between providers, directories.
- **Core** (`lcloud.core.*`): HTTP, streaming, retries, progress and
  abort, XML, crypto and the error table.
- **Backends** (`lcloud.backend.*`): signing, URLs and response
  formats of one provider. A backend talks to the network only through
  the core, never to curl or OpenSSL directly.

Optional modules: luv gives a monotonic clock and sleeps below a
second; without it, lcloud falls back to LuaSocket, and without both
to whole seconds and a busy wait. lua-cjson reads the token response
of an Azure service principal; without it, a small pattern reader
does. C code is added only where a measurement shows a bottleneck.

## Source layout

- `lua/lcloud/init.lua`: `lcloud.new`, the `fs` object, the choice of
  the backend and the strategies of the API.
- `lua/lcloud/path.lua`: URI parsing and `CloudPath`.
- `lua/lcloud/core/`: `http.lua` (requests over Lua-cURLv3, retries,
  proxy, CA bundle), `stream.lua` (sources, sinks, progress),
  `xml.lua` (a small XML reader and writer), `crypto.lua` (SHA-256,
  HMAC, MD5, Base64, hex), `util.lua` (URI encoding, query strings,
  dates, clock), `errors.lua` (the `info` table, kinds, masking of
  secrets).
- `lua/lcloud/backend/`: `s3.lua` (AWS S3 and S3-compatible
  services), `azure.lua` (Azure Blob Storage), `gcs.lua` (a flavor of
  `s3.lua` for Cloud Storage).
- `spec/`: the offline tests for busted, the contract test
  `contract.lua`, and in `support/` the fakes of the providers, a local
  HTTP server and the in-memory backend `memory.lua`.
- `tests/live/`: scripts that test against real accounts.
- `doc/ldoc/`: this documentation: `config.ld`, the manual, the
  examples and the style sheet.

## Core

`http.new(opts)` makes a client; `client:request(req)` sends one
request and returns `status, headers, body`, or `nil, errmsg, info`
when no response came. Any HTTP status is returned as it is; mapping
it to a failure is the job of the backend. The request body comes
from a string or a *source*, the response body goes to a string or a
*sink*; an error document never reaches the sink. The core repeats a
request only when the backend marked it `idempotent` and no byte
reached the sink yet (see @{04-error-handling.md|Error handling} for
the rules). `req.onHeaders(status, headers)` sees the headers of a
success before the first byte goes to the sink; its `nil, msg, info`
stops the transfer. The core knows nothing of ranges or ETags: it is
the API that resumes a broken download, with the help of `get`.

A source is a table `{size, read(n), rewind()}`, a sink a function
`sink(chunk)`; `stream` makes them from files and strings and can
keep a digest of the bytes on the way. `stream.progress` adds up the
bytes of all parts of a transfer and calls the progress function of
the script at most every 100 ms.

`xml`, `crypto` and `util` hold what the backends share to build
requests and read responses. The details are in the LDoc comments of
each module in `lua/lcloud/core/` and `lua/lcloud/backend/`.

## Backend interface

A backend is a module with `new(cfg, opts)`. `cfg` comes unchanged
from `fs:auth`; `opts` holds `proxy`, `caInfo`, `timeout` and
`retries` for `http.new`. `new` returns an object with the methods
below and a table `limits` (`minPart`, `maxPart`, `maxParts`,
`maxSinglePut`, in bytes).
The API chooses between `put` and the multipart methods from
`limits`; a backend never decides that itself.

<table>
<tr><th>Method</th><th>Returns</th></tr>
<tr><td><code>head(bucket, key)</code></td>
<td><code>{size, modification, etag, contentType, metadata}</code>;
<code>directory = true</code> for a real folder</td></tr>
<tr><td><code>get(bucket, key, o)</code></td>
<td>the content as a string, or <code>true</code> with
<code>o.sink</code>; <code>o.range = {first, last}</code>,
<code>o.progress</code>, <code>o.ifVersion</code>,
<code>o.onMeta</code> (below)</td></tr>
<tr><td><code>put(bucket, key, src, o)</code></td>
<td><code>{etag}</code>; <code>src</code> is a string or a source;
<code>o.contentType</code>, <code>o.metadata</code>,
<code>o.progress</code></td></tr>
<tr><td><code>delete(bucket, key)</code></td>
<td><code>true</code>, also when the object was missing</td></tr>
<tr><td><code>list(bucket, prefix, o)</code></td>
<td><code>{items, prefixes, next}</code>, one page;
<code>o.delimiter</code>, <code>o.maxKeys</code>,
<code>o.token</code></td></tr>
<tr><td><code>copy(sb, sk, db, dk)</code></td>
<td><code>true</code>; a copy on the server</td></tr>
<tr><td><code>mpCreate(bucket, key, o)</code></td>
<td>a handle of a multipart upload</td></tr>
<tr><td><code>mpPart(h, n, src, progress)</code></td>
<td><code>true</code>; part <code>n</code>, from 1; <code>src</code>
is a string or a source, as with <code>put</code></td></tr>
<tr><td><code>mpComplete(h)</code></td><td><code>{etag}</code></td></tr>
<tr><td><code>mpAbort(h)</code></td>
<td><code>true</code> once nothing is left open</td></tr>
<tr><td><code>presign(bucket, key, o)</code></td>
<td>a URL; <code>o.expires</code>, <code>o.method</code>; no request
is sent</td></tr>
<tr><td><code>deleteTree(bucket, prefix)</code></td>
<td>optional: <code>true</code> once everything below
<code>prefix</code> is gone; for real folders (Azure) or a delete of
many objects per request (S3 <code>DeleteObjects</code>)</td></tr>
<tr><td><code>bucketError(bucket)</code></td>
<td>optional: a message when the backend refuses the bucket name,
else <code>nil</code>; <code>fs</code> raises it as an error at its
caller before any other method (S3 and GCS allow only
<code>A-Z a-z 0-9 . _ -</code>)</td></tr>
</table>

Every method returns `nil, errmsg, info` on a failure of the service
and raises an error for wrong arguments. In addition:

- `modification` is a number as from `os.time()` (UTC), `etag` comes
  without quotes, `metadata` has lower-case names without the
  provider's prefix.
- Every request goes through `core.http`, with `idempotent` set for
  `GET`, `HEAD` and `DELETE`, for a `PUT` with a string body or a
  source that can rewind (also a part or a block), for a copy on the
  server and for finishing a multipart upload (S3
  `CompleteMultipartUpload`, Azure `Put Block List`). Starting an S3
  multipart upload (`POST ?uploads`) is not idempotent: a repeat
  would leave a second upload open.
- When a repeated S3 or Cloud Storage `CompleteMultipartUpload`
  answers `NoSuchUpload`, an earlier attempt may have finished with
  its answer lost. The backend then checks the object with `HEAD`:
  the size must be the sum of the parts and the ETag the multipart
  ETag of the parts (`md5` of the binary part MD5s, then `-N`); if the
  part ETags are no MD5 (SSE-KMS), a time of change after the start of
  the upload by the clock of the server takes its place. Azure needs
  no such check: `Put Block List` names the blocks as `Latest`, so a
  repeat after a success commits the same content again.
- The backend maps the provider's code and status to a `kind`;
  something the provider cannot do fails with kind `NotSupported`.
- Keys, tokens and secrets go into an `errors.newMasker()`, which
  masks every message.
- `list` returns objects only; real folders show up in `prefixes` at
  most.
- `get` calls `o.onMeta(meta)` before the first byte, also for an
  empty body, with `meta = {version, size, first}`: `version` is the
  strong ETag without quotes (none for a weak or missing one), `size`
  the size of the whole object, `first` the first byte of the body.
  Its `nil, msg, info` stops the transfer before any byte reaches the
  sink. `o.ifVersion` asks for the object only if it is still that
  version (S3, Cloud Storage and Azure: `If-Match` with the ETag);
  otherwise `get` fails with kind `Conflict` and status 412, with the
  provider's code (`PreconditionFailed`, `ConditionNotMet`). With
  `o.range`, the backend checks that a 206 came from the first byte
  asked for (a 200 is fine only for `{0}`, which asks for the whole
  object); anything else fails with kind `Server`, code `BadResponse`,
  not retryable. The API uses this to resume a
  download that breaks off (see `getResumable` in `init.lua`).

The in-memory backend `spec/support/memory.lua` follows this interface
and is the reference for the shape of the results. A backend conforms
when it passes `spec/contract.lua` against an emulator or a real
account, and luacheck without warnings.

## Planned extensions

- Parallel parts of a multipart upload, through the multi interface of
  curl in the core.
- `fs:open` for streams on objects, once there is a concrete use.
- Presigned URLs with an Azure service principal, through a user
  delegation SAS.
