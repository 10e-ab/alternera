# Find eligible builder and runner images on Docker Hub. We use Ubuntu/Debian
# instead of Alpine to avoid DNS resolution issues in production.
#
# https://hub.docker.com/r/hexpm/elixir/tags?name=ubuntu
# https://hub.docker.com/_/ubuntu/tags
#
# This file is based on these images:
#
#   - https://hub.docker.com/r/hexpm/elixir/tags - for the build image
#   - https://hub.docker.com/_/debian/tags?name=trixie-20261027-slim - for the release image
#   - https://pkgs.org/ - resource for finding needed packages
#   - Ex: docker.io/hexpm/elixir:1.20.4-erlang-29.1.2-debian-trixie-20261027-slim
#
# DEBIAN_VERSION is trixie, not bookworm, for OpenSSL: bookworm ships 3.0,
# whose `crypto:supports()` reports NO KEMs, so `ssl:groups(:default)` has no
# `x25519mlkem768` and neither TLS listener can offer a post-quantum key
# exchange (CONFORMANCE_FINDINGS.md F28 — testssl `FS_KEMs`). Trixie ships
# OpenSSL 3.5, which has ML-KEM. Builder and runner must move together: the
# release links the runner image's libcrypto at run time.
ARG ELIXIR_VERSION=1.20.4
ARG OTP_VERSION=29.1.2
ARG DEBIAN_VERSION=trixie-20261027-slim

ARG BUILDER_IMAGE="docker.io/hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-${DEBIAN_VERSION}"
ARG RUNNER_IMAGE="docker.io/debian:${DEBIAN_VERSION}"

# Observatory runner bundle (027): 1 (default) bakes the pre-built system/load
# test suites + Elixir toolchain into /app/runner so Observatory can execute
# tests from the compiled release; 0 produces the previous slim image.
#   docker build --build-arg OBSERVATORY_RUNNER=0 .
ARG OBSERVATORY_RUNNER=1

# The WebAssembly port runtime's host program, alternera_wasm_host
# (packages/alternera_plugin_wasm_framework: Runtime.Port). Built from the
# package's crate under its own toolchain pin (rust-toolchain.toml) and lock
# file. Only the crate is copied, so the stage stays cached until the crate
# changes and builds alongside the builder. The binary is staged under its
# Rust target triple, the directory Runtime.Port.Binary.target/0 names, and
# the builder puts it in the package's priv/ before `mix release`.
# RUST_VERSION must equal rust-toolchain.toml's channel (the build fails
# otherwise, rather than downloading a second toolchain) and the image's
# Debian follows DEBIAN_VERSION, for the same glibc as the runner.
# CARGO_BUILD_JOBS bounds the compile's CPU use.
ARG RUST_VERSION=1.100.0
ARG CARGO_BUILD_JOBS=4
FROM docker.io/rust:${RUST_VERSION}-slim-trixie AS wasm-host
ARG RUST_VERSION
ARG CARGO_BUILD_JOBS
WORKDIR /src
COPY packages/alternera_plugin_wasm_framework/native/alternera_wasm_host ./
RUN pin=$(sed -n 's/^channel = "\(.*\)"$/\1/p' rust-toolchain.toml) \
  && if [ "$pin" != "$RUST_VERSION" ]; then \
       echo "RUST_VERSION $RUST_VERSION differs from rust-toolchain.toml's $pin" >&2; exit 1; \
     fi \
  && cargo build --release --locked --jobs ${CARGO_BUILD_JOBS} \
  && target=$(rustc -vV | sed -n 's/^host: //p') \
  && mkdir -p /out/$target \
  && cp target/release/alternera_wasm_host /out/$target/

FROM ${BUILDER_IMAGE} AS builder

# install build dependencies
RUN apt-get update \
  && apt-get install -y --no-install-recommends build-essential git nodejs npm \
  && rm -rf /var/lib/apt/lists/*

# prepare build dir
WORKDIR /app

# install hex + rebar
RUN mix local.hex --force \
  && mix local.rebar --force

# set build ENV
ENV MIX_ENV="prod"

# install mix dependencies
# The plugins file and its lock exist only in an installation that has them:
# the brackets let the copy match nothing.
COPY mix.exs mix.lock plugins.loc[k] ./
COPY packages packages
# `mix deps.get` loads config.exs, which imports the environment's file, so
# that file comes along here too.
COPY config/config.exs config/${MIX_ENV}.exs config/plugins.ex[s] config/
# The SDK comes from github.com/10e-ab/alternera-sdk (`sdk/1` in mix.exs),
# private until the release: pass a token that can read it as the build
# secret `alternera_sdk_token` (compose: ALTERNERA_SDK_TOKEN in the
# environment). It reaches git through the environment of this one step,
# never a file in a layer.
RUN --mount=type=secret,id=alternera_sdk_token,required=false,mode=0444 \
    if [ -s /run/secrets/alternera_sdk_token ]; then \
      export GIT_CONFIG_COUNT=1 \
        GIT_CONFIG_KEY_0="url.https://x-access-token:$(cat /run/secrets/alternera_sdk_token)@github.com/10e-ab/alternera-sdk.insteadOf" \
        GIT_CONFIG_VALUE_0=https://github.com/10e-ab/alternera-sdk; \
    fi; \
    mix deps.get --only $MIX_ENV

# copy compile-time config files before we compile dependencies
# to ensure any relevant config change will trigger the dependencies
# to be re-compiled.
COPY config/config.exs config/${MIX_ENV}.exs config/
RUN mix deps.compile

RUN mix assets.setup

# JS deps (apexcharts, sortablejs) needed by mix assets.deploy. node_modules
# is dockerignored, so this install is the only source of it in the image.
COPY assets/package.json assets/package-lock.json assets/
RUN npm ci --prefix assets

COPY priv priv

COPY lib lib

# The user guide is compiled into AlterneraWeb.UserDocs; without the
# Markdown sources the release would carry an empty guide.
COPY docs/user docs/user

# Compile the release
RUN mix compile

COPY assets assets

# `mix assets.deploy` runs the user guide's diagram-bundle size check after
# esbuild; without it the step exits 127.
COPY scripts/check_docs_bundle_size.sh scripts/

# compile assets
RUN mix assets.deploy

# Changes to config/runtime.exs don't require recompiling the code
COPY config/runtime.exs config/

COPY rel rel
# The port runtime's host program, into the framework's priv/native/<target>/
# where Runtime.Port.Binary looks for it; the release copies it with priv/.
COPY --from=wasm-host /out packages/alternera_plugin_wasm_framework/priv/native/
RUN mix release
# A package with a LICENSE of its own (Apache 2.0) ships it, with its
# NOTICE, at licenses/<package>/ in the release: the release itself carries
# only each package's priv/. They are the packages under packages/ and the
# SDK's under deps/, where a git checkout holds the package in a
# subdirectory of its own name and a Hex one at its root.
RUN for dir in packages/*/ deps/alternera_*/; do \
      name="$(basename "$dir")"; \
      if [ -f "$dir/$name/LICENSE" ]; then dir="$dir/$name"; fi; \
      if [ -f "$dir/LICENSE" ]; then \
        mkdir -p "_build/${MIX_ENV}/rel/alternera_server/licenses/$name" && \
        cp "$dir/LICENSE" "$dir/NOTICE" "_build/${MIX_ENV}/rel/alternera_server/licenses/$name/"; \
      fi; \
    done

# h2spec (HTTP/2 conformance suite) for the Observatory's conformance runs.
# Built from source so the runner works on arm64 too — upstream publishes
# linux binaries for amd64 only. Only built when the runner stage is.
FROM docker.io/golang:1.23-alpine AS h2spec-build
ARG H2SPEC_VERSION=v2.6.0
# Cloned + built rather than `go install …@v2.6.0`: upstream's go.mod keeps the
# v1 module path on a v2 tag, which `go install` refuses.
RUN apk add --no-cache git \
  && git clone --depth 1 --branch ${H2SPEC_VERSION} https://github.com/summerwind/h2spec /src/h2spec \
  && cd /src/h2spec \
  && CGO_ENABLED=0 go build -ldflags "-X main.VERSION=${H2SPEC_VERSION#v} -X main.COMMIT=$(git rev-parse --short HEAD)" \
       -o /go/bin/h2spec ./cmd/h2spec

# testssl.sh (TLS conformance) for the Observatory's conformance runs.
# Cloned rather than downloaded: upstream ships the repository itself as the
# distribution, with no release archive. `t/` is its own test suite and `bin/`
# holds statically-linked openssl builds for other architectures — neither is
# needed, since testssl falls back to the OS openssl, which this image has.
#
# Pinned to the SAME version as the docker image TestsslRunner falls back to
# (@docker_image). A baseline is only comparable between the two runners if
# both run the same scanner, so these two versions move together or not at all.
FROM docker.io/alpine:3.20 AS testssl-src
ARG TESTSSL_VERSION=v3.2.4
RUN apk add --no-cache git \
  && git clone --depth 1 --branch ${TESTSSL_VERSION} https://github.com/testssl/testssl.sh /src/testssl \
  && rm -rf /src/testssl/.git /src/testssl/t /src/testssl/bin

# Observatory runner bundle (027): the system_test/ + load_test/ +
# conformance/ + download_test/ suites, pre-built for MIX_ENV=dev (the suites hard-require
# dev/test-only deps such as :test_server), with a pre-warmed Mix.install
# cache so NOTHING compiles or fetches at run time. Contract:
# specs/027-observatory-compiled-mode/contracts/runner_bundle.md.
FROM ${BUILDER_IMAGE} AS runner

# testssl.sh needs bash, an openssl, `hexdump` (bsdextrautils) and a DNS
# client (dnsutils) — it refuses to start without the last two even when
# invoked with --nodns none.
RUN apt-get update \
  && apt-get install -y --no-install-recommends build-essential git \
       openssl procps bsdextrautils dnsutils \
  && rm -rf /var/lib/apt/lists/*

# Build at the SAME absolute path the bundle occupies in the final image —
# Mix's _build/deps manifests embed absolute paths, so relocating the tree
# would mark everything stale and trigger a runtime recompile.
WORKDIR /app/runner

# Keep every mix/hex artifact inside the bundle so it ships as one tree and
# stays writable by the app user.
ENV MIX_ENV="dev"
ENV MIX_HOME=/app/runner/.mix
ENV HEX_HOME=/app/runner/.hex
ENV MIX_INSTALL_DIR=/app/runner/.mix_install

RUN mix local.hex --force \
  && mix local.rebar --force

COPY mix.exs mix.lock ./
COPY packages packages
# The SDK's repository needs the build secret, as in the builder above.
RUN --mount=type=secret,id=alternera_sdk_token,required=false,mode=0444 \
    if [ -s /run/secrets/alternera_sdk_token ]; then \
      export GIT_CONFIG_COUNT=1 \
        GIT_CONFIG_KEY_0="url.https://x-access-token:$(cat /run/secrets/alternera_sdk_token)@github.com/10e-ab/alternera-sdk.insteadOf" \
        GIT_CONFIG_VALUE_0=https://github.com/10e-ab/alternera-sdk; \
    fi; \
    mix deps.get

COPY config/config.exs config/dev.exs config/
RUN mix deps.compile

COPY priv priv
COPY lib lib
# The user guide compiles from these, as in the builder stage.
COPY docs/user docs/user
RUN mix compile

COPY config/runtime.exs config/
COPY system_test system_test
COPY load_test load_test
COPY conformance conformance
# 037: the Maven download verification suite. It ships no toolchain of its
# own — Maven runs in a sidecar container at run time — so this is just the
# runner script, the pom and the reports directory.
COPY download_test download_test

# Conformance suite binaries land in /usr/local/bin, which the final image
# copies wholesale from this stage (together with the Elixir toolchain).
COPY --from=h2spec-build /go/bin/h2spec /usr/local/bin/h2spec

# testssl.sh is a script plus a data directory (etc/) it locates relative to
# itself, so it goes under /usr/local/lib — which the final image copies
# alongside /usr/local/bin, keeping the symlink below resolvable.
COPY --from=testssl-src /src/testssl /usr/local/lib/testssl
RUN ln -s /usr/local/lib/testssl/testssl.sh /usr/local/bin/testssl.sh

# Pre-warm the Mix.install cache with the EXACT dep list load_test.exs uses
# (single-sourced from mix_install_deps.exs — the cache key is the list).
RUN elixir -e '{deps, _} = Code.eval_file("load_test/mix_install_deps.exs"); Mix.install(deps)'

# Manifest marks the bundle usable and carries build metadata. Git SHA is
# derived from .git/HEAD + .git/refs (the only .git paths admitted by
# .dockerignore) — the final image has no git binary.
COPY .git /tmp/gitmeta
RUN set -e; \
  ref=$(sed -n 's/^ref: //p' /tmp/gitmeta/HEAD); \
  if [ -n "$ref" ] && [ -f "/tmp/gitmeta/$ref" ]; then \
    sha=$(cat "/tmp/gitmeta/$ref"); branch=$(echo "$ref" | sed 's|refs/heads/||'); \
  elif [ -s /tmp/gitmeta/HEAD ] && [ -z "$ref" ]; then \
    sha=$(cat /tmp/gitmeta/HEAD); branch=detached; \
  else \
    sha=unknown; branch=unknown; \
  fi; \
  mkdir -p system_test/reports load_test/reports conformance/reports download_test/reports download_test/tmp; \
  { \
    echo "runner_version=1"; \
    echo "git_sha=$sha"; \
    echo "git_branch=$branch"; \
    echo "built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"; \
    echo "mix_env=dev"; \
  } > RUNNER_MANIFEST; \
  rm -rf /tmp/gitmeta

# start a new build stage so that the final image will only contain
# the compiled release and other runtime necessities
FROM ${RUNNER_IMAGE} AS final-base

# curl + netcat are used by the runner scripts (health probes, ntfy); they are
# tiny and harmless in the slim variant, so they stay in the shared base.
RUN apt-get update \
  && apt-get install -y --no-install-recommends libstdc++6 openssl libncurses6 locales ca-certificates curl netcat-openbsd \
  && rm -rf /var/lib/apt/lists/*

# Set the locale
RUN sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen \
  && locale-gen

ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8

WORKDIR "/app"
RUN chown nobody /app

# Mount points for persistent data (certificates, stored bodies) and logs.
# Created here so named volumes inherit nobody ownership on first use.
RUN mkdir -p /app/priv /app/logs && chown nobody /app/priv /app/logs

# set runner ENV
ENV MIX_ENV="prod"

# Only copy the final release from the build stage
COPY --from=builder --chown=nobody:root /app/_build/${MIX_ENV}/rel/alternera_server ./

# The licence terms travel with the image: Alternera's at /app/LICENSE, the
# Apache packages' at /app/licenses/<package>/ (from the builder), and the
# third-party notices for what the WebAssembly packages bundle in their priv
# directories, which the release carries:
# lib/alternera_plugin_*/priv/THIRD_PARTY_NOTICES.txt.
COPY --chown=nobody:root LICENSE ./LICENSE

USER nobody

# If using an environment that doesn't automatically reap zombie processes, it is
# advised to add an init process such as tini via `apt-get install`
# above and adding an entrypoint. See https://github.com/krallin/tini for details
# ENTRYPOINT ["/tini", "--"]

CMD ["/app/bin/server"]

# Slim variant — identical to the pre-027 image.
FROM final-base AS final-0

# Runner variant — adds the pre-built test-suite bundle and the Elixir/OTP
# toolchain (mix run / elixir for the runner scripts). config/runtime.exs
# defaults OBSERVATORY_RUNNER_ROOT to /app/runner in releases.
FROM final-base AS final-1

# The conformance runner shells out to testssl.sh, which needs `hexdump`
# and a DNS client present even for a --nodns scan. They are installed only
# in the runner-bearing variant so the slim image stays slim. final-base ends
# as nobody, which cannot install packages.
USER root
RUN apt-get update \
  && apt-get install -y --no-install-recommends procps bsdextrautils dnsutils \
  && rm -rf /var/lib/apt/lists/*
USER nobody

COPY --from=runner /usr/local/lib /usr/local/lib
COPY --from=runner /usr/local/bin /usr/local/bin
COPY --from=runner --chown=nobody:root /app/runner /app/runner

# mix/hex state lives inside the bundle (writable by the app user); the
# runner scripts run with MIX_ENV=dev, passed per-spawn by the TestWorker.
ENV MIX_HOME=/app/runner/.mix
ENV HEX_HOME=/app/runner/.hex

FROM final-${OBSERVATORY_RUNNER} AS final
