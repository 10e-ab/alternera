#!/usr/bin/env bash
# Records native-image metadata from the proxy's Camel host tests and merges
# it into the runtime jar's own, src/main/resources/META-INF/native-image/
# alterneraproxy/alternera-camel-host, which GraalVM reads from the jar in
# any host's native build.
#
# The tests run with PLUGIN_HOST_RECORD=1 (test/support/camel_host_run.ex):
# each host is GraalVM's java under its tracing agent, and writes what it
# reached to ../plugin_host/target/native-agent/<pid>. The written-route tests run a
# document holding every step, language and convert type the guard allows
# (but BigDecimal and List, which Camel does not reliably make from text)
# and create the written bean types the tests know (Hikari), so an image
# built after this takes what a written route may hold. The metadata already
# there (greet, the SQL Server routes, the debug
# operations) is kept: the merge adds to it.
#
# The tests run ../plugin_host, which records what its own dependencies
# reach too (Hikari, the SQL Server driver): metadata for a type a host does
# not have is ignored. Needs `mvn install` here and `mvn package -Ph2` in
# ../plugin_host first (the database tests put H2 on the host's classpath),
# and Postgres for the proxy's tests. Then `mvn install` here again and run
# ../plugin_host/build_native.sh.
set -euo pipefail

cd "$(dirname "$0")"
# The GraalVM the image is built with (../plugin_host/build_native.sh).
graal="${GRAALVM_HOME:-$HOME/.asdf/installs/java/$(cat ../plugin_host/.graalvm-version)}"

metadata=src/main/resources/META-INF/native-image/alterneraproxy/alternera-camel-host
agent=../plugin_host/target/native-agent
rm -rf "$agent"

(cd ../../.. && PLUGIN_HOST_RECORD=1 mix test \
  test/alternera_proxy/plugins/camel_run_test.exs \
  test/alternera_proxy/plugins/camel_written_test.exs \
  test/alternera_proxy/plugins/camel_written_values_test.exs \
  test/alternera_proxy/plugins/camel_written_beans_test.exs \
  test/alternera_proxy/plugins/camel_written_databases_test.exs \
  test/alternera_proxy/plugin_hosts/http_call_test.exs \
  test/alternera_proxy/plugin_hosts/protocols_test.exs)

inputs=(--input-dir="$metadata")
for dir in "$agent"/*/; do
  inputs+=(--input-dir="$dir")
done

"$graal/bin/native-image-utils" generate "${inputs[@]}" --output-dir="$metadata"
echo "merged ${#inputs[@]} metadata directories into $metadata" >&2
