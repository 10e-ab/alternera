#!/usr/bin/env bash
# Builds the Camel host runtime and installs it in the local Maven
# repository, then builds plugin_host against it, so the host never runs a
# runtime older than the source here. Arguments go to plugin_host's
# `mvn package` (`-Ph2` for the database tests' H2).
#
#   packages/alternera_plugin_camel/build_hosts.sh -Ph2
set -euo pipefail

cd "$(dirname "$0")"
(cd host_runtime && mvn -q install)
(cd plugin_host && mvn -q package "$@")
