#!/usr/bin/env bash
# Records native-image metadata from the proxy's Camel host tests and merges
# it into src/main/native-image, which build_native.sh reads.
#
# The tests run with PLUGIN_HOST_RECORD=1 (test/support/camel_host_run.ex):
# each host is GraalVM's java under its tracing agent, and writes what it
# reached to target/native-agent/<pid>. The written-route tests run a
# document holding every step, language and convert type the guard allows
# (but BigDecimal and List, which Camel does not reliably make from text)
# and create the written bean types the tests know (Hikari), so an image
# built after this takes what a written route may hold. The metadata already
# in src/main/native-image (greet, the SQL Server routes, the debug
# operations) is kept: the merge adds to it.
#
# Needs `mvn package -Ph2` first (the database tests put H2 on the host's
# classpath), and Postgres for the proxy's tests. Then run build_native.sh.
set -euo pipefail

cd "$(dirname "$0")"
graal="${GRAALVM_HOME:-$HOME/.asdf/installs/java/$(cat .graalvm-version)}"

rm -rf target/native-agent

(cd ../../.. && PLUGIN_HOST_RECORD=1 mix test \
  test/alternera_proxy/plugins/camel_run_test.exs \
  test/alternera_proxy/plugins/camel_written_test.exs \
  test/alternera_proxy/plugins/camel_written_values_test.exs \
  test/alternera_proxy/plugins/camel_written_beans_test.exs \
  test/alternera_proxy/plugins/camel_written_databases_test.exs \
  test/alternera_proxy/plugin_hosts/http_call_test.exs \
  test/alternera_proxy/plugin_hosts/protocols_test.exs)

inputs=(--input-dir=src/main/native-image)
for dir in target/native-agent/*/; do
  inputs+=(--input-dir="$dir")
done

"$graal/bin/native-image-utils" generate "${inputs[@]}" --output-dir=src/main/native-image
echo "merged ${#inputs[@]} metadata directories into src/main/native-image" >&2
