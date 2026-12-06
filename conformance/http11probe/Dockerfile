# `http11probe` — Http11Probe's CLI, built from the pinned checkout.
#
# The probe is target-agnostic and could run from the host `dotnet`, but
# the image exists for two reasons that are not convenience:
#
#   1. The FORWARD suite needs the probe to resolve the target name
#      DIFFERENTLY from the proxy — the probe must reach the relay while
#      the proxy reaches the origin, both under the same `Host` value
#      (see `Http11ProbeRunner`'s moduledoc). A container gets its own
#      resolver via `--add-host`; a host process would need /etc/hosts to
#      say two things at once.
#   2. The runner bundle (`docs/design/OBSERVATORY_COMPILED_MODE.md`) carries no
#      .NET toolchain, and baking one in for one suite is worse than
#      pulling an image.
#
# Build context is the VENDORED CHECKOUT, not this directory:
#   docker build -t http11probe:<sha> -f conformance/http11probe/Dockerfile \
#     conformance/vendor/http11probe
#
# `conformance/http11probe_prepare.sh` does exactly that, at the SHA
# pinned in `lib/alternera/conformance/http11_probe_runner.ex`.
FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build

WORKDIR /src
COPY . .

# Only the CLI: the bundled reference servers under src/Servers/ are other
# people's origins and have nothing to do with probing ours.
RUN dotnet publish src/Http11Probe.Cli/Http11Probe.Cli.csproj -c Release -o /app

FROM mcr.microsoft.com/dotnet/runtime:10.0

COPY --from=build /app /app
WORKDIR /work

ENTRYPOINT ["/app/Http11Probe.Cli"]
CMD ["--help"]
