# Testing

All commands run in the root of the repository.

## Offline tests

```
busted
luacheck lua spec tests doc/ldoc/examples
```

Without further variables, `busted` runs offline only: the backends
talk to fakes of the providers behind `core.http`, and the core tests
start a small local HTTP server with the same Lua interpreter, which
needs luv.

## Live tests

Emulators and real accounts are used only when variables ask for
them. Credentials come from the environment only, under the names that
`fs:auth` reads (see @{02-credentials.md|Credentials}) and the
following ones:

<table>
<tr><th>Variable</th><th>Used for</th></tr>
<tr><td><code>LCLOUD_TEST_MOTO</code></td>
<td>URL of moto, e.g. <code>http://127.0.0.1:5000</code>: the contract
of S3 against moto</td></tr>
<tr><td><code>LCLOUD_TEST_AZURITE</code></td>
<td>blob endpoint of Azurite (default
<code>http://127.0.0.1:10000/devstoreaccount1</code>);
<code>0</code> skips Azurite</td></tr>
<tr><td><code>LCLOUD_TEST_LIVE</code></td>
<td><code>1</code>: the contract against the real accounts</td></tr>
<tr><td><code>AWS_TEST_S3_URL</code></td>
<td><code>s3://bucket/object</code>: the bucket takes test objects, the
object is only read; <code>AWS_TEST_S3_BUCKET</code> names the bucket
instead</td></tr>
<tr><td><code>AZURE_TEST_CONTAINER</code>,
<code>AZURE_TEST_BLOB</code></td>
<td>the container (default <code>duckdbtest</code>) and an existing
blob in it, only read</td></tr>
<tr><td><code>GCS_TEST_URL</code></td>
<td><code>gs://bucket/object</code>, as
<code>AWS_TEST_S3_URL</code></td></tr>
<tr><td><code>LCLOUD_TEST_PROXY</code></td>
<td>a proxy URL for the scenario <code>proxy</code> of the live
scripts</td></tr>
</table>

With `LCLOUD_TEST_LIVE=1` in the environment, `busted` runs the
contract against the real accounts as well.

## Live scripts

`tests/live/s3.lua`, `azure.lua` and `gcs.lua` test one provider
scenario by scenario. They need argparse, keep their objects below
`lcloud_live/<random>/` and remove them at the end. The header of each
script lists its scenarios and how much data they move; a large file
is uploaded only on request.

```
lua tests/live/s3.lua --scenario basic
lua tests/live/azure.lua
lua tests/live/gcs.lua --scenario large --size-mb 64
```

## Examples

The examples in `doc/ldoc/examples` run against a real account as
well. Each takes a directory URI as its first argument and removes its
objects at the end:

```
lua doc/ldoc/examples/basics.lua az://mycontainer/lcloud_example/
```

Unlike the specs and `tests/live`, the examples load lcloud from the
Lua path, that is the installed one. To run them against the sources
in `lua/`, put that directory in front (cmd):

```
lua -e "package.path='lua/?.lua;lua/?/init.lua;'..package.path" ^
   doc/ldoc/examples/basics.lua az://mycontainer/lcloud_example/
```

## Documentation

CMake builds this documentation with LDoc when it configures the
project with `LCLOUD_BUILD_DOC` on (the default) and finds `ldoc`, and
installs it to `share/doc/lcloud`. To build it by hand:

```
ldoc --fatalwarnings -c doc/ldoc/config.ld -d ../../build/doc .
```

LDoc works in `doc/ldoc`, the directory of `config.ld`, so `-d` is
relative to it; the result lands in `build/doc`.

LDoc must run without warnings. A pull request builds the
documentation on GitHub as well; a push to `master` publishes it on
[oneluapro.github.io/lcloud](https://oneluapro.github.io/lcloud/).
