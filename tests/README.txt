Live tests of lcloud
====================

This directory holds the live tests: scripts that run against real
accounts of AWS S3, Azure Blob Storage and Google Cloud Storage. The
specs in spec/ run offline by default; with LCLOUD_TEST_LIVE=1, busted
also runs the backend contract (spec/contract.lua) against the same
accounts. The manual explains all tests in "Testing"
(doc/ldoc/manual/06-testing.md).

The contract and the scripts do not repeat each other: the contract
checks what every backend must do, the scripts check only what the
contract does not (odd names, wrong credentials, expiry, the public
API, the provider's own ways). A full live check therefore needs both,
busted with LCLOUD_TEST_LIVE=1 and the three scripts.

Every live run moves little data, keeps its objects below
lcloud_live/<random>/ or lcloud_contract/<random>/ and removes them at
the end, so that quota and costs stay low. Per provider, the contract
moves about 10 MiB up and 5 MiB down for S3 and GCS and about 2 MiB
up and 1 MiB down per Azure login; a script moves about 14 MiB up and
9 MiB down for S3 and GCS and about 4 MiB each way for Azure. Only the
scenario large moves more, and only when named. Both, contract and
scripts, check at the end that no multipart upload is left open (S3
and GCS bill their parts) with spec/support/uploads.lua; the scripts
load that module from the repository, as they load lcloud.


Environment variables
---------------------

Credentials come from the environment only, never from the repository,
and the scripts mask them in every message. The names of AWS and Azure
are those of the checks of luasql (checks/duckdb_extensions.lua);
luasql has no GCS, so the names for GCS follow those for AWS. Set only
what the providers you test need. A script stops with a line "set
..." when a required variable of its provider is missing, and skips
a scenario whose optional variables are missing; busted marks the
contract as pending.

AWS S3
  AWS_ACCESS_KEY_ID       the access key (required)
  AWS_SECRET_ACCESS_KEY   its secret (required)
  AWS_SESSION_TOKEN       only for temporary credentials
  AWS_REGION              the region of the test bucket
                          (AWS_DEFAULT_REGION when it is not set)
  AWS_TEST_S3_URL         s3://<bucket>/<object>: the bucket takes the
                          test objects, the object is only read
  AWS_TEST_S3_BUCKET      the bucket; it wins over the bucket of
                          AWS_TEST_S3_URL (one of the two is required)
  AWS_ENDPOINT_URL_S3     an S3-compatible service instead of AWS
                          (AWS_ENDPOINT_URL when it is not set)

Azure Blob Storage
  AZURE_STORAGE_CONNECTION_STRING   account key (or a SAS) of the
                                    storage account
  AZURE_TENANT_ID, AZURE_CLIENT_ID, AZURE_CLIENT_SECRET,
  AZURE_STORAGE_ACCOUNT             a service principal with the role
                                    "Storage Blob Data Contributor",
                                    assigned on the storage account
                                    (on the container only, requests
                                    fail with 403)
  AZURE_TEST_CONTAINER              the test container (required)
  AZURE_TEST_BLOB                   an existing blob in it, only read
  The connection string or the service principal is required.

Google Cloud Storage
  GCS_HMAC_ACCESS_ID      access id of an HMAC key (required)
  GCS_HMAC_SECRET         its secret (required)
  GCS_TEST_URL            gs://<bucket>/<object>, as AWS_TEST_S3_URL
                          (required)

Switches of the tests
  LCLOUD_TEST_LIVE        1: busted runs the contract against the
                          accounts above
  LCLOUD_TEST_PROXY       a proxy URL for the scenario proxy of
                          tests/live/s3.lua, gcs.lua and azure.lua;
                          a password in it is masked
  LCLOUD_TEST_LUA         the Lua interpreter of the local test
                          server (default: the one of busted, or
                          lua.exe next to busted.exe)
  CURL_CA_INFO            the CA bundle, where curl does not find one
                          (CURL_CA_BUNDLE when it is not set)


Setting the variables
---------------------

Keep the values in a local file outside the repository (or at least
never commit it), readable only by you.

Windows (cmd): a batch file with one set command per variable, run in
the cmd window that runs the tests. The quotes around the whole
assignment keep characters such as ; and = of a connection string
intact and are not part of the value:

  rem lcloud-env.bat
  set "AWS_ACCESS_KEY_ID=AKIA..."
  set "AWS_SECRET_ACCESS_KEY=..."
  set "AWS_REGION=eu-central-1"
  set "AWS_TEST_S3_URL=s3://my-bucket/some/object.csv"
  set "AZURE_STORAGE_CONNECTION_STRING=DefaultEndpointsProtocol=..."
  set "GCS_HMAC_ACCESS_ID=GOOG1..."
  set "GCS_HMAC_SECRET=..."
  set "GCS_TEST_URL=gs://my-bucket/some/object.csv"

  call C:\path\to\lcloud-env.bat

The variables then hold for that cmd window only. setx is not needed.

Linux and macOS: a shell file with one export per variable, read into
the running shell:

  # lcloud-env.sh
  export AWS_ACCESS_KEY_ID='AKIA...'
  export AWS_SECRET_ACCESS_KEY='...'
  export AZURE_STORAGE_CONNECTION_STRING='DefaultEndpointsProtocol=...'
  export GCS_TEST_URL='gs://my-bucket/some/object.csv'

  chmod 600 ~/lcloud-env.sh
  . ~/lcloud-env.sh


Running the tests
-----------------

All commands run in the root of the repository. On Windows, use the
lua.exe and busted.exe of OneLuaPro, with their full path if they are
not on PATH, for example (cmd):

  C:\path\to\OneLuaPro\bin\busted.exe
  C:\path\to\OneLuaPro\bin\lua.exe tests\live\s3.lua

The short forms below stand for these. The live scripts need
argparse.

Offline specs (no account needed):

  busted

The contract against the real accounts as well (Windows; on Linux
prefix the command with LCLOUD_TEST_LIVE=1 instead). The variable
stays set in the cmd window, and every later busted there would run
live again, so clear it afterwards:

  set LCLOUD_TEST_LIVE=1
  busted
  set LCLOUD_TEST_LIVE=

The live scripts, one provider each, all scenarios or only some:

  lua tests/live/s3.lua
  lua tests/live/azure.lua --scenario sas --scenario api
  lua tests/live/gcs.lua --scenario large --size-mb 64

Each script runs all scenarios but large, or only those named with
--scenario; large (default 100 MiB, --size-mb) runs only when named.
--keep leaves the objects of the run in place (open multipart uploads
are still checked and aborted). The last lines count the checks:
"n passed, n failed, n skipped".

Two kinds of runs are worth doing once each. With AWS_SESSION_TOKEN
set, s3.lua checks temporary credentials (STS); a line [INFO] says
so. azure.lua says in its first lines whether the account has a
hierarchical namespace; the folder checks differ between the two
kinds, so run it against an account of each kind.

The header of each script lists its scenarios, how much data they
move and its exit codes (0 = all checks passed, 1 = a check failed
or no scenario ran a check, 2 = an unknown scenario or a missing
required variable). The scripts load lcloud from lua/ of the
repository, not an installed one.
