# Credentials

Before an `fs` object can talk to a provider, `fs:auth` gives it the
credentials of one account:

```lua
local fs = lcloud.new()
assert(fs:auth("s3"))                       -- from the environment
assert(fs:auth("azure", {                   -- from a table
   accountName = "myaccount",
   accountKey = os.getenv("MY_AZURE_KEY"),
}))
```

`fs:auth(provider)` reads environment variables. For AWS and Azure,
they have the names of the SDKs of the providers, as the DuckDB
extensions in LuaSQL use them; the names for Cloud Storage follow
those for AWS. `fs:auth(provider, cfg)` takes the credentials from the
table `cfg` instead. An unknown field or a field of the wrong type
raises an error.

When `cfg` is missing and the environment holds no credentials,
`fs:auth` returns `nil, errmsg, info` with `info.kind == "Auth"` and
`info.code == "NoCredentials"`: a missing variable is a matter of the
machine, not a bug in the script.

## AWS S3

<table>
<tr><th>Field of <code>cfg</code></th><th>Variable</th>
<th>Meaning</th></tr>
<tr><td><code>keyId</code></td><td><code>AWS_ACCESS_KEY_ID</code></td>
<td>access key id (required)</td></tr>
<tr><td><code>secret</code></td><td><code>AWS_SECRET_ACCESS_KEY</code></td>
<td>secret access key (required)</td></tr>
<tr><td><code>sessionToken</code></td>
<td><code>AWS_SESSION_TOKEN</code></td>
<td>for temporary credentials</td></tr>
<tr><td><code>region</code></td>
<td><code>AWS_REGION</code>, else <code>AWS_DEFAULT_REGION</code></td>
<td>region of the buckets; default <code>us-east-1</code></td></tr>
<tr><td><code>endpoint</code></td>
<td><code>AWS_ENDPOINT_URL_S3</code>, else
<code>AWS_ENDPOINT_URL</code></td>
<td>URL of an S3-compatible service instead of AWS</td></tr>
<tr><td><code>urlStyle</code></td><td></td>
<td><code>"vhost"</code> (bucket in the host name; default on AWS) or
<code>"path"</code> (default with <code>endpoint</code>)</td></tr>
</table>

No other field is allowed in `cfg`: a typo such as `regoin` raises an
error instead of falling back to `us-east-1` without a word.

## Azure Blob Storage

Azure accepts three kinds of credentials. From the environment,
`AZURE_STORAGE_CONNECTION_STRING` wins over the service principal.

<table>
<tr><th>Credentials</th><th>Fields of <code>cfg</code></th>
<th>Variables</th></tr>
<tr><td>account key</td>
<td><code>connectionString</code> (with <code>AccountKey</code>), or
<code>accountName</code> and <code>accountKey</code></td>
<td><code>AZURE_STORAGE_CONNECTION_STRING</code></td></tr>
<tr><td>SAS token</td>
<td><code>connectionString</code> (with
<code>SharedAccessSignature</code>), or <code>accountName</code> and
<code>sasToken</code></td>
<td><code>AZURE_STORAGE_CONNECTION_STRING</code></td></tr>
<tr><td>service principal (Azure AD)</td>
<td><code>tenantId</code>, <code>clientId</code>,
<code>clientSecret</code>, <code>accountName</code></td>
<td><code>AZURE_TENANT_ID</code>, <code>AZURE_CLIENT_ID</code>,
<code>AZURE_CLIENT_SECRET</code>, <code>AZURE_STORAGE_ACCOUNT</code></td>
</tr>
</table>

Optional fields: `endpoint`, the blob endpoint URL (for
sovereign clouds and emulators such as Azurite, also in path style),
and `authority`, the Azure AD host (default
`https://login.microsoftonline.com`). The token of a service
principal is renewed shortly before it expires.

A service principal needs the role "Storage Blob Data Contributor",
assigned on the storage account (or above it); without it, every
request fails with status 403 and kind `AccessDenied`. In the tests of
lcloud, the role on a single container was not enough.

The endpoint must start with `https://` or `http://`. Use `http://`
only for an emulator: keys, SAS tokens and Azure AD tokens then cross
the network in clear text. Blanks and line breaks around the account
key are dropped; a key that is not Base64 raises an error in
`fs:auth`.

## Google Cloud Storage

lcloud uses the XML API of Cloud Storage with an HMAC key.

<table>
<tr><th>Field of <code>cfg</code></th><th>Variable</th>
<th>Meaning</th></tr>
<tr><td><code>keyId</code></td><td><code>GCS_HMAC_ACCESS_ID</code></td>
<td>access ID of the HMAC key (required)</td></tr>
<tr><td><code>secret</code></td><td><code>GCS_HMAC_SECRET</code></td>
<td>secret of the HMAC key (required)</td></tr>
<tr><td><code>endpoint</code></td><td></td>
<td>default <code>https://storage.googleapis.com</code>, e.g. for an
emulator</td></tr>
<tr><td><code>urlStyle</code></td><td></td>
<td><code>"path"</code> (default) or <code>"vhost"</code></td></tr>
</table>

## Network settings

`lcloud.new(opts)` takes the settings that apply to all providers of
the `fs` object: `proxy` (a proxy URL; without it, curl reads
`http_proxy`, `https_proxy` and `no_proxy`), `timeout` (seconds
without progress, default 60), `retries` (repeats of a failed
idempotent request, and resumes of a download that breaks off,
default 3; `0` turns both off, see
@{04-error-handling.md|Error handling}), `chunkSize` and
`maxReadBytes` (see @{03-common-tasks.md|Common tasks}) and `caInfo`
(the CA bundle, below).

## CA bundle

To check the certificate of a service, curl needs a bundle of trusted
CA certificates. lcloud hands curl the first of these:

1. the file in `caInfo` of `lcloud.new`;
2. the file in the variable `CURL_CA_INFO`, then `CURL_CA_BUNDLE`;
3. nothing, when curl was built with a bundle file or directory that
   exists; curl then uses its own;
4. outside Windows, the first file that exists of
   `/etc/ssl/certs/ca-certificates.crt` (Debian, Ubuntu),
   `/etc/pki/tls/certs/ca-bundle.crt` (Fedora, RHEL),
   `/etc/ssl/ca-bundle.pem` (openSUSE), `/etc/pki/tls/cacert.pem`,
   `/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem` and
   `/etc/ssl/cert.pem` (Alpine).

On Windows, OneLuaPro sets `CURL_CA_INFO`, so nothing needs to be
done. On Linux, the libcurl of the distribution knows the bundle of
the system, and step 3 applies. Only a libcurl that was built without
a bundle, or with one that is missing on this system, needs step 4,
or a path of your own:

```lua
local fs = lcloud.new({ caInfo = "/etc/ssl/certs/ca-certificates.crt" })
```

or, in the shell, `export CURL_CA_INFO=/etc/ssl/certs/ca-certificates.crt`.

When the bundle is missing, cannot be read or does not hold the CA of
the service (for example behind a proxy that inspects TLS), a request
fails with the kind `Certificate`; its message names the bundle in use
(see @{04-error-handling.md|Error handling}). A host name that does
not match the certificate, as with an `endpoint` given by its IP
address, fails with the same kind; another bundle does not help
there.
