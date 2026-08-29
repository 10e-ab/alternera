defmodule ReactiveProxy.Conformance.HttpGardenRunner do
  @moduledoc """
  Runs the HTTP Garden (https://github.com/narfindustries/http-garden)
  against a LIVE proxy and produces the report described in
  `ReactiveProxy.Conformance`. Two suites live here behind `:listener`:

    * `http-garden-reverse` — the PLAIN reverse listener (`:8080`), reached
      through `ReverseProxy.Ingress`'s strict parser and then the forwarder.
    * `http-garden-forward` — the forward proxy port (`:8888`), reached
      through the lenient front-door peek and the same forwarder. Same
      corpus, same references, same judge; a different first parser.

  Unlike every other suite here, the garden is not a test suite — it is a
  differential fuzzer. It sends a payload through several proxies to an
  echo server and shows where they disagree about what to emit. What that
  buys a proxy is the one thing h2spec, Autobahn and testssl cannot give:
  a second opinion. A red case is "fourteen years of other people's
  smuggling bugs say you are the odd one out here", not "you violated a
  MUST".

      driver (container on the garden's compose network)
        ├─► haproxy      ──► its own echo   ┐
        ├─► nginx_proxy  ──► its own echo   ├─ what did each proxy EMIT?
        ├─► pound        ──► its own echo   │
        └─► ReactiveProxy reverse :8080 ──► the garden's echo (container)

      forward:
        └─► host.docker.internal:18888 ─ LoopbackRelay ─► :8888 from 127.0.0.3
                                                            └─► a:80 = the echo
                                                                (172.31.244.10,
                                                                 its own bridge —
                                                                 no host port)

  ## The three pieces, and why they are split that way

    * `HttpGardenCorpus` (Elixir, pure) — the payloads. Upstream's own
      transducer trophies, its quirk probes, and our known seams.
    * `conformance/http_garden/driver.py` — only what needs the garden's
      code: round-trip, classify, and upstream's own pairwise
      `categorize_discrepancy`.
    * `HttpGardenReport` (Elixir, pure) — the verdict, so it is testable
      without docker. Its moduledoc explains why the verdict cannot be
      `categorize_discrepancy` alone.

  ## We are registered, not built

  `external-services.yml` lets a service be declared with an explicit
  address instead of a container, and nothing in the garden's tooling
  touches `.container` for such a service. So the RUNNING proxy joins as a
  transducer at `host.docker.internal:<reverse http port>` — no image of
  ours, no Elixir build or database inside a garden container.

  It also means the proxy is NOT restarted between payloads, which is
  deliberate: a payload that leaves a pooled upstream mid-request is a
  finding, and the canary after every case is what turns it into one.

  ## The forward suite: identity and routing without fixtures

  A container reaching the host arrives as `127.0.0.1`, which a real
  tenant already owns. `LoopbackRelay` (in this BEAM) re-dials the proxy
  FROM `127.0.0.3` — the address `system_test/setup_tenants.exs` binds to
  the System Test tenant's IP-authed proxy user — so the run is
  attributed without creating any auth fixture.

  The corpus says `Host: a` and the forward path dials what `Host` says,
  so `a` must resolve to the echo's bridge address in the PROXY's
  `/etc/hosts` (the app container copies the host's file at creation, so
  the line goes there and the container is recreated to pick it up), and
  `a` must be on the proxy's SSRF allowlist. The echo owns port 80 in its
  own namespace rather than on the host's, so the suite still runs on a
  host whose port 80 is taken.

  NOT a `rewrite_host` rule: a transforming rule makes the
  forwarder REBUILD the header block from its parsed view, which erases
  exactly the lenient-parse findings this door exists to measure. The
  preflight sends one real request through the relay before any
  container is started and turns each failure mode into an operator
  message (see `HTTP_GARDEN_FORWARD_PLAN.md`).

  ## Prerequisites are a separate step

  Every garden image compiles its target from source under
  clang + ASan at `-O0`; a first build is tens of minutes. That must never
  happen inside a timed run, so `conformance/http_garden_prepare.sh` clones
  the pinned SHA and builds the images, and this runner refuses with a
  pointer to it when anything is missing. The registry declares
  `requires: [:docker]`.

  Runs in the RUNNER's BEAM (`mix run --no-start`), not the proxy's.
  """

  alias ReactiveProxy.Conformance
  alias ReactiveProxy.Conformance.Fixtures
  alias ReactiveProxy.Conformance.HttpGardenCorpus
  alias ReactiveProxy.Conformance.HttpGardenReport
  alias ReactiveProxy.Conformance.LoopbackRelay
  alias ReactiveProxy.Conformance.Waivers

  require Logger

  @suites %{reverse: "http-garden-reverse", forward: "http-garden-forward"}
  @listeners Map.keys(@suites)

  # Forward suite: the corpus says `Host: a` with no port, so the proxy
  # dials `a:80` — port 80 is not a knob. The ADDRESS in front of it is,
  # and that is the whole trick: the echo gets a network namespace of its
  # own on a dedicated bridge, so it owns port 80 there no matter who
  # holds port 80 on the host (F30 — caddy did, and no loopback alias
  # dodges a wildcard `*:80` bind). Nothing is published; the proxy, which
  # runs in the host namespace, routes to the bridge like any container.
  #
  # `a` must resolve to the echo address in the PROXY's `/etc/hosts`. The
  # app container copies the host's file (and only copies it while
  # `extra_hosts:` is unset — setting that key makes docker generate the
  # file and drops the machine's own hostname), so the line goes in the
  # HOST's /etc/hosts and the container has to be recreated to see it.
  # `HTTP_GARDEN_ECHO_IP` moves the echo off the default address for a host
  # where 172.31.244.0/24 already belongs to something else. The preflight in
  # `conformance/run_conformance.sh` reads the same variable to decide which
  # address it expects `a` to carry in /etc/hosts, so the two MUST agree —
  # honouring it there and hard-coding it here made the preflight validate an
  # address the run would never use, and the failure surfaced much later.
  @default_forward_echo_ip "172.31.244.10"
  @forward_echo_port 80
  @echo_network "conformance-garden-echo-net"
  @default_relay_port 18_888
  @default_source_ip "127.0.0.3"

  # Pinned: the corpus is upstream's trophy list and the judge is upstream's
  # `diff.py`, so a checkout bump can move the baseline with no code change.
  # Treat a bump as a deliberate re-baseline.
  @garden_sha "b417e806c1b15e8ea0b9312f81a91fbdcbc7a83e"
  @garden_repo "https://github.com/narfindustries/http-garden"

  # Hard-coded in tools/targets.py as _NETWORK_NAME.
  @network "http-garden_default"
  @compose_project "http-garden"

  @driver_image "garden-tools"
  @docker_hostname "host.docker.internal"
  @our_name "reactive_proxy"
  @default_refs ~w(haproxy nginx_proxy pound)
  @default_echo_port 56_062

  # ~50 cases x 4 transducers, each waiting out the garden's per-recv
  # silence window, plus ~15 quirk probes per transducer. The spike ran the
  # whole thing in minutes; 20 leaves room under the worker's 70-minute cap.
  @default_timeout_ms 20 * 60 * 1_000

  @echo_container "conformance-garden-echo"
  @driver_container "conformance-garden-driver"

  @type listener :: :reverse | :forward

  @type opts :: [
          listener: listener(),
          api_base_url: String.t(),
          api_key: String.t(),
          tenant_id: String.t(),
          reverse_http_port: pos_integer(),
          proxy_host: String.t(),
          proxy_port: pos_integer(),
          relay_port: pos_integer(),
          relay_bind: String.t(),
          source_ip: String.t(),
          reports_dir: Path.t(),
          garden_dir: Path.t(),
          refs: [String.t()],
          echo_port: pos_integer(),
          driver_image: String.t(),
          cases: [String.t()],
          exclude_cases: [String.t()],
          skip_quirks: boolean(),
          timeout_ms: pos_integer(),
          log: (String.t() -> any())
        ]

  @doc "Suite id for a listener, as registered in `ReactiveProxy.Conformance`."
  @spec suite_id(listener()) :: String.t()
  def suite_id(listener \\ :reverse), do: Map.fetch!(@suites, listener)

  @doc "The listeners this runner knows."
  def listeners, do: @listeners

  @doc """
  Where the PROXY dials the echo for `opts`' listener.

  Reverse publishes it on a host port (the site's fixed upstream is
  `127.0.0.1:<echo_port>`); forward gives it a bridge address of its own
  and never touches a host port, because `Host: a` pins the port to 80 and
  the host's 80 may well belong to something else.
  """
  @spec echo_endpoint(opts()) :: {String.t(), pos_integer()}
  def echo_endpoint(opts) do
    case Keyword.fetch!(opts, :listener) do
      :reverse -> {"127.0.0.1", Keyword.fetch!(opts, :echo_port)}
      :forward -> {forward_echo_ip(), @forward_echo_port}
    end
  end

  @doc "The port the garden's driver reaches us on, for `opts`' listener."
  @spec our_port(opts()) :: pos_integer()
  def our_port(opts) do
    case Keyword.fetch!(opts, :listener) do
      :reverse -> Keyword.fetch!(opts, :reverse_http_port)
      :forward -> Keyword.fetch!(opts, :relay_port)
    end
  end

  defp suite(opts), do: suite_id(Keyword.fetch!(opts, :listener))
  defp tag(opts), do: "[#{suite(opts)}]"

  @doc "The garden commit this suite is pinned to."
  def garden_sha, do: @garden_sha

  @doc "Upstream repository, for the prepare script and error messages."
  def garden_repo, do: @garden_repo

  @doc "Default reference transducers."
  def default_refs, do: @default_refs

  @doc """
  Builds `run/1` options from the runner environment for a listener
  (`:reverse` when only extra options are given). `{:error, message}`
  when a required variable is missing, so the suite script can exit 2 with
  something an operator can act on.
  """
  @spec opts_from_env(listener() | keyword()) :: {:ok, opts()} | {:error, String.t()}
  def opts_from_env(listener_or_extra \\ [])
  def opts_from_env(extra) when is_list(extra), do: opts_from_env(:reverse, extra)
  def opts_from_env(listener) when listener in @listeners, do: opts_from_env(listener, [])

  @spec opts_from_env(listener(), keyword()) :: {:ok, opts()} | {:error, String.t()}
  def opts_from_env(listener, extra) when listener in @listeners and is_list(extra) do
    with {:ok, api_key} <- env_api_key(),
         {:ok, tenant_id} <- env_tenant_id() do
      {:ok,
       Keyword.merge(
         [
           listener: listener,
           api_base_url: env_api_base_url(),
           api_key: api_key,
           tenant_id: tenant_id,
           reverse_http_port: env_integer("CONFORMANCE_REVERSE_HTTP_PORT", 8080),
           proxy_host: env("PROXY_HOST", "127.0.0.1"),
           proxy_port: env_integer("PROXY_PORT", 8888),
           relay_port: env_integer("HTTP_GARDEN_RELAY_PORT", @default_relay_port),
           relay_bind: env("HTTP_GARDEN_RELAY_BIND", default_relay_bind()),
           source_ip: env("HTTP_GARDEN_SOURCE_IP", @default_source_ip),
           reports_dir: env("CONFORMANCE_REPORTS_DIR", "conformance/reports"),
           garden_dir: env("HTTP_GARDEN_DIR", default_garden_dir()),
           refs: env_list("HTTP_GARDEN_REFS", @default_refs),
           echo_port: env_integer("HTTP_GARDEN_ECHO_PORT", @default_echo_port),
           driver_image: env("HTTP_GARDEN_IMAGE", @driver_image),
           cases: env_patterns("CONFORMANCE_CASES"),
           exclude_cases: env_patterns("CONFORMANCE_EXCLUDE_CASES"),
           skip_quirks: env("HTTP_GARDEN_SKIP_QUIRKS", "") in ~w(1 true yes),
           timeout_ms: env_integer("HTTP_GARDEN_TIMEOUT_MS", @default_timeout_ms)
         ],
         extra
       )}
    end
  end

  @doc "Where the vendored garden checkout lives by default."
  def default_garden_dir, do: Path.join(["conformance", "vendor", "http-garden"])

  # Where the relay listens. Docker Desktop (macOS) delivers
  # `host.docker.internal` to the host's loopback — measured 2026-08-22 —
  # so loopback is enough there and keeps the System Test identity off the
  # LAN. On Linux the driver arrives via `--add-host=…:host-gateway`, i.e.
  # on the docker bridge, which a loopback-bound socket cannot see.
  @doc false
  def default_relay_bind do
    case :os.type() do
      {:unix, :linux} -> "0.0.0.0"
      _ -> "127.0.0.1"
    end
  end

  defp env(name, default) do
    case System.get_env(name) do
      value when is_binary(value) and value != "" -> value
      _ -> default
    end
  end

  defp env_integer(name, default) do
    case Integer.parse(env(name, "")) do
      {value, _} when value > 0 -> value
      _ -> default
    end
  end

  defp env_list(name, default) do
    case env(name, "") |> String.split([",", " "], trim: true) do
      [] -> default
      values -> values
    end
  end

  defp env_patterns(name), do: env(name, "") |> String.split([" ", ","], trim: true)

  defp env_api_base_url do
    case System.get_env("API_BASE_URL") do
      url when is_binary(url) and url != "" ->
        String.trim_trailing(url, "/")

      _ ->
        "http://#{env("PHOENIX_HOST", "127.0.0.1")}:#{env("PHOENIX_PORT", "4000")}"
    end
  end

  defp env_api_key do
    case System.get_env("TEST_API_KEY") do
      key when is_binary(key) and key != "" ->
        {:ok, key}

      _ ->
        path = Path.join(File.cwd!(), ".system_test_api_key")

        case File.read(path) do
          {:ok, contents} when byte_size(contents) > 0 -> {:ok, String.trim(contents)}
          _ -> {:error, "TEST_API_KEY is not set and #{path} could not be read"}
        end
    end
  end

  defp env_tenant_id do
    case System.get_env("TEST_TENANT_ID") do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:error, "TEST_TENANT_ID is not set — the suite creates its reverse site in it"}
    end
  end

  # ── run ───────────────────────────────────────────────────────────────

  @doc """
  Runs the suite. `{:ok, report}` when the driver executed (regardless of
  how many cases failed), `{:error, reason}` when it could not run. The
  JSON report is written either way; on error it carries
  `"status" => "error"` so the Observatory marks the run `:error`, not
  `:failed`.
  """
  @spec run(opts()) :: {:ok, map()} | {:error, String.t()}
  def run(opts) do
    log = Keyword.get(opts, :log, &IO.puts/1)
    suite = suite(opts)
    started_at = DateTime.utc_now()
    reports_dir = Keyword.fetch!(opts, :reports_dir)
    stamp = Calendar.strftime(started_at, "%Y%m%d_%H%M%S")
    File.mkdir_p!(reports_dir)
    paths = paths(suite, reports_dir, stamp)
    File.mkdir_p!(paths.work)

    base = %{
      "schema" => 1,
      "suite" => suite,
      "started_at" => DateTime.to_iso8601(started_at),
      "selection" => selection(opts),
      "artifacts" => %{"results" => paths.results, "log" => paths.log}
    }

    result =
      with :ok <- check_docker(),
           {:ok, garden_dir} <- check_garden(opts, log),
           :ok <- check_images(opts, log),
           {:ok, cases} <- selected_cases(opts),
           :ok <- write_corpus(cases, paths, log),
           {:ok, document, output} <- with_fixtures(opts, garden_dir, paths, log) do
        File.write!(paths.log, output)

        case HttpGardenReport.parse(document) do
          {:ok, parsed_cases} ->
            case HttpGardenReport.validity_problems(document, Keyword.fetch!(opts, :refs)) do
              [] ->
                complete(opts, document, parsed_cases, base, reports_dir, suite, log)

              problems ->
                {:error,
                 "the run cannot be believed: #{Enum.join(problems, "; ")}. A reference with " <>
                   "no backend makes every case it is in read as OUR regression, so this run " <>
                   "is reported as an error rather than diffed. Re-run it."}
            end

          {:error, reason} ->
            {:error, reason}
        end
      end

    finish(result, base, paths, log)
  end

  defp complete(opts, document, parsed_cases, base, reports_dir, suite, log) do
    waived = waive(parsed_cases, suite, log)
    {case_results, extra_observations} = annotate(opts, waived, reports_dir, log)
    summary = HttpGardenReport.summary(case_results)

    {:ok,
     Map.merge(base, %{
       "status" => "completed",
       "error" => nil,
       "runner" =>
         "docker #{Keyword.fetch!(opts, :driver_image)} @ #{String.slice(@garden_sha, 0, 8)} " <>
           "refs=#{Enum.join(Keyword.fetch!(opts, :refs), ",")}",
       "target" => target(opts),
       "finished_at" => DateTime.to_iso8601(DateTime.utc_now()),
       "total" => summary.total,
       "passed" => summary.passed,
       "failed" => summary.failed,
       "skipped" => summary.skipped,
       "observations" =>
         document
         |> HttpGardenReport.observations(case_results)
         |> Map.merge(extra_observations),
       "cases" => Enum.map(case_results, &case_to_json/1)
     })}
  end

  defp target(opts) do
    case Keyword.fetch!(opts, :listener) do
      :reverse ->
        %{"host" => @docker_hostname, "port" => Keyword.fetch!(opts, :reverse_http_port)}

      :forward ->
        %{
          "host" => Keyword.fetch!(opts, :proxy_host),
          "port" => Keyword.fetch!(opts, :proxy_port),
          "via" =>
            "#{@docker_hostname}:#{Keyword.fetch!(opts, :relay_port)} relayed from " <>
              Keyword.fetch!(opts, :source_ip)
        }
    end
  end

  # The forward suite reads the newest reverse report and tags every case
  # that behaves differently at the two doors — the single most useful
  # output of having two suites, and the reason they share a corpus.
  # The waiver register (`ReactiveProxy.Conformance.Waivers`) is the single
  # source of truth for every suite, but this runner never consulted it — so a
  # garden waiver would have been a silent no-op, which is worse than not
  # supporting waivers at all. Applied BEFORE annotation, like H2specRunner:
  # the stored reverse baseline was itself written after waiving, so a case
  # still carrying its raw :fail when `annotate/4` compares would read as a
  # difference from a baseline that says "skip" — two phantom
  # `differs-from-reverse` entries on every forward run. Both doors waive the
  # same two cases (N1, N6) — see the Waivers moduledoc for why each clears
  # the bar and, for N1, what reopens it.
  defp waive(cases, suite, log) do
    waivers = Waivers.for_suite(suite)

    if waivers == %{} do
      cases
    else
      Enum.map(cases, fn c ->
        case Map.fetch(waivers, c.id) do
          {:ok, reason} when c.status != :skip ->
            log.("[#{suite}] #{c.id} waived: #{reason}")
            %{c | status: :skip, detail: reason}

          _ ->
            c
        end
      end)
    end
  end

  defp annotate(opts, cases, reports_dir, log) do
    case Keyword.fetch!(opts, :listener) do
      :reverse ->
        {cases, %{}}

      :forward ->
        case reverse_baseline(reports_dir) do
          {:ok, path, reverse} ->
            {annotated, info} = HttpGardenReport.annotate_with_reverse(cases, reverse, path)

            log.(
              "#{tag(opts)} compared against #{path}: #{length(info["differing"])} of " <>
                "#{info["compared"]} case(s) differ from the reverse listener"
            )

            {annotated, %{"reverse_baseline" => info}}

          :none ->
            log.(
              "#{tag(opts)} no completed http-garden-reverse report under #{reports_dir} — " <>
                "cases are not annotated against the reverse listener"
            )

            {cases, %{"reverse_baseline" => %{"missing" => true}}}
        end
    end
  end

  # The suite shipped as `http-garden` and was renamed the same day; the
  # full baselines under the old name are still the best reverse record
  # until a full run exists under the new one.
  @legacy_reverse_suite "http-garden"

  @doc """
  The best reverse baseline under `reports_dir`, as `{:ok, path, report}`,
  or `:none`: the newest COMPLETED `http-garden-reverse` report that ran
  the WHOLE corpus, else the newest completed subset run. A subset run
  compares only the cases it executed, so a full run from earlier in the
  day beats a three-case run from a minute ago. Newest by the timestamp in
  the file name, which is what the Observatory sorts on too.
  """
  @spec reverse_baseline(Path.t()) :: {:ok, Path.t(), map()} | :none
  def reverse_baseline(reports_dir) do
    regexes =
      Enum.map([suite_id(:reverse), @legacy_reverse_suite], &Conformance.report_file_regex/1)

    case File.ls(reports_dir) do
      {:ok, files} ->
        # Newest by the TIMESTAMP in the name, not by the name: the two
        # suite ids differ at a `_` vs `-` and would otherwise sort the
        # legacy name ahead of a newer report.
        completed =
          files
          |> Enum.filter(fn name -> Enum.any?(regexes, &Regex.match?(&1, name)) end)
          |> Enum.sort_by(&report_stamp/1, :desc)
          |> Enum.flat_map(fn name ->
            path = Path.join(reports_dir, name)

            with {:ok, contents} <- File.read(path),
                 {:ok, %{"status" => "completed", "cases" => [_ | _]} = report} <-
                   Jason.decode(contents) do
              [{path, report}]
            else
              _ -> []
            end
          end)

        case Enum.find(completed, &full_run?/1) || List.first(completed) do
          nil -> :none
          {path, report} -> {:ok, path, report}
        end

      {:error, _reason} ->
        :none
    end
  end

  defp report_stamp(name) do
    case Regex.run(~r/_(\d{8}_\d{6})\.json$/, name) do
      [_, stamp] -> stamp
      nil -> ""
    end
  end

  defp full_run?({_path, report}) do
    case Map.get(report, "selection") do
      %{"cases" => [], "exclude" => []} -> true
      nil -> true
      _subset -> false
    end
  end

  defp finish({:ok, report}, base, paths, log) do
    File.write!(paths.json, Jason.encode!(report, pretty: true))
    log.("[#{base["suite"]}] report written to #{paths.json}")
    {:ok, Map.put(report, "report_path", paths.json)}
  end

  defp finish({:error, reason}, base, paths, log) do
    message = to_message(reason)
    Logger.error("[Conformance.#{base["suite"]}] #{message}")

    report =
      Map.merge(base, %{
        "status" => "error",
        "error" => message,
        "finished_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "total" => 0,
        "passed" => 0,
        "failed" => 0,
        "skipped" => 0,
        "cases" => []
      })

    File.write!(paths.json, Jason.encode!(report, pretty: true))
    log.("[#{base["suite"]}] ERROR: #{message}")
    log.("[#{base["suite"]}] report written to #{paths.json}")
    {:error, message}
  end

  defp paths(suite, reports_dir, stamp) do
    work = Path.join(reports_dir, "#{suite}_#{stamp}")

    %{
      suite: suite,
      json: Path.join(reports_dir, "conformance_#{suite}_#{stamp}.json"),
      log: Path.join(reports_dir, "conformance_#{suite}_#{stamp}.log"),
      work: work,
      corpus: Path.join(work, "corpus.json"),
      results: Path.join(work, "results.json"),
      stamp: stamp
    }
  end

  @doc false
  def selection(opts) do
    %{
      "cases" => opts |> Keyword.get(:cases, []) |> Enum.sort(),
      "exclude" => opts |> Keyword.get(:exclude_cases, []) |> Enum.sort()
    }
  end

  defp selected_cases(opts) do
    cases =
      HttpGardenCorpus.select(
        HttpGardenCorpus.cases(),
        Keyword.get(opts, :cases, []),
        Keyword.get(opts, :exclude_cases, [])
      )

    case cases do
      [] ->
        {:error,
         "the selection matched no cases (groups: #{Enum.join(HttpGardenCorpus.groups(), ", ")})"}

      cases ->
        {:ok, cases}
    end
  end

  defp write_corpus(cases, paths, log) do
    File.write!(paths.corpus, Jason.encode!(HttpGardenCorpus.to_json(cases)))
    log.("[#{paths.suite}] #{length(cases)} case(s) written to #{paths.corpus}")
    :ok
  end

  # ── preflight ─────────────────────────────────────────────────────────

  defp check_docker do
    if System.find_executable("docker") do
      :ok
    else
      {:error,
       "the HTTP Garden runs only under docker — install docker, or run this suite on a target that has it"}
    end
  end

  defp check_garden(opts, log) do
    dir = Keyword.fetch!(opts, :garden_dir)

    cond do
      not File.dir?(dir) ->
        {:error, prepare_hint("no garden checkout at #{dir}")}

      not File.regular?(Path.join(dir, "docker-compose.yml")) ->
        {:error, prepare_hint("#{dir} is not an http-garden checkout")}

      true ->
        log.("#{tag(opts)} garden checkout #{dir} @ #{String.slice(@garden_sha, 0, 8)}")
        {:ok, Path.expand(dir)}
    end
  end

  defp check_images(opts, log) do
    required =
      [Keyword.fetch!(opts, :driver_image)] ++
        Enum.map(Keyword.fetch!(opts, :refs), &"#{@compose_project}-#{&1}")

    case Enum.reject(required, &image_present?/1) do
      [] ->
        log.("#{tag(opts)} images present: #{Enum.join(required, ", ")}")
        :ok

      missing ->
        {:error,
         prepare_hint(
           "missing docker image(s): #{Enum.join(missing, ", ")} — every garden image is " <>
             "compiled from source and takes tens of minutes, so it is never built inside a run"
         )}
    end
  end

  defp prepare_hint(problem) do
    "#{problem}. Run conformance/http_garden_prepare.sh first (clones #{@garden_repo} at " <>
      "#{String.slice(@garden_sha, 0, 8)} and builds the reference transducers)."
  end

  defp image_present?(image) do
    {_out, status} = System.cmd("docker", ["image", "inspect", image], stderr_to_stdout: true)
    status == 0
  end

  # ── fixtures and execution ────────────────────────────────────────────

  defp with_fixtures(opts, garden_dir, paths, log) do
    api =
      Fixtures.new(
        api_base_url: Keyword.fetch!(opts, :api_base_url),
        api_key: Keyword.fetch!(opts, :api_key),
        tenant_id: Keyword.fetch!(opts, :tenant_id),
        tag: suite(opts)
      )

    with_fixtures(Keyword.fetch!(opts, :listener), api, opts, garden_dir, paths, log)
  end

  # Forward: no site, no flag, no rule, no proxy user. The identity and
  # the echo route are PREREQUISITES the preflight verifies with a real
  # request; the only tenant write is the protocol list. Unwinds
  # innermost-first: compose → echo → relay → protocols.
  defp with_fixtures(:forward, api, opts, garden_dir, paths, log) do
    Fixtures.with_protocols(api, log, [:http1], [:http1], fn ->
      with_relay(opts, log, fn ->
        with_echo(opts, garden_dir, log, fn -> forward_run(api, opts, garden_dir, paths, log) end)
      end)
    end)
  end

  defp with_fixtures(:reverse, api, opts, garden_dir, paths, log) do
    # Unwinds innermost-first: compose → echo → site → protocols → the
    # reverse-proxy flag.
    #
    # The SITE is claimed before any container is touched, and that order is
    # load-bearing. Reverse-site hostnames are globally unique, so a second
    # concurrent run of this suite fails right there — whereas the echo
    # container has a fixed name that a starting run force-removes, which
    # would have torn the echo out from under a run already in flight.
    Fixtures.with_reverse_proxy_enabled(api, log, fn ->
      Fixtures.with_protocols(api, log, [:http1], [:http1], fn ->
        with_site(api, opts, garden_dir, paths, log)
      end)
    end)
  end

  defp forward_run(api, opts, garden_dir, paths, log) do
    with :ok <- forward_preflight(opts, log) do
      warn_enabled_rules(api, log)
      with_compose(opts, garden_dir, log, fn -> execute(opts, garden_dir, paths, log) end)
    end
  end

  defp with_site(api, opts, garden_dir, paths, log) do
    Fixtures.with_site(
      api,
      log,
      [HttpGardenCorpus.host()],
      site_attributes(Keyword.fetch!(opts, :echo_port)),
      fn _site_id ->
        # SiteCache refreshes synchronously with the write on the serving
        # node; a small settle margin for good measure.
        Process.sleep(300)

        with_echo(opts, garden_dir, log, fn ->
          with_compose(opts, garden_dir, log, fn -> execute(opts, garden_dir, paths, log) end)
        end)
      end
    )
  end

  # The site's upstream is the GARDEN's echo, never `OkUpstream`: the
  # measurement is "what bytes did the proxy emit", and only an echo that
  # answers with the raw received bytes can show that. Every reference
  # transducer forwards to an identical echo inside its own container.
  #
  # `host_header_policy: preserve` and `forward_headers: true` are the
  # product defaults, and defaults are what the suite should measure. The
  # X-Forwarded-* trio they add is absorbed by the probed quirks (and shows
  # up in `observations.quirks`, which is where it belongs).
  defp site_attributes(echo_port) do
    %{
      upstream_scheme: "http",
      upstream_host: "127.0.0.1",
      upstream_port: echo_port,
      host_header_policy: "preserve",
      forward_headers: true
    }
  end

  # Reverse publishes the echo on a host port and the container listens on
  # `echo_port`. Forward instead puts it on its own bridge at
  # `forward_echo_ip/0`, where it listens on 80 directly — see the constants'
  # comment for why the port cannot move and the address must.
  defp with_echo(opts, garden_dir, log, fun) do
    {host, port} = echo_endpoint(opts)
    image = Keyword.fetch!(opts, :driver_image)

    with {:ok, placement} <- echo_placement(opts, host, port) do
      _ = docker(["rm", "-f", @echo_container])

      args =
        ["run", "-d", "--name", @echo_container] ++
          placement ++
          [
            "-v",
            "#{ReactiveProxy.Conformance.docker_mount_path(Path.join(garden_dir, "tools"))}:/garden/tools:ro",
            image,
            "python3",
            "/garden/tools/echo_server.py",
            "0.0.0.0",
            to_string(echo_listen_port(opts, port))
          ]

      case docker(args) do
        {_out, 0} ->
          log.("#{tag(opts)} garden echo on #{host}:#{port} (container #{@echo_container})")

          try do
            if await_echo(host, port, 10_000) do
              fun.()
            else
              {:error, "the garden echo did not answer on #{host}:#{port} within 10s"}
            end
          after
            docker(["rm", "-f", @echo_container])
            log.("#{tag(opts)} echo container removed")
          end

        {out, _status} ->
          {:error, "could not start the garden echo container on #{host}:#{port}: #{brief(out)}"}
      end
    end
  end

  # The container's own listening port: the published port for reverse,
  # 80 for forward (nothing translates it there).
  defp echo_listen_port(opts, port) do
    case Keyword.fetch!(opts, :listener) do
      :reverse -> Keyword.fetch!(opts, :echo_port)
      :forward -> port
    end
  end

  # The address the forward echo takes on its own bridge. `HTTP_GARDEN_ECHO_IP`
  # overrides it for a host where the default subnet collides; anything that
  # is not a dotted-quad is ignored rather than fed to docker, which would
  # fail deep inside `docker network create` with a far less useful message.
  @spec forward_echo_ip() :: String.t()
  def forward_echo_ip do
    case System.get_env("HTTP_GARDEN_ECHO_IP") do
      nil -> @default_forward_echo_ip
      "" -> @default_forward_echo_ip
      ip -> if ipv4_literal?(ip), do: ip, else: @default_forward_echo_ip
    end
  end

  defp ipv4_literal?(ip) do
    match?({:ok, {_, _, _, _}}, ip |> to_charlist() |> :inet.parse_ipv4_address())
  end

  # Derived from the address rather than declared beside it: an override that
  # the bridge's subnet does not contain is not an override, it is a
  # `--ip is not in any subnet` failure at `docker run`.
  defp echo_network_subnet do
    [a, b, c, _d] = String.split(forward_echo_ip(), ".")
    "#{a}.#{b}.#{c}.0/24"
  end

  defp echo_placement(opts, host, port) do
    case Keyword.fetch!(opts, :listener) do
      :reverse ->
        {:ok, ["-p", "#{host}:#{port}:#{Keyword.fetch!(opts, :echo_port)}"]}

      :forward ->
        with :ok <- ensure_echo_network() do
          {:ok, ["--network", @echo_network, "--ip", host]}
        end
    end
  end

  # Created rather than assumed, and never removed: it costs one bridge and
  # it is what makes the suite independent of whatever owns the host's
  # port 80. Not the garden's compose network — that one does not exist
  # yet when the echo starts (compose comes up INSIDE `with_echo`), and
  # pre-creating it would collide with compose's own labels.
  defp ensure_echo_network do
    case docker([
           "network",
           "inspect",
           "--format",
           "{{range .IPAM.Config}}{{.Subnet}}{{end}}",
           @echo_network
         ]) do
      {out, 0} ->
        # The bridge outlives any single run, so an existing one may carry the
        # subnet of a PREVIOUS `HTTP_GARDEN_ECHO_IP`. Reusing it would fail at
        # `docker run` with `--ip is not in any subnet`; recreate instead.
        if String.trim(out) == echo_network_subnet() do
          :ok
        else
          _ = docker(["network", "rm", @echo_network])
          create_echo_network()
        end

      {_out, _status} ->
        create_echo_network()
    end
  end

  defp create_echo_network do
    case docker(["network", "create", "--subnet", echo_network_subnet(), @echo_network]) do
      {_out, 0} ->
        :ok

      {out, _status} ->
        {:error,
         "could not create the echo network #{@echo_network} (#{echo_network_subnet()}): " <>
           brief(out)}
    end
  end

  # ── forward: relay, preflight ─────────────────────────────────────────

  defp with_relay(opts, log, fun) do
    relay_port = Keyword.fetch!(opts, :relay_port)

    with {:ok, bind_ip} <- LoopbackRelay.parse_ip(Keyword.fetch!(opts, :relay_bind)),
         {:ok, source_ip} <- LoopbackRelay.parse_ip(Keyword.fetch!(opts, :source_ip)),
         {:ok, relay} <- start_relay(opts, bind_ip, source_ip) do
      log.(
        "#{tag(opts)} relay #{Keyword.fetch!(opts, :relay_bind)}:#{relay_port} → " <>
          "#{Keyword.fetch!(opts, :proxy_host)}:#{Keyword.fetch!(opts, :proxy_port)} " <>
          "from #{Keyword.fetch!(opts, :source_ip)}"
      )

      try do
        fun.()
      after
        LoopbackRelay.stop(relay)
        log.("#{tag(opts)} relay stopped")
      end
    end
  end

  defp start_relay(opts, bind_ip, source_ip) do
    case LoopbackRelay.start(
           listen_ip: bind_ip,
           listen_port: Keyword.fetch!(opts, :relay_port),
           connect_host: String.to_charlist(Keyword.fetch!(opts, :proxy_host)),
           connect_port: Keyword.fetch!(opts, :proxy_port),
           source_ip: source_ip
         ) do
      {:ok, relay} ->
        {:ok, relay}

      {:error, {:listen_failed, _ip, port, reason}} ->
        {:error,
         "could not listen for the driver on #{Keyword.fetch!(opts, :relay_bind)}:#{port} " <>
           "(#{inspect(reason)}) — set HTTP_GARDEN_RELAY_PORT to a free port"}

      {:error, reason} ->
        {:error, "could not start the relay: #{inspect(reason)}"}
    end
  end

  # One canary through the relay, before compose is touched. Every failure
  # mode below is a prerequisite the operator has to fix, and a 407 here
  # costs ONE AuthRateLimiter failure rather than fifty-three.
  defp forward_preflight(opts, log) do
    [canary] = HttpGardenCorpus.canary()
    relay_port = Keyword.fetch!(opts, :relay_port)

    case probe(relay_port, canary) do
      {:ok, ""} ->
        {:error,
         preflight_hint(opts, "the proxy answered nothing to the canary through the relay")}

      {:ok, response} ->
        case classify_preflight(response, canary) do
          :ok ->
            log.(
              "#{tag(opts)} preflight ok: #{Keyword.fetch!(opts, :source_ip)} is authenticated, " <>
                "`#{HttpGardenCorpus.host()}` reaches the echo at " <>
                "#{forward_echo_ip()}:#{@forward_echo_port}"
            )

            :ok

          {:error, problem} ->
            {:error, preflight_hint(opts, problem)}
        end

      {:error, reason} ->
        {:error,
         "preflight could not connect to the relay on 127.0.0.1:#{relay_port}: #{inspect(reason)}"}
    end
  end

  @doc false
  def classify_preflight(response, canary) do
    {status_line, body} =
      case :binary.split(response, "\r\n\r\n") do
        [head, body] -> {head |> String.split("\r\n") |> hd(), body}
        [head] -> {head |> String.split("\r\n") |> hd(), ""}
      end

    cond do
      String.starts_with?(status_line, "HTTP/1.1 200") and String.contains?(body, canary) ->
        :ok

      String.starts_with?(status_line, "HTTP/1.1 200") ->
        {:error,
         "something other than the garden echo answered 200 — a mock or test in the tenant " <>
           "intercepts `#{HttpGardenCorpus.host()}`; disable it for the run"}

      String.starts_with?(status_line, "HTTP/1.1 407") ->
        {:error,
         "407: the source address is not bound to a proxy user (run " <>
           "`mix run system_test/setup_tenants.exs`, and on macOS " <>
           "`sudo ifconfig lo0 alias <source ip> up`)"}

      String.starts_with?(status_line, "HTTP/1.1 429") ->
        {:error, "429: the source address is rate-limited after earlier auth failures — wait 60s"}

      String.starts_with?(status_line, "HTTP/") ->
        {:error,
         "#{status_line}: the proxy could not reach `#{HttpGardenCorpus.host()}:#{@forward_echo_port}` " <>
           "— check `#{forward_echo_ip()} #{HttpGardenCorpus.host()}` in the PROXY's /etc/hosts " <>
           "(a containerised proxy copies the host's file at creation — recreate it after " <>
           "an edit) and " <>
           "`#{HttpGardenCorpus.host()}` in the SSRF allowlist " <>
           "(config ssrf_connect_allowlist / SSRF_CONNECT_ALLOWLIST, then restart the proxy)"}

      true ->
        {:error, "unexpected answer to the canary: #{inspect(String.slice(response, 0, 120))}"}
    end
  end

  defp preflight_hint(opts, problem) do
    "forward preflight failed (#{Keyword.fetch!(opts, :source_ip)} → " <>
      "#{Keyword.fetch!(opts, :proxy_host)}:#{Keyword.fetch!(opts, :proxy_port)}): #{problem}"
  end

  # Reads until the proxy closes or goes quiet: the echo answers with a
  # Content-Length, but the proxy keeps the connection open.
  defp probe(relay_port, payload) do
    case :gen_tcp.connect({127, 0, 0, 1}, relay_port, [:binary, active: false], 3_000) do
      {:ok, socket} ->
        :ok = :gen_tcp.send(socket, payload)
        response = recv_until_quiet(socket, "", 1_500)
        :gen_tcp.close(socket)
        {:ok, response}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp recv_until_quiet(socket, acc, quiet_ms) do
    case :gen_tcp.recv(socket, 0, quiet_ms) do
      {:ok, data} -> recv_until_quiet(socket, acc <> data, quiet_ms)
      {:error, _closed_or_timeout} -> acc
    end
  end

  # A rule that matches a corpus request would make the forwarder rebuild
  # the head from its parsed view (see the moduledoc), so every red that
  # depends on verbatim forwarding would quietly turn green. A warning,
  # not a refusal: the operator may know the rules cannot match `a`.
  defp warn_enabled_rules(api, log) do
    path = "/tenants/#{api.tenant_id}/routing-rules?filter[enabled]=true&page[limit]=100"

    case Fixtures.json_api(api, :get, path) do
      {:ok, 200, %{"data" => rules}} when is_list(rules) and rules != [] ->
        names = Enum.map_join(rules, ", ", &get_in(&1, ["attributes", "name"]))

        log.(
          "[#{api.tag}] WARNING: #{length(rules)} enabled routing rule(s) in tenant " <>
            "#{api.tenant_id} (#{names}) — a rule that matches a corpus request " <>
            "re-serialises its head, which hides the lenient-parse findings"
        )

      {:ok, 200, _} ->
        :ok

      {:ok, status, body} ->
        Logger.warning(
          "[Conformance.#{api.tag}] could not list routing rules (#{status}): " <>
            Fixtures.brief(body)
        )

      {:error, message} ->
        Logger.warning("[Conformance.#{api.tag}] could not list routing rules: #{message}")
    end
  end

  # Bring the reference transducers up, and take down only what we started
  # — a developer with containers already running keeps them.
  defp with_compose(opts, garden_dir, log, fun) do
    refs = Keyword.fetch!(opts, :refs)
    already = running_services(garden_dir)
    to_start = refs -- already

    if already != [], do: log.("#{tag(opts)} already running: #{Enum.join(already, ", ")}")

    case to_start do
      [] ->
        fun.()

      services ->
        log.("#{tag(opts)} starting #{Enum.join(services, ", ")}")

        with :ok <- check_reference_images(services) do
          start_compose(opts, garden_dir, services, log, fun)
        end
    end
  end

  # `--project-directory` names a HOST path (see `compose/2`), and the docker
  # CLI — which runs in THIS filesystem, not the daemon's — also resolves any
  # `build:` context against it. So a service whose image is missing does not
  # merely rebuild slowly: the CLI reports "no such file or directory" for a
  # path that plainly exists on the host, which is about as misleading as an
  # error gets. Refuse first, and name the step that builds them. `--no-build`
  # on the `up` then keeps a stale-image rebuild from taking the same route.
  defp check_reference_images(services) do
    missing =
      Enum.reject(services, fn ref ->
        match?({_out, 0}, docker(["image", "inspect", "#{@compose_project}-#{ref}"]))
      end)

    if missing == [] do
      :ok
    else
      {:error,
       "reference transducer image(s) missing: " <>
         Enum.map_join(missing, ", ", &"#{@compose_project}-#{&1}") <>
         " — run `./conformance/http_garden_prepare.sh` (it builds each reference from " <>
         "source and takes tens of minutes), or drop the reference from CONFORMANCE_GARDEN_REFS"}
    end
  end

  defp start_compose(opts, garden_dir, services, log, fun) do
    case compose(garden_dir, ["up", "-d", "--no-build"] ++ services) do
      {_out, 0} ->
        # The transducers fork an echo and exec their proxy; give both
        # a moment before the first payload.
        Process.sleep(1_500)

        try do
          fun.()
        after
          log.("#{tag(opts)} stopping #{Enum.join(services, ", ")}")
          compose(garden_dir, ["stop"] ++ services)
          compose(garden_dir, ["rm", "-f"] ++ services)
        end

      {out, _status} ->
        {:error, "docker compose up failed for #{Enum.join(services, ", ")}: #{brief(out)}"}
    end
  end

  defp running_services(garden_dir) do
    case compose(garden_dir, ["ps", "--services", "--status", "running"]) do
      {out, 0} -> String.split(out, "\n", trim: true)
      _ -> []
    end
  end

  # The two paths here are read by DIFFERENT machines and must not be the
  # same string when the suite runs inside a container.
  #
  #   `-f`                  read by the docker CLI, in THIS filesystem
  #   `--project-directory` the base every relative bind in that file is
  #                         resolved against, and those resolved paths are
  #                         sent to the daemon — so they must name the HOST
  #
  # Passing the container path for both is what invalidated the 2026-08-25
  # scheduled run (CONFORMANCE_FINDINGS.md F29): every reference transducer
  # forks its echo from the compose bind `./tools:/tools`, the daemon
  # resolved that against a host `/app/...` that does not exist, docker
  # created it empty and mounted it, `/tools/echo_server.py` was gone, and
  # all three references proxied to a dead backend for the whole run while
  # answering 502/503 to every payload.
  defp compose(garden_dir, args) do
    docker(
      ["compose", "--project-name", @compose_project] ++
        ["--project-directory", Conformance.docker_mount_path(garden_dir)] ++
        ["-f", Path.join(garden_dir, "docker-compose.yml")] ++ args
    )
  end

  defp execute(opts, garden_dir, paths, log) do
    with :ok <- write_external_services(opts, garden_dir, log) do
      _ = docker(["rm", "-f", @driver_container])
      args = docker_run_args(opts, garden_dir, paths)
      log.("#{tag(opts)} driver: docker #{Enum.join(args, " ")}")

      run = %{
        suite: suite(opts),
        container: @driver_container,
        timeout_ms: Keyword.fetch!(opts, :timeout_ms)
      }

      case run_docker(args, run, log) do
        {output, 0} ->
          read_results(paths, output)

        {output, :timeout} ->
          # Partial results are still results: the driver rewrites its
          # output file after every case precisely so a killed run keeps
          # what it finished.
          case read_results(paths, output) do
            {:ok, document, out} ->
              log.(
                "#{tag(opts)} timed out — reporting the #{length(document["cases"])} case(s) that completed"
              )

              {:ok, document, out}

            {:error, _} ->
              {:error,
               "the driver timed out after #{div(Keyword.fetch!(opts, :timeout_ms), 60_000)} min " <>
                 "with no usable results"}
          end

        {output, status} ->
          {:error, "the garden driver exited #{status}: #{brief(output)}"}
      end
    end
  end

  # The proxy joins the garden as an EXTERNAL transducer. `x-props.address`
  # overrides targets.py's container-IP lookup, and nothing in tools/
  # touches `.container` for such a service, so it is a first-class
  # participant rather than a degraded one.
  #
  # `timeout` is the garden's per-recv silence window (its transducer
  # default is 0.5s); ours is a real network hop through the docker VM in
  # both directions, so it gets more.
  #
  # ASCII ONLY. `targets.py` opens this file with `encoding="latin1"`, so a
  # UTF-8 multi-byte character (an em dash in a comment, say) decodes to
  # bytes like 0x80, and PyYAML refuses the document with "special
  # characters are not allowed" before the run starts. Measured, 2026-08-22.
  @doc false
  def external_services_yaml(opts) do
    """
    # Written by ReactiveProxy.Conformance.HttpGardenRunner - do not edit.
    # Registers the RUNNING proxy as a garden transducer (#{suite(opts)}).
    #{@our_name}:
      x-props:
        role: transducer
        address: #{@docker_hostname}
        port: #{our_port(opts)}
        timeout: 1.0
    """
  end

  defp write_external_services(opts, garden_dir, log) do
    path = Path.join(garden_dir, "external-services.yml")

    case File.write(path, external_services_yaml(opts)) do
      :ok ->
        log.("#{tag(opts)} registered #{@our_name} at #{@docker_hostname}:#{our_port(opts)}")

        :ok

      {:error, reason} ->
        {:error, "could not write #{path}: #{:file.format_error(reason)}"}
    end
  end

  @doc false
  def docker_run_args(opts, garden_dir, paths) do
    host_gateway =
      case :os.type() do
        {:unix, :linux} -> ["--add-host=#{@docker_hostname}:host-gateway"]
        _ -> []
      end

    quirks = if Keyword.get(opts, :skip_quirks, false), do: ["--skip-quirks"], else: []

    [
      "run",
      "--rm",
      "--name",
      @driver_container,
      "--network",
      @network,
      # Without this label `targets.py`'s `_make_container_dict` KeyErrors
      # on the driver's OWN container — it reads the compose-service label
      # off every container on the network.
      "--label",
      "com.docker.compose.service=#{@driver_container}",
      "-e",
      "PYTHONUNBUFFERED=1",
      "-v",
      "/var/run/docker.sock:/var/run/docker.sock",
      "-v",
      "#{ReactiveProxy.Conformance.docker_mount_path(garden_dir)}:/garden",
      "-v",
      "#{ReactiveProxy.Conformance.docker_mount_path(paths.work)}:/work"
    ] ++
      host_gateway ++
      [
        Keyword.fetch!(opts, :driver_image),
        "python3",
        "/driver.py",
        "--corpus",
        "/work/corpus.json",
        "--out",
        "/work/results.json",
        "--us",
        @our_name,
        "--refs",
        Enum.join(Keyword.fetch!(opts, :refs), ","),
        "--garden-sha",
        @garden_sha
      ] ++ quirks
  end

  defp read_results(paths, output) do
    case File.read(paths.results) do
      {:ok, contents} ->
        case Jason.decode(contents) do
          {:ok, %{"cases" => [_ | _]} = document} ->
            {:ok, document, output}

          {:ok, %{"cases" => []}} ->
            {:error, "the driver produced no cases — its output was: #{brief(output)}"}

          {:ok, _other} ->
            {:error, "the driver's results file has no cases list"}

          {:error, error} ->
            {:error, "the driver's results are not valid JSON: #{Exception.message(error)}"}
        end

      {:error, reason} ->
        {:error,
         "the driver wrote no results file (#{:file.format_error(reason)}); its output was: " <>
           brief(output)}
    end
  end

  # ── docker plumbing ───────────────────────────────────────────────────

  defp docker(args), do: System.cmd("docker", args, stderr_to_stdout: true)

  # Wait for the ECHO, not the port. Docker's userland forwarder accepts
  # on the published port about a second before the container process
  # listens (measured 2026-08-22: the proxy's first dial in that window is
  # reset and comes back as a 502), so "the port accepts" proves nothing.
  # A canary answered with a 200 does.
  defp await_echo(host, port, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    [canary] = HttpGardenCorpus.canary()
    do_await_echo(host, port, canary, deadline)
  end

  defp do_await_echo(host, port, canary, deadline) do
    answered? =
      case :gen_tcp.connect(to_charlist(host), port, [:binary, active: false], 500) do
        {:ok, socket} ->
          response =
            case :gen_tcp.send(socket, canary) do
              :ok -> recv_until_quiet(socket, "", 500)
              {:error, _} -> ""
            end

          :gen_tcp.close(socket)
          String.starts_with?(response, "HTTP/1.1 200")

        {:error, _} ->
          false
      end

    cond do
      answered? ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(200)
        do_await_echo(host, port, canary, deadline)
    end
  end

  # Streamed rather than `System.cmd/3` so an operator watching a run sees
  # a line per case, and named so a timeout can actually kill the work.
  defp run_docker(args, run, log) do
    docker = System.find_executable("docker")

    port =
      Port.open({:spawn_executable, docker}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :hide,
        args: args
      ])

    deadline = System.monotonic_time(:millisecond) + run.timeout_ms
    stream_docker(port, Map.put(run, :deadline, deadline), log, [], "")
  end

  defp stream_docker(port, run, log, acc, buffer) do
    remaining = max(run.deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        {lines, rest} = split_lines(buffer <> data)
        Enum.each(lines, log)
        stream_docker(port, run, log, [data | acc], rest)

      {^port, {:exit_status, status}} ->
        if buffer != "", do: log.(buffer)
        {collected(acc), status}
    after
      remaining ->
        log.(
          "[#{run.suite}] timed out after #{div(run.timeout_ms, 60_000)} min — killing the driver"
        )

        System.cmd("docker", ["kill", run.container], stderr_to_stdout: true)
        close_port(port)
        {collected(acc), :timeout}
    end
  end

  defp collected(acc), do: acc |> Enum.reverse() |> Enum.join()

  @doc false
  def split_lines(data) do
    parts = String.split(data, "\n")
    {complete, [rest]} = Enum.split(parts, -1)
    {complete, rest}
  end

  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp case_to_json(c) do
    %{
      "id" => c.id,
      "section" => c.section,
      "title" => c.title,
      "status" => Atom.to_string(c.status),
      "detail" => c.detail,
      "duration_ms" => c.duration_ms,
      "tags" => c.tags
    }
  end

  defp brief(output) when is_binary(output), do: String.slice(output, 0, 400)
  defp brief(output), do: output |> inspect() |> String.slice(0, 400)

  defp to_message(reason) when is_binary(reason), do: reason
  defp to_message(reason), do: inspect(reason)
end
