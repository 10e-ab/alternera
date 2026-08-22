# `garden-tools` — runs BOTH the HTTP Garden driver and the garden's echo
# server for the `http-garden` conformance suite.
#
# Two reasons it exists rather than running the garden's tooling on the host:
#
#   1. `tools/targets.py` addresses transducers by their docker bridge IP
#      ("containers in the docker network are reachable from the host by
#      IP" — true on Linux, false on macOS, where docker runs in a VM). A
#      driver joined to the compose network makes that assumption true
#      everywhere.
#   2. The echo server must be reachable from the proxy, and pinning its
#      Python here means the suite does not care what the host has on PATH.
#
# The garden checkout is MOUNTED at /garden (the suite pins its SHA); this
# image carries only the interpreter and the three dependencies its tooling
# needs. `pyproject.toml` requires Python >= 3.13 (the README's "3.12+" is
# stale).
#
# The driver container must additionally be run with
#   --label com.docker.compose.service=<anything>
# because `_make_container_dict` reads that label off EVERY container on
# the network, including the driver's own, and KeyErrors without it.
FROM python:3.13-slim

RUN pip install --no-cache-dir \
      "docker>=7.1.0" \
      "pyyaml>=6.0.3" \
      "tqdm>=4.67.3"

COPY driver.py /driver.py

WORKDIR /garden
ENTRYPOINT []
CMD ["python3", "/driver.py", "--help"]
