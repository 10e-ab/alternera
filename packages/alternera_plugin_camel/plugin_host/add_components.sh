#!/usr/bin/env bash
# Fetches Camel components, or any Maven artifact, with what they need, into
# a directory a JVM host puts on its classpath (the host entry's
# `classpath: ["<dir>/*"]`), so a route can use a component the build does
# not bundle without editing pom.xml:
#
#   plugin_host/add_components.sh /etc/alternera/camel-extra kafka jms \
#     org.apache.activemq:artemis-jakarta-client:2.42.0
#
# A bare name is a Camel component (`kafka` is org.apache.camel:camel-kafka),
# at the host's Camel version; anything else is groupId:artifactId[:version]
# (a Camel artifact without a version takes the host's). A jar the host
# already has (target/lib, after `mvn package`) is left out, so the host's
# own versions win. Needs Maven and the network. A native image cannot load
# jars: build it with a profile instead (README.md, "Components").
set -euo pipefail

if [ $# -lt 2 ]; then
  echo "usage: $0 <dir> <component|groupId:artifactId[:version]>..." >&2
  exit 2
fi

here="$(cd "$(dirname "$0")" && pwd)"
dir="$1"
shift

if [ ! -d "$here/target/lib" ]; then
  echo "$0: build the host first (mvn package in $here)" >&2
  exit 1
fi

camel="$(sed -n 's:.*<camel.version>\(.*\)</camel.version>.*:\1:p' "$here/pom.xml")"
deps=""
for spec in "$@"; do
  IFS=: read -r group artifact version <<<"$spec"
  if [ -z "${artifact:-}" ]; then
    artifact="camel-${group#camel-}"
    group="org.apache.camel"
  fi
  if [ -z "${version:-}" ]; then
    if [ "$group" != "org.apache.camel" ]; then
      echo "$0: $spec needs a version (groupId:artifactId:version)" >&2
      exit 2
    fi
    version="$camel"
  fi
  deps="$deps<dependency><groupId>$group</groupId><artifactId>$artifact</artifactId><version>$version</version></dependency>"
done

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cat >"$work/pom.xml" <<POM
<project xmlns="http://maven.apache.org/POM/4.0.0">
  <modelVersion>4.0.0</modelVersion>
  <groupId>alterneraproxy</groupId>
  <artifactId>plugin-host-components</artifactId>
  <version>0</version>
  <dependencyManagement><dependencies>
    <dependency><groupId>org.apache.camel</groupId><artifactId>camel-bom</artifactId>
      <version>$camel</version><type>pom</type><scope>import</scope></dependency>
  </dependencies></dependencyManagement>
  <dependencies>$deps</dependencies>
</project>
POM

mkdir -p "$dir"
mvn -q -f "$work/pom.xml" dependency:copy-dependencies \
  -DincludeScope=runtime -DoutputDirectory="$work/lib"

# The artifact's name without its version: camel-kafka-4.22.2.jar → camel-kafka.
name() { basename "$1" .jar | sed -E 's/-[0-9][^-]*(-[A-Za-z0-9.]+)*$//'; }

have=" "
for jar in "$here"/target/lib/*.jar; do have="$have$(name "$jar") "; done

added=0
for jar in "$work"/lib/*.jar; do
  if [[ "$have" == *" $(name "$jar") "* ]]; then continue; fi
  cp "$jar" "$dir/"
  added=$((added + 1))
done
echo "$added jar(s) in $dir; put \"$dir/*\" in the host's classpath and restart it"
