defmodule Alternera.Conformance do
  @moduledoc """
  Protocol-conformance suites: external, off-the-shelf test suites (h2spec,
  Autobahn, testssl.sh, the HTTP Garden and Http11Probe today) run
  against a live proxy
  and recorded as Observatory runs of type `:conformance`.

  A conformance run is NOT a system test: the suite is somebody else's
  assertions about the protocol, the interesting output is the per-case
  matrix and how it moved since the previous run, and a red case is a
  finding to triage — not a gate. Hence the separate run type, the
  per-case `TestResult` rows, and the run-to-run diff the worker stores in
  `TestRun.config["diff"]`.

  ## Layout

    * `conformance/run_conformance.sh <suite>` — runner entry point the
      Observatory `TestWorker` spawns (same contract as
      `system_test/run_system_test.sh`: streams output, writes a JSON
      report under `conformance/reports/`, ends with the exit sentinel).
    * `conformance/suites/<suite>.exs` — per-suite `mix run` script; a thin
      shell around the runner module below so the logic is compiled,
      typed, and unit-tested.
    * `Alternera.Conformance.H2specRunner` — both h2spec suites (the
      reverse TLS listener and the forward port over h2c, behind
      `:listener`): sets up the fixtures, executes h2spec, parses the JUnit
      report, tears the fixtures down, writes the report.
    * `Alternera.Conformance.H2specJunit` — pure JUnit parser, with
      `Alternera.Conformance.H2specReport` for the reverse-baseline
      comparison and the run-validity refusals, and
      `Alternera.Conformance.H2cPreflight` for the forward run's
      one-exchange preflight.
    * `Alternera.Conformance.AutobahnRunner` — both Autobahn roles
      (our server role and our upstream-client role), with
      `Alternera.Conformance.AutobahnReport` as the pure parser.
    * `Alternera.Conformance.TestsslRunner` — both TLS targets (the
      secure ingress and the reverse listener), with
      `Alternera.Conformance.TestsslReport` as the pure parser.
    * `Alternera.Conformance.HttpGardenRunner` — both HTTP Garden
      differential suites (the reverse listener and the forward port, behind
      `:listener`), with `Alternera.Conformance.HttpGardenCorpus`
      (the payloads) and `Alternera.Conformance.HttpGardenReport` (the
      verdict) as its pure halves, and
      `Alternera.Conformance.LoopbackRelay` giving the forward run its
      source address.
    * `Alternera.Conformance.Fixtures` — the JSON:API fixture
      scaffolding (tenant flags, certificate, reverse site) both runners
      share.

  ## Report contract (`conformance/reports/conformance_<suite>_<ts>.json`)

  Read by `TestWorker.process_conformance_report/3`:

      {
        "schema": 1,
        "suite": "h2spec-reverse",
        "status": "completed" | "error",
        "error": null | "human message",
        "runner": "…",                       # binary path or docker image
        "target": {"host": "localhost", "port": 8443},
        "selection": {"cases": [], "exclude": []},   # [] = the whole suite
        "started_at": iso8601, "finished_at": iso8601,
        "total": n, "passed": n, "failed": n, "skipped": n,
        "cases": [{"id": "http2/5.1/2", "section": "http2/5.1",
                   "title": "…", "status": "pass"|"fail"|"skip",
                   "detail": "expected … | got …", "duration_ms": 3}],
        "observations": {…},                 # optional, suite-specific
        "artifacts": {"junit": path, "log": path}
      }

  `selection` records what the run was ASKED to execute, so the run-to-run
  diff only compares like with like — a subset run must not report every
  unexecuted case as "fixed".
  """

  use Boundary,
    top_level?: true,
    deps: [Alternera, Alternera.Proxy],
    exports: :all

  @suites [
    %{
      id: "h2spec-reverse",
      # Renamed from the bare `h2spec` on 2026-08-23 so the id names its door
      # the way every other paired suite does (`testssl-reverse`,
      # `http11probe-reverse`, `http-garden-reverse`). The id names every
      # report file on disk, the Observatory's run history and the baseline
      # the forward suite diffs against — a rename moves all three, so
      # existing `conformance_h2spec_*.json` reports and `test_runs` rows
      # with `protocol = "h2spec"` have to be renamed with it or the run
      # history and the forward suite's baseline lookup both go blank.
      name: "h2spec (reverse proxy)",
      description: "HTTP/2 (RFC 7540) + HPACK (RFC 7541) server conformance",
      script: "conformance/suites/h2spec-reverse.exs",
      # Where the suite connects: the TLS reverse listener. The plain
      # reverse listener has no h2c prior-knowledge path, and the forward
      # port needs the whole split-horizon topology of `h2spec-forward` —
      # see the runner's moduledoc.
      target: "reverse TLS listener",
      # h2spec is baked into the runner bundle and installable locally, so
      # the suite has no external prerequisite beyond the runner tree.
      requires: []
    },
    %{
      id: "h2spec-forward",
      name: "h2spec (forward proxy)",
      description:
        "The same 147 HTTP/2 + HPACK assertions through the forward proxy port over h2c, " <>
          "which runs the HEADERS peek loop in front of the codec; each case is annotated " <>
          "with what the reverse listener did",
      script: "conformance/suites/h2spec-forward.exs",
      target: "forward proxy port (h2c)",
      # Docker-only: h2spec has ONE host flag, and the forward topology
      # needs that name to resolve to the relay for h2spec and to the
      # origin for the proxy — see the runner's moduledoc. Plus the same
      # host prerequisites as http11probe-forward, which the preflight
      # verifies with a real h2c exchange.
      requires: [:docker]
    },
    %{
      id: "autobahn-server",
      name: "Autobahn (server role)",
      description:
        "WebSocket (RFC 6455) + permessage-deflate (RFC 7692): inbound upgrades and the relay",
      script: "conformance/suites/autobahn-server.exs",
      target: "reverse plain listener",
      requires: [:docker]
    },
    %{
      id: "autobahn-client",
      name: "Autobahn (client role)",
      description: "WebSocket (RFC 6455) + permessage-deflate: the relay's upstream leg",
      script: "conformance/suites/autobahn-client.exs",
      target: "reverse plain listener",
      requires: [:docker]
    },
    %{
      id: "testssl-ingress",
      name: "testssl.sh (secure ingress)",
      description:
        "TLS configuration of the proxy port: protocols, ciphers, key exchange, " <>
          "certificate and known vulnerabilities",
      script: "conformance/suites/testssl-ingress.exs",
      # The ONLY suite that needs no fixtures and no dashboard: it scans
      # the proxy port, which serves TLS out of the box.
      target: "secure ingress on the proxy port",
      requires: []
    },
    %{
      id: "testssl-reverse",
      name: "testssl.sh (reverse listener)",
      description:
        "TLS configuration of the reverse listener, including whether it serves the " <>
          "certificate chain it was given",
      script: "conformance/suites/testssl-reverse.exs",
      target: "reverse TLS listener",
      requires: []
    },
    %{
      id: "http11probe-reverse",
      name: "Http11Probe (reverse listener)",
      description:
        "HTTP/1.1 against what RFC 9110/9112 REQUIRE: compliance, request smuggling, " <>
          "malformed input, normalization and connection handling, scored per test and " <>
          "comparable with the tool's published grid of 40+ servers",
      script: "conformance/suites/http11probe-reverse.exs",
      target: "reverse plain listener",
      # The CLI is .NET, which the runner bundle does not carry, so the
      # suite runs from a docker image built once by
      # `conformance/http11probe_prepare.sh`; the runner names the script
      # when the image is missing.
      requires: [:docker]
    },
    %{
      id: "http11probe-forward",
      name: "Http11Probe (forward proxy)",
      description:
        "The same normative corpus through the forward proxy port, which runs only the " <>
          "lenient head parser; each case is annotated with what the reverse listener did",
      script: "conformance/suites/http11probe-forward.exs",
      target: "forward proxy port",
      # Docker as above, plus host prerequisites the preflight verifies
      # with a real request: an IP-bound proxy user for the relay's source
      # address, and `probe` resolving to the origin (and allowlisted) on
      # the PROXY host — see the runner's moduledoc for why the two ends
      # must resolve the same name differently.
      requires: [:docker]
    },
    %{
      id: "http-garden-reverse",
      name: "HTTP Garden (reverse listener)",
      description:
        "HTTP/1.1 request parsing and forwarding, differentially against reference " <>
          "proxies: what did each one emit for the same bytes?",
      script: "conformance/suites/http-garden-reverse.exs",
      target: "reverse plain listener, vs reference transducers",
      # Every reference transducer is a from-source docker build, so this
      # suite needs docker AND a one-time `conformance/http_garden_prepare.sh`;
      # the runner checks for the images and says so when they are missing.
      requires: [:docker]
    },
    %{
      id: "http-garden-forward",
      name: "HTTP Garden (forward proxy)",
      description:
        "The same differential HTTP/1.1 corpus through the forward proxy port, which runs " <>
          "only the lenient head parser; each case is annotated with what the reverse " <>
          "listener did",
      script: "conformance/suites/http-garden-forward.exs",
      target: "forward proxy port, vs reference transducers",
      # Docker as above, plus host prerequisites the runner's preflight
      # verifies with a real request: an IP-bound proxy user for the relay's
      # source address, `a` resolving to loopback, `a` on the SSRF allowlist.
      requires: [:docker]
    }
  ]

  @doc "All known suites, in display order."
  def suites, do: @suites

  @doc "Suite ids (`protocol` values of conformance runs)."
  def suite_ids, do: Enum.map(@suites, & &1.id)

  @doc "Suite definition by id, or nil."
  def suite(id) when is_binary(id), do: Enum.find(@suites, &(&1.id == id))
  def suite(_), do: nil

  def valid_suite?(id), do: suite(id) != nil

  @doc """
  Whether `pattern` is usable as one case selector (`sections`, `cases`,
  `exclude_cases`): one token of at most 128 characters, no whitespace,
  comma or control character, and no leading `-`.

  The runners split `CONFORMANCE_CASES` on whitespace and commas, and
  `H2specRunner` appends the tokens to h2spec's argv, so a token that
  starts with `-` is read as an h2spec flag: `-h`/`-p` retarget the run at
  any host and port, `-j` writes the JUnit report over any file the node
  can write. Case ids of every suite are word characters, `/`, `.`, `*`
  and `-` inside a token, so nothing legitimate is refused.
  """
  def valid_case_pattern?(pattern) when is_binary(pattern) do
    Regex.match?(~r/\A[^\s,\x00-\x1F\x7F-][^\s,\x00-\x1F\x7F]{0,127}\z/u, pattern)
  end

  def valid_case_pattern?(_pattern), do: false

  @doc "Default suite for triggers that don't name one."
  def default_suite_id, do: hd(@suites).id

  @doc """
  The suites a trigger asked for, in request order and deduplicated:
  `"suites"` (a list) wins over `"suite"`, and a trigger naming neither
  gets the default. Never empty; ids are NOT validated here — see
  `valid_suite?/1`.
  """
  def requested_suites(config) when is_map(config) do
    suites =
      case Map.get(config, "suites") do
        [_ | _] = list -> list
        _ -> [Map.get(config, "suite")]
      end

    suites
    |> Enum.map(fn
      nil -> default_suite_id()
      id -> to_string(id)
    end)
    |> Enum.uniq()
  end

  @doc """
  Root directory the runner scripts are spawned from.

  Configured via `:observatory_runner_root` (set in `config/runtime.exs` for
  releases, or `OBSERVATORY_RUNNER_ROOT`); falls back to the current working
  directory, which is correct for a dev checkout.
  """
  def runner_root do
    Alternera.ScopedEnv.get(:observatory_runner_root) || File.cwd!()
  end

  @doc """
  Directory the runner writes reports to (`<runner_root>/conformance/reports`).
  """
  def reports_dir(root \\ runner_root()) do
    Path.join([root, "conformance", "reports"])
  end

  @doc "Regex matching a suite's report file names."
  def report_file_regex(suite_id) do
    ~r/^conformance_#{Regex.escape(suite_id)}_\d{8}_\d{6}\.json$/
  end

  @doc """
  True when the conformance runner tree is present next to the runner root
  (a dev checkout or a runner bundle built with it).
  """
  def runner_available?(root \\ runner_root()) do
    File.regular?(Path.join([root, "conformance", "run_conformance.sh"]))
  end

  @doc """
  True when this deployment can run `suite_id`: the runner tree is present
  AND every external prerequisite the suite declares is satisfied.

  Autobahn ships only as a Python 2 docker image, so it is docker-only and
  cannot be baked into the runner bundle the way the h2spec binary is.
  """
  @spec suite_available?(String.t() | map(), Path.t()) :: boolean()
  def suite_available?(suite_id, root \\ runner_root())

  def suite_available?(suite_id, root) when is_binary(suite_id) do
    case suite(suite_id) do
      nil -> false
      suite -> suite_available?(suite, root)
    end
  end

  def suite_available?(%{requires: requires}, root) do
    runner_available?(root) and Enum.all?(requires, &requirement_met?/1)
  end

  @doc """
  Why a suite cannot run here, as an operator-facing sentence, or nil when
  it can.
  """
  @spec unavailable_reason(String.t() | map(), Path.t()) :: String.t() | nil
  def unavailable_reason(suite_id, root \\ runner_root())

  def unavailable_reason(suite_id, root) when is_binary(suite_id) do
    case suite(suite_id) do
      nil -> "Unknown conformance suite #{inspect(suite_id)}"
      suite -> unavailable_reason(suite, root)
    end
  end

  def unavailable_reason(%{} = suite, root),
    do: reason(suite, runner_available?(root), &requirement_met?/1)

  # Why `suite` cannot run, given whether the runner is there and a
  # function that says whether a requirement is met.
  defp reason(suite, runner?, met?) do
    cond do
      not runner? ->
        "The conformance runner is not bundled with this deployment"

      missing = Enum.find(suite.requires, &(not met?.(&1))) ->
        "#{suite.name} needs #{requirement_name(missing)} on the machine running the suite"

      true ->
        nil
    end
  end

  @doc """
  Every suite with `available?` and `unavailable_reason` as
  `suite_available?/2` and `unavailable_reason/2` give them, the runner and
  each requirement checked once for all of them rather than once per suite
  and function. The Observatory page builds its picker from it on each
  mount; each check is a file-server call (`File.regular?/1`, a `PATH` scan
  for an executable), and the node has one file server.
  """
  @spec availability(Path.t()) :: [map()]
  def availability(root \\ runner_root()) do
    runner? = runner_available?(root)

    met =
      suites()
      |> Enum.flat_map(& &1.requires)
      |> Enum.uniq()
      |> Map.new(&{&1, requirement_met?(&1)})

    Enum.map(suites(), fn suite ->
      reason = reason(suite, runner?, &Map.fetch!(met, &1))
      Map.merge(suite, %{available?: reason == nil, unavailable_reason: reason})
    end)
  end

  defp requirement_met?(:docker), do: System.find_executable("docker") != nil
  defp requirement_met?(_), do: false

  defp requirement_name(:docker), do: "docker"
  defp requirement_name(other), do: to_string(other)

  @doc """
  Rewrites an in-process absolute path to the path the HOST's Docker daemon
  must use for a `docker run -v` bind mount source.

  Every docker-based runner (h2spec, Autobahn, HTTP Garden, Http11Probe,
  testssl.sh) bind-mounts a reports/work directory it just wrote to and
  expects the spawned container to see the same files. That holds when this
  process's `docker` CLI talks to a *local* daemon — the CLI and the daemon
  share a filesystem. It breaks under Docker-outside-of-Docker: when this
  app itself runs inside a container (dev container, CI) and reaches the
  HOST's daemon over the bind-mounted socket, `docker run` spawns a
  *sibling* container, and any `-v` source is resolved by the daemon against
  the HOST filesystem — not this process's. An absolute path like
  `/app/conformance/reports` then means "create an empty `/app` on the
  host," not "the directory I just wrote."

  `HOST_PROJECT_DIR` (set in docker-compose.yml to the host's project
  checkout path) names where this container's `/app` actually lives on the
  host; every write under `/app` reaches the host at the same relative
  offset because of the `.:/app` bind mount. Set it only when running this
  way. Outside a container (bare-metal CI, a developer's host) it's unset
  and paths pass through unchanged.
  """
  @spec docker_mount_path(Path.t()) :: Path.t()
  def docker_mount_path(path) do
    expanded = Path.expand(path)

    case System.get_env("HOST_PROJECT_DIR") do
      nil ->
        expanded

      host_root ->
        # Rewrite by PATH SEGMENT, not by string prefix. `/app` is a prefix of
        # `/apparmor` and `/app_data` too, and a plain
        # `String.replace_prefix/3` would happily turn those into
        # `<host_root>armor` — a path that does not exist, handed to `docker
        # -v` where it silently becomes an empty directory.
        cond do
          expanded == "/app" ->
            host_root

          String.starts_with?(expanded, "/app/") ->
            host_root <> binary_part(expanded, 4, byte_size(expanded) - 4)

          true ->
            expanded
        end
    end
  end

  @doc """
  The section a case id belongs to: the id minus its last segment.

  Suites number cases differently — h2spec's ids are slash-separated
  (`http2/5.1/2` in section `http2/5.1`), Autobahn's are dotted
  (`9.1.1` in section `9.1`, `2.11` in section `2`) — so the separator is
  whichever one the id uses. A single-segment id has no section.
  """
  @spec case_section(String.t() | nil) :: String.t()
  def case_section(nil), do: ""

  def case_section(case_id) when is_binary(case_id) do
    separator = if String.contains?(case_id, "/"), do: "/", else: "."

    case String.split(case_id, separator) do
      [_single] -> ""
      parts -> parts |> Enum.drop(-1) |> Enum.join(separator)
    end
  end

  @doc """
  Sort key ordering case ids the way the spec numbers them.

  Segments are compared NUMERICALLY where they are numbers, so `6.10`
  follows `6.2` and Autobahn's `10.1.1` follows `9.9.6`, and
  lexicographically otherwise (h2spec's `generic` / `hpack` / `http2`
  prefixes). Because a case id starts with its section's segments, sorting
  by this key also groups sections contiguously.
  """
  @spec case_sort_key(String.t() | nil) :: [{0 | 1, integer(), String.t()}]
  def case_sort_key(nil), do: []

  def case_sort_key(case_id) when is_binary(case_id) do
    case_id
    |> String.split(["/", "."], trim: true)
    |> Enum.map(fn segment ->
      case Integer.parse(segment) do
        {number, ""} -> {0, number, ""}
        _ -> {1, 0, segment}
      end
    end)
  end
end
