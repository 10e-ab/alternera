#!/usr/bin/env bash
# Builds target/plugin-host, a GraalVM native image of this host, from
# target/lib after `mvn package`. Three sets of metadata go in:
#   - the runtime jar's own (META-INF/native-image in alternera-camel-host,
#     which GraalVM reads from the jar): recorded by GraalVM's tracing agent
#     running the host through greet, the SQL Server routes and the debug
#     operations (the runtime, Jackson, Hikari, the JDBC driver);
#   - native-image: this host's, written by hand (its README.md);
#   - target/native-image-camel: every Camel component, language, data
#     format and configurer on the classpath (camel_services_metadata.py),
#     so routes written after the build can use any of them.
# What neither covers fails in the image: a library or driver not on the
# classpath at build time, and reflection a route asks for by name (a
# simple-language method call such as ${body.toUpperCase()}). See README.md.
#
# --with-test-lib also puts target/test-lib (H2, from `mvn package -Ph2`) in
# the image, for running the database tests of written routes against it
# (PLUGIN_HOST_NATIVE=1); never for an image an installation runs.
set -euo pipefail

cd "$(dirname "$0")"
# The GraalVM version is in .graalvm-version (also read by
# record_native_metadata.sh and the tests' AlterneraProxy.CamelHostRun).
graal="${GRAALVM_HOME:-$HOME/.asdf/installs/java/$(cat .graalvm-version)}"
jars=(target/lib/*.jar)
# Marks an image with target/test-lib in it, which the database tests need.
marker=target/plugin-host.test-lib
case "${1:-}" in
  "") ;;
  --with-test-lib)
    test_lib=(target/test-lib/*.jar)
    if [ ! -e "${test_lib[0]}" ]; then
      echo "build_native.sh: target/test-lib has no jar; run mvn package -Ph2 first" >&2
      exit 1
    fi
    jars+=("${test_lib[@]}")
    ;;
  *)
    echo "usage: build_native.sh [--with-test-lib]" >&2
    exit 2
    ;;
esac
rm -f "$marker"
classpath="$(IFS=:; echo "${jars[*]}")"

python3 -I camel_services_metadata.py target/native-image-camel "${jars[@]}"

# Netty (under Vert.x, the HTTP channel) asks for build-time initialisation
# of io.netty in its own native-image.properties and logs through
# slf4j-simple, which has no run-time configuration here, so slf4j is
# initialised at build time too. Some of Netty cannot be initialised at
# build time and is at run time: its TLS handlers (the https1/https2
# channel uses them, on the JDK's TLS, and works so), and tcnative, the
# native transports and the DNS resolver, which the host never uses.
# The runtime's metadata is recorded (../host_runtime/record_native_metadata.sh);
# native-image is written by hand (its README.md).
JAVA_HOME="$graal" "$graal/bin/native-image" \
  -H:+UnlockExperimentalVMOptions \
  -H:ConfigurationFileDirectories=native-image,target/native-image-camel \
  -H:-UnlockExperimentalVMOptions \
  -H:+AddAllCharsets \
  --initialize-at-build-time=org.slf4j \
  --initialize-at-run-time=io.netty.internal.tcnative,io.netty.handler.ssl,io.netty.channel.kqueue,io.netty.channel.epoll,io.netty.channel.unix,io.netty.resolver.dns \
  -cp "$classpath" \
  -o target/plugin-host \
  alterneraproxy.pluginhost.PluginHost

if [ "${1:-}" = "--with-test-lib" ]; then
  touch "$marker"
fi
