# Testing

All commands run in the root of the repository.

## Offline tests

```
busted
luacheck lua spec tests doc/ldoc/examples
```

Without further variables, `busted` runs offline only: the backends
talk to fakes of the providers behind `core.http`, and the core tests
start a small local HTTP server (`spec/support/server.lua`), which
needs luv. It runs in the Lua interpreter that runs busted; under a
launcher such as `busted.exe` of OneLuaPro, in `lua.exe` next to it.
`LCLOUD_TEST_LUA` names another interpreter.

## Live tests

Real accounts are used only when variables ask for them. Credentials
come from the environment only, under the names that `fs:auth` reads
(see @{02-credentials.md|Credentials}) and the following ones:

<table>
<tr><th>Variable</th><th>Used for</th></tr>
<tr><td><code>LCLOUD_TEST_LIVE</code></td>
<td><code>1</code>: the contract against the real accounts</td></tr>
<tr><td><code>AWS_TEST_S3_URL</code></td>
<td><code>s3://bucket/object</code>: the bucket takes test objects, the
object is only read; <code>AWS_TEST_S3_BUCKET</code> names the bucket
instead and wins when both are set (one of the two is required for
S3)</td></tr>
<tr><td><code>AZURE_TEST_CONTAINER</code>,
<code>AZURE_TEST_BLOB</code></td>
<td>the container (required for Azure) and an existing blob in it,
only read</td></tr>
<tr><td><code>GCS_TEST_URL</code></td>
<td><code>gs://bucket/object</code>, as
<code>AWS_TEST_S3_URL</code> (required for GCS)</td></tr>
<tr><td><code>LCLOUD_TEST_PROXY</code></td>
<td>a proxy URL for the scenario <code>proxy</code> of the live
scripts</td></tr>
</table>

With `LCLOUD_TEST_LIVE=1` in the environment, `busted` runs the
contract against the real accounts as well. Each such run moves about
10 MiB up and 5 MiB down for AWS and for GCS and about 2 MiB up and
1 MiB down per Azure login, so set the variable only for a live run,
not in the window used for daily work, and clear it afterwards
(`set LCLOUD_TEST_LIVE=` in cmd).

## Live scripts

`tests/live/s3.lua`, `azure.lua` and `gcs.lua` test one provider
scenario by scenario. They check only what the contract does not, so
a full live check needs both: `busted` with `LCLOUD_TEST_LIVE=1` and
the three scripts. The scripts need argparse, keep their objects
below `lcloud_live/<random>/` and remove them at the end; `--keep`
leaves them in place. The header of each script lists its scenarios
and how much data they move: a default run moves about 14 MiB up and
9 MiB down for S3 and GCS (one file of 9 MiB goes up and down in
parts) and about 4 MiB each way for Azure. The scenario `large`
(`--size-mb`, default 100 MiB) runs only when named.

Two runs are worth doing once each: `s3.lua` with `AWS_SESSION_TOKEN`
set checks temporary credentials (STS), and `azure.lua` against an
account with and one without a hierarchical namespace, since the
folder checks differ (its first lines say which kind it found).

```
lua tests/live/s3.lua --scenario names
lua tests/live/azure.lua
lua tests/live/gcs.lua --scenario large --size-mb 64
```

On Windows, give `lua.exe` and `busted.exe` of OneLuaPro with their
full path when they are not on `PATH`, e.g.
`C:\path\to\OneLuaPro\bin\lua.exe tests\live\s3.lua`.

A script ends with the counts of its checks and an exit code: 0 when
all checks passed, 1 when a check failed or no scenario ran a check,
2 for an unknown scenario or a missing required variable (with a line
`set ...` on stderr).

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
