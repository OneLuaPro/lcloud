# Error handling

lcloud tells two kinds of failures apart:

- **Misuse of the API** raises an error with `error()`: a wrong
  argument, an unknown option, a URI of a provider without `fs:auth`,
  a directory where an object is needed. It is a bug in the script.
- **A failure of the service, the network or a local file** returns
  `nil, errmsg, info`. The script decides what to do; `assert` turns it
  into an error where that is enough.

```lua
local data, err, info = fs:read("s3://bucket/missing.txt")
if not data then
   if info.kind == "NotFound" then
      data = ""
   else
      error(err)
   end
end
```

S3 answers a missing object with `AccessDenied` instead of `NotFound`
when the credentials lack the right `s3:ListBucket` on the bucket
(see @{05-cloud-services.md|Cloud services}).

## The info table

<table>
<tr><th>Field</th><th>Meaning</th></tr>
<tr><td><code>provider</code></td>
<td><code>"s3"</code>, <code>"azure"</code>, <code>"gcs"</code>, or
<code>"local"</code> for local files</td></tr>
<tr><td><code>kind</code></td>
<td>a category that is the same for all providers (below); scripts
test this field</td></tr>
<tr><td><code>code</code></td>
<td>the provider's own code, unchanged, e.g. <code>NoSuchKey</code> or
<code>BlobNotFound</code>; a few codes come from lcloud or curl (see
below)</td></tr>
<tr><td><code>status</code></td>
<td>the HTTP status, if a response came</td></tr>
<tr><td><code>retryable</code></td>
<td>whether a later new attempt can succeed; lcloud has already
repeated the request where it could (see Retries below)</td></tr>
<tr><td><code>requestId</code></td>
<td>the provider's id of the request, for its support</td></tr>
<tr><td><code>abortFailed</code></td>
<td><code>true</code> when a multipart upload failed and removing it
failed too, so parts may be left at the provider; the message ends in
<code>; abort failed: ...</code></td></tr>
<tr><td><code>resumes</code></td>
<td>how often a download resumed after a break before it failed (see
Retries below); missing when it did not resume</td></tr>
<tr><td><code>oldFile</code></td>
<td>Windows only: the name under which <code>fs:download</code> left
the existing target when it could neither replace it nor put it back;
the message ends in <code>; the old file is kept as ...</code></td></tr>
<tr><td><code>failed</code></td>
<td>S3 only, after <code>fs:rm</code> with <code>recursive = true</code>:
the objects that could not be deleted, a list of
<code>{key, code, message}</code>; the message names the first of
them</td></tr>
</table>

## Kinds

<table>
<tr><th><code>kind</code></th><th>When</th><th>Retryable (default)</th>
<th>S3 example</th><th>Azure example</th></tr>
<tr><td><code>NotFound</code></td><td>object or bucket missing</td>
<td>no</td><td><code>NoSuchKey</code></td>
<td><code>BlobNotFound</code></td></tr>
<tr><td><code>AccessDenied</code></td><td>rights missing</td>
<td>no</td><td><code>AccessDenied</code></td>
<td><code>AuthorizationPermissionMismatch</code></td></tr>
<tr><td><code>Auth</code></td>
<td>key or signature wrong, token expired, no credentials</td>
<td>no</td><td><code>SignatureDoesNotMatch</code></td>
<td><code>AuthenticationFailed</code></td></tr>
<tr><td><code>Conflict</code></td>
<td>a condition or state does not fit</td>
<td>no</td><td><code>PreconditionFailed</code></td>
<td><code>ConditionNotMet</code></td></tr>
<tr><td><code>Invalid</code></td>
<td>request rejected by the service, or too large</td>
<td>no</td><td><code>InvalidArgument</code></td>
<td><code>InvalidHeaderValue</code></td></tr>
<tr><td><code>Throttled</code></td><td>too many requests</td>
<td>yes</td><td><code>SlowDown</code></td>
<td><code>ServerBusy</code></td></tr>
<tr><td><code>Server</code></td><td>failure at the provider (5xx)</td>
<td>yes</td><td><code>InternalError</code></td>
<td><code>InternalError</code></td></tr>
<tr><td><code>Timeout</code></td><td>no progress within the time limit</td>
<td>yes</td><td></td><td></td></tr>
<tr><td><code>Transport</code></td>
<td>connection, DNS, TLS or proxy failed</td>
<td>yes</td><td></td><td></td></tr>
<tr><td><code>Certificate</code></td>
<td>the certificate of the service is not trusted, or the CA bundle
is missing or bad (see @{02-credentials.md|Credentials})</td>
<td>no</td><td></td><td></td></tr>
<tr><td><code>Aborted</code></td>
<td>the progress function returned <code>false</code></td>
<td>no</td><td></td><td></td></tr>
<tr><td><code>NotSupported</code></td>
<td>the provider or the credentials cannot do this</td>
<td>no</td><td></td><td></td></tr>
</table>

The column "Retryable" gives the default of each kind; a single
failure can differ, and `info.retryable` is what counts. For example,
a `Transport` failure with curl's `WRITE_ERROR` or `READ_ERROR`, or a
`Server` failure with the code `BadResponse`, is not retryable.

Without a response, `Timeout`, `Transport` and `Certificate` come
from curl; their code is curl's name of the error, such as
`OPERATION_TIMEDOUT`, `PEER_FAILED_VERIFICATION` or
`SSL_CACERT_BADFILE`. `Timeout` also comes with a response: status
408 or 504, or a code of the provider such as Azure's
`OperationTimedOut`.

Failures of local files have `provider = "local"` and the kind
`NotFound`, `AccessDenied` or `Invalid`, with the code `ReadError`,
`WriteError` or `TooLarge`.

Besides the codes of the providers and of curl, lcloud sets a few
codes of its own:

- `NoCredentials` (kind `Auth`): `fs:auth` found no credentials in
  the environment.
- `TooLarge` (kind `Invalid`): an object larger than the provider
  allows, or more data than `maxBytes` of `fs:read`.
- `ReadError`, `WriteError` (local files): reading or writing a
  local file failed.
- `BadResponse` (kind `Server`): the answer of a service, or of the
  Azure AD token request, does not have the expected form.
- `UploadStillOpen` (kind `Conflict`): S3 or Cloud Storage still
  knows a multipart upload after lcloud aborted it.
- `CopyPending` (kind `Timeout`), `CopyFailed` and `CopyAborted`
  (kind `Server`): an Azure copy on the server did not finish.

## Retries

lcloud repeats a failed request by itself when the request is
idempotent (reading, listing, deleting, writing a string or from a
source that can start over, a copy on the server, finishing a
multipart upload), the failure is retryable and no bytes were handed on
yet. There are up to `retries` repeats (default 3). The wait doubles
from 0.5 s with some randomness, up to 30 s; a `Retry-After` of the
service wins, also capped at 30 s. A failure that reaches the script
has gone through these repeats already.

lcloud repeats by the HTTP status (408, 429, 500, 502, 503, 504) and
on failures of the network, not by the provider's code; the one
exception is an answer of 200 with an error document from S3 or Cloud
Storage, which is repeated when its code is retryable. So
`info.retryable` describes the failure, not what lcloud did: it can be
`true` for a request that lcloud did not repeat, such as S3's
`RequestTimeout`, which comes with status 400. A script that wants to
try once more after `retryable` may do so; lcloud has then used its
repeats already, or had none for that failure.

A download that breaks off in the middle of the data is not repeated
from the start: the bytes so far already went on. Instead,
`fs:download`, `fs:read` and the download half of `fs:copy` between
providers go on from the next byte, with a range request on the
condition that the object has not changed (its ETag, sent as
`If-Match`). If it changed (status 412), the download starts over
once and gets the new object; the start over takes one of the
resumes below. When none is left, or when the object changes a
second time, the download fails with kind `Conflict`, status 412 and
a message that begins with `object changed during download`. Without
a strong ETag in the first response, there is no resume.

There are `retries` resumes; a break that comes 8 MiB or more after
the one before gives all of them back, so a large file goes through
any number of breaks as long as it gets on. The waits are those of
the repeats. `retries = 0` turns resuming off. A download that fails
all the same reports its last failure, with `info.resumes`; its part
file is removed, so a new attempt starts from the first byte.

A timeout means no progress for `timeout` seconds (default 60), not a
limit on the whole transfer; the same value limits connecting.

## Secrets

Messages never contain keys, secrets, tokens or signatures; lcloud
masks them before a message leaves a backend. Presigned URLs are the
exception by nature: they carry a signature and grant access.
