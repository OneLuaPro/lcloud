# Cloud services

The API is the same for all providers. This topic lists where they
still differ.

## Limits

lcloud chooses between a single upload and a multipart upload from
the limits of the provider. `chunkSize` is raised to the smallest part
where needed, and the part size grows when a file would need more
parts than allowed.

<table>
<tr><th></th><th>S3 and Cloud Storage</th><th>Azure</th></tr>
<tr><td>smallest part</td><td>5 MiB</td><td>1 MiB</td></tr>
<tr><td>largest part</td><td>5120 MiB</td><td>4000 MiB</td></tr>
<tr><td>most parts</td><td>10,000</td><td>50,000</td></tr>
<tr><td>largest single upload</td><td>5120 MiB</td><td>5000 MiB</td></tr>
</table>

## AWS S3

- With `endpoint`, lcloud talks to an S3-compatible service such as
  MinIO or moto instead of AWS, in path style unless `urlStyle` says
  otherwise.
- On AWS, a bucket with a dot in its name uses path style over HTTPS,
  since its host name would not match the certificate.
- `region` must be the region of the bucket.
- Large uploads are signed with `UNSIGNED-PAYLOAD`: hashing every byte
  in Lua would slow them down, and TLS protects the data anyway.
- `fs:presign` signs with the key; `expires` may be at most 7 days,
  more raises an error.
- Without the right `s3:ListBucket` on the bucket, S3 answers a
  request for a missing object with status 403, so it fails with kind
  `AccessDenied` instead of `NotFound`. A script that tests for
  `NotFound` needs that right.
- S3 keeps the parts of an unfinished multipart upload and bills them
  until the upload is aborted. lcloud aborts a failed upload, but a
  script killed in the middle of one leaves the parts behind. A
  lifecycle rule with the action `AbortIncompleteMultipartUpload`
  (e.g. after one day) on the bucket removes them.
- `fs:rm` with `recursive = true` deletes up to 1000 objects per
  request (`DeleteObjects`). The user needs the right
  `s3:DeleteObject` for each of them; when some could not be deleted,
  the message gives their number and names the first of them, and
  `info.failed` lists them all.

## Azure Blob Storage

- `fs:presign` makes a service SAS with an account key (permission
  `r` for `GET`, `cw` for `PUT`); Azure sets no maximum for
  `expires`. With a SAS token or a service principal it fails with
  kind `NotSupported`: the URL would have to carry the SAS token
  itself, with all its rights and its whole lifetime. Over an `https`
  endpoint the URL works only over HTTPS (`spr=https`). A `PUT` to a
  presigned Azure URL must send the header
  `x-ms-blob-type: BlockBlob`.
- Names of metadata may hold only letters, digits and `_`, and must
  not start with a digit (they are C# identifiers). Other names, such
  as `my-key`, fail with kind `Invalid`; this also happens when
  `fs:copy` takes the metadata of an S3 or Cloud Storage object over
  to Azure.
- Azure cannot delete single uncommitted blocks. When a multipart
  upload fails and no blob exists under the key, lcloud removes the
  blocks by committing an empty block list and deleting the blob. The
  delete names the ETag of that commit, so a blob that another writer
  puts there in the meantime stays. An existing blob is left
  untouched, and Azure drops its uncommitted blocks after a week.

### Hierarchical namespace

An Azure account with a hierarchical namespace (ADLS Gen2) has real
folders: writing `a/b/c.txt` creates the folders `a` and `a/b`, a
folder can only be deleted once it is empty, and deleting the files
leaves the folders behind. lcloud keeps the view of an object store:

- `fs:ls` with `recursive = true` lists objects only; one level lists
  folders with entries as `"directory"` entries.
- `fs:exists` and `fs:stat` see a real folder, also an empty one;
  `fs:stat` returns `mode = "directory"`.
- `fs:rm` with `recursive = true` removes everything below the URI,
  children before parents, real folders included.

## Google Cloud Storage

lcloud reaches Cloud Storage through its XML API, which follows S3,
signed with an HMAC key. What differs from S3:

- `info.provider` is `"gcs"`, also for failures of the network. The
  codes of Cloud Storage (`InvalidSecurity`, `RateLimitExceeded`, ...)
  map to a `kind` as well.
- An expired presigned URL is refused with status 400 and code
  `ExpiredToken` (S3: 403).
- The limits of S3 are kept, although Cloud Storage takes larger
  single uploads.
- Cloud Storage keeps the parts of an unfinished multipart upload
  without a time limit and bills them. lcloud aborts a failed upload;
  a script killed in the middle of one leaves the parts behind. A
  lifecycle rule of the bucket can abort such uploads after a set
  age.
- The XML API has no request that deletes many objects, so `fs:rm`
  with `recursive = true` sends one `DELETE` per object.
