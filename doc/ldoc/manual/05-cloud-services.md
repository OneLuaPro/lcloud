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

## Azure Blob Storage

- `fs:presign` makes a service SAS with an account key (permission
  `r` for `GET`, `cw` for `PUT`). With a SAS token, it returns the URL
  with that token as it is, which ignores `expires` and `method`. With
  a service principal it fails with kind `NotSupported`. A `PUT` to a
  presigned Azure URL must send the header
  `x-ms-blob-type: BlockBlob`.
- Azure cannot delete single uncommitted blocks. When a multipart
  upload fails and no blob exists under the key, lcloud removes the
  blocks by committing an empty block list and deleting the blob; an
  existing blob is left untouched, and Azure drops its uncommitted
  blocks after a week.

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
  a script killed in the middle of one leaves the parts behind.
