Live tests of lcloud
====================

This directory holds the live tests: scripts that run against real
accounts of AWS S3, Azure Blob Storage and Google Cloud Storage. The
specs in spec/ run offline by default; with LCLOUD_TEST_LIVE=1, busted
also runs the backend contract (spec/contract.lua) against the same
accounts. The manual explains all tests in "Testing"
(doc/ldoc/manual/06-testing.md).

Every live run moves only a little data (a few MB, unless asked for
more), keeps its objects below lcloud_live/<random>/ or
lcloud_contract/<random>/ and removes them at the end, so that quota
and costs stay low.


Environment variables
---------------------

Credentials come from the environment only, never from the repository,
and the scripts mask them in every message. The names are those of
the checks of luasql (checks/duckdb_extensions.lua). Set only what the
providers you test need. A script stops with a line "set ..." when
a required variable of its provider is missing, and skips a scenario
whose optional variables are missing; busted marks the contract as
pending.

AWS S3
  AWS_ACCESS_KEY_ID       the access key (required)
  AWS_SECRET_ACCESS_KEY   its secret (required)
  AWS_SESSION_TOKEN       only for temporary credentials
  AWS_REGION              the region of the test bucket
  AWS_TEST_S3_URL         s3://<bucket>/<object>: the bucket takes the
                          test objects, the object is only read
  AWS_TEST_S3_BUCKET      the bucket, when AWS_TEST_S3_URL is not set
  AWS_ENDPOINT_URL        an S3-compatible service instead of AWS

Azure Blob Storage
  AZURE_STORAGE_CONNECTION_STRING   account key (or a SAS) of the
                                    storage account
  AZURE_TENANT_ID, AZURE_CLIENT_ID, AZURE_CLIENT_SECRET,
  AZURE_STORAGE_ACCOUNT             a service principal with the role
                                    "Storage Blob Data Contributor"
  AZURE_TEST_CONTAINER              the test container (required)
  AZURE_TEST_BLOB                   an existing blob in it, only read

Google Cloud Storage
  GCS_HMAC_ACCESS_ID      access id of an HMAC key (required)
  GCS_HMAC_SECRET         its secret (required)
  GCS_TEST_URL            gs://<bucket>/<object>, as AWS_TEST_S3_URL

Switches of the tests
  LCLOUD_TEST_LIVE        1: busted runs the contract against the
                          accounts above
  LCLOUD_TEST_PROXY       a proxy URL for the scenario proxy of
                          tests/live/s3.lua and gcs.lua
  LCLOUD_TEST_LUA         the Lua interpreter of the local test
                          server (default: the one of busted, or
                          lua.exe next to busted.exe)
  CURL_CA_INFO            the CA bundle, where curl does not find one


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
not on PATH. The live scripts need argparse.

Offline specs (no account needed):

  busted

The contract against the real accounts as well (Windows; on Linux
prefix the command with LCLOUD_TEST_LIVE=1 instead):

  set LCLOUD_TEST_LIVE=1
  busted

The live scripts, one provider each, all scenarios or only some:

  lua tests/live/s3.lua
  lua tests/live/azure.lua --scenario sas --scenario api
  lua tests/live/gcs.lua --scenario large --size-mb 64

The header of each script lists its scenarios, how much data they
move and its exit codes (0 = all checks passed, 1 = a check failed
or no scenario ran a check, 2 = an unknown scenario or a missing
required variable). The scripts load lcloud from lua/ of the
repository, not an installed one.
