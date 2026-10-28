#!/usr/bin/env bash
# Builds target/plugin-host, a GraalVM native image of the host, after
# `mvn package`. Two sets of metadata go in:
#   - src/main/native-image: recorded by GraalVM's tracing agent running
#     the host through greet, the SQL Server routes and the debug
#     operations (the host's own code, Jackson, Hikari, the JDBC driver);
#   - target/native-image-camel: every Camel component, language, data
#     format and configurer on the classpath (camel_services_metadata.py),
#     so routes written after the build can use any of them.
# What neither covers fails in the image: a library or driver not on the
# classpath at build time, and reflection a route asks for by name (a
# simple-language method call such as ${body.toUpperCase()}). See README.md.
set -euo pipefail

cd "$(dirname "$0")"
graal="${GRAALVM_HOME:-$HOME/.asdf/installs/java/graalvm-community-25.0.4.1.1}"
classpath="target/plugin-host.jar:$(ls target/lib/*.jar | tr '\n' ':')"

python3 -I camel_services_metadata.py target/native-image-camel target/lib/*.jar

JAVA_HOME="$graal" "$graal/bin/native-image" \
  -H:+UnlockExperimentalVMOptions \
  -H:ConfigurationFileDirectories=src/main/native-image,target/native-image-camel \
  -H:-UnlockExperimentalVMOptions \
  -H:+AddAllCharsets \
  -cp "$classpath" \
  -o target/plugin-host \
  alterneraproxy.pluginhost.PluginHost
