defmodule ReactiveProxy.Conformance.HttpGardenRunner do
  @moduledoc """
  Runs the HTTP Garden (https://github.com/narfindustries/http-garden)
  against a LIVE proxy's PLAIN reverse listener and produces the report
  described in `ReactiveProxy.Conformance`.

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

  ## Prerequisites are a separate step

  Every garden image compiles its target from source under
  clang + ASan at `-O0`; a first build is tens of minutes. That must never
  happen inside a timed run, so `conformance/http_garden_prepare.sh` clones
  the pinned SHA and builds the images, and this runner refuses with a
  pointer to it when anything is missing. The registry declares
  `requires: [:docker]`.

  Runs in the RUNNER's BEAM (`mix run --no-start`), not the proxy's.
  """

  alias ReactiveProxy.Conformance.Fixtures
  alias ReactiveProxy.Conformance.HttpGardenCorpus
  alias ReactiveProxy.Conformance.HttpGardenReport

  require Logger

  @suite "http-garden-reverse"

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

  @type opts :: [
          api_base_url: String.t(),
          api_key: String.t(),
          tenant_id: String.t(),
          reverse_http_port: pos_integer(),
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

  @doc "Suite id, as registered in `ReactiveProxy.Conformance`."
  def suite_id, do: @suite

  @doc "The garden commit this suite is pinned to."
  def garden_sha, do: @garden_sha

  @doc "Upstream repository, for the prepare script and error messages."
  def garden_repo, do: @garden_repo

  @doc "Default reference transducers."
  def default_refs, do: @default_refs

  @doc """
  Builds `run/1` options from the runner environment. `{:error, message}`
  when a required variable is missing, so the suite script can exit 2 with
  something an operator can act on.
  """
  @spec opts_from_env(keyword()) :: {:ok, opts()} | {:error, String.t()}
  def opts_from_env(extra \\ []) do
    with {:ok, api_key} <- env_api_key(),
         {:ok, tenant_id} <- env_tenant_id() do
      {:ok,
       Keyword.merge(
         [
           api_base_url: env_api_base_url(),
           api_key: api_key,
           tenant_id: tenant_id,
           reverse_http_port: env_integer("CONFORMANCE_REVERSE_HTTP_PORT", 8080),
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
    started_at = DateTime.utc_now()
    reports_dir = Keyword.fetch!(opts, :reports_dir)
    stamp = Calendar.strftime(started_at, "%Y%m%d_%H%M%S")
    File.mkdir_p!(reports_dir)
    paths = paths(reports_dir, stamp)
    File.mkdir_p!(paths.work)

    base = %{
      "schema" => 1,
      "suite" => @suite,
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
          {:ok, case_results} ->
            summary = HttpGardenReport.summary(case_results)

            {:ok,
             Map.merge(base, %{
               "status" => "completed",
               "error" => nil,
               "runner" =>
                 "docker #{Keyword.fetch!(opts, :driver_image)} @ #{String.slice(@garden_sha, 0, 8)} " <>
                   "refs=#{Enum.join(Keyword.fetch!(opts, :refs), ",")}",
               "target" => %{
                 "host" => @docker_hostname,
                 "port" => Keyword.fetch!(opts, :reverse_http_port)
               },
               "finished_at" => DateTime.to_iso8601(DateTime.utc_now()),
               "total" => summary.total,
               "passed" => summary.passed,
               "failed" => summary.failed,
               "skipped" => summary.skipped,
               "observations" => HttpGardenReport.observations(document, case_results),
               "cases" => Enum.map(case_results, &case_to_json/1)
             })}

          {:error, reason} ->
            {:error, reason}
        end
      end

    finish(result, base, paths, log)
  end

  defp finish({:ok, report}, _base, paths, log) do
    File.write!(paths.json, Jason.encode!(report, pretty: true))
    log.("[#{@suite}] report written to #{paths.json}")
    {:ok, Map.put(report, "report_path", paths.json)}
  end

  defp finish({:error, reason}, base, paths, log) do
    message = to_message(reason)
    Logger.error("[Conformance.#{@suite}] #{message}")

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
    log.("[#{@suite}] ERROR: #{message}")
    log.("[#{@suite}] report written to #{paths.json}")
    {:error, message}
  end

  defp paths(reports_dir, stamp) do
    work = Path.join(reports_dir, "#{@suite}_#{stamp}")

    %{
      json: Path.join(reports_dir, "conformance_#{@suite}_#{stamp}.json"),
      log: Path.join(reports_dir, "conformance_#{@suite}_#{stamp}.log"),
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
    log.("[#{@suite}] #{length(cases)} case(s) written to #{paths.corpus}")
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
        log.("[#{@suite}] garden checkout #{dir} @ #{String.slice(@garden_sha, 0, 8)}")
        {:ok, Path.expand(dir)}
    end
  end

  defp check_images(opts, log) do
    required =
      [Keyword.fetch!(opts, :driver_image)] ++
        Enum.map(Keyword.fetch!(opts, :refs), &"#{@compose_project}-#{&1}")

    case Enum.reject(required, &image_present?/1) do
      [] ->
        log.("[#{@suite}] images present: #{Enum.join(required, ", ")}")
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
        tag: @suite
      )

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

  defp with_echo(opts, garden_dir, log, fun) do
    port = Keyword.fetch!(opts, :echo_port)
    image = Keyword.fetch!(opts, :driver_image)
    _ = docker(["rm", "-f", @echo_container])

    args =
      [
        "run",
        "-d",
        "--name",
        @echo_container,
        "-p",
        "127.0.0.1:#{port}:#{port}",
        "-v",
        "#{Path.join(garden_dir, "tools")}:/garden/tools:ro",
        image,
        "python3",
        "/garden/tools/echo_server.py",
        "0.0.0.0",
        to_string(port)
      ]

    case docker(args) do
      {_out, 0} ->
        log.("[#{@suite}] garden echo on 127.0.0.1:#{port} (container #{@echo_container})")

        try do
          if await_port(port, 10_000) do
            fun.()
          else
            {:error, "the garden echo did not accept connections on 127.0.0.1:#{port}"}
          end
        after
          docker(["rm", "-f", @echo_container])
          log.("[#{@suite}] echo container removed")
        end

      {out, _status} ->
        {:error, "could not start the garden echo container: #{brief(out)}"}
    end
  end

  # Bring the reference transducers up, and take down only what we started
  # — a developer with containers already running keeps them.
  defp with_compose(opts, garden_dir, log, fun) do
    refs = Keyword.fetch!(opts, :refs)
    already = running_services(garden_dir)
    to_start = refs -- already

    if already != [], do: log.("[#{@suite}] already running: #{Enum.join(already, ", ")}")

    case to_start do
      [] ->
        fun.()

      services ->
        log.("[#{@suite}] starting #{Enum.join(services, ", ")}")

        case compose(garden_dir, ["up", "-d"] ++ services) do
          {_out, 0} ->
            # The transducers fork an echo and exec their proxy; give both
            # a moment before the first payload.
            Process.sleep(1_500)

            try do
              fun.()
            after
              log.("[#{@suite}] stopping #{Enum.join(services, ", ")}")
              compose(garden_dir, ["stop"] ++ services)
              compose(garden_dir, ["rm", "-f"] ++ services)
            end

          {out, _status} ->
            {:error, "docker compose up failed for #{Enum.join(services, ", ")}: #{brief(out)}"}
        end
    end
  end

  defp running_services(garden_dir) do
    case compose(garden_dir, ["ps", "--services", "--status", "running"]) do
      {out, 0} -> String.split(out, "\n", trim: true)
      _ -> []
    end
  end

  defp compose(garden_dir, args) do
    docker(
      ["compose", "--project-name", @compose_project, "--project-directory", garden_dir] ++
        ["-f", Path.join(garden_dir, "docker-compose.yml")] ++ args
    )
  end

  defp execute(opts, garden_dir, paths, log) do
    with :ok <- write_external_services(opts, garden_dir, log) do
      _ = docker(["rm", "-f", @driver_container])
      args = docker_run_args(opts, garden_dir, paths)
      log.("[#{@suite}] driver: docker #{Enum.join(args, " ")}")

      case run_docker(args, @driver_container, Keyword.fetch!(opts, :timeout_ms), log) do
        {output, 0} ->
          read_results(paths, output)

        {output, :timeout} ->
          # Partial results are still results: the driver rewrites its
          # output file after every case precisely so a killed run keeps
          # what it finished.
          case read_results(paths, output) do
            {:ok, document, out} ->
              log.(
                "[#{@suite}] timed out — reporting the #{length(document["cases"])} case(s) that completed"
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
    # Registers the RUNNING proxy as a garden transducer.
    #{@our_name}:
      x-props:
        role: transducer
        address: #{@docker_hostname}
        port: #{Keyword.fetch!(opts, :reverse_http_port)}
        timeout: 1.0
    """
  end

  defp write_external_services(opts, garden_dir, log) do
    path = Path.join(garden_dir, "external-services.yml")

    case File.write(path, external_services_yaml(opts)) do
      :ok ->
        log.(
          "[#{@suite}] registered #{@our_name} at #{@docker_hostname}:#{Keyword.fetch!(opts, :reverse_http_port)}"
        )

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
      "#{garden_dir}:/garden",
      "-v",
      "#{Path.expand(paths.work)}:/work"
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

  defp await_port(port, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_port(port, deadline)
  end

  defp do_await_port(port, deadline) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 500) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, _} ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(200)
          do_await_port(port, deadline)
        else
          false
        end
    end
  end

  # Streamed rather than `System.cmd/3` so an operator watching a run sees
  # a line per case, and named so a timeout can actually kill the work.
  defp run_docker(args, container, timeout_ms, log) do
    docker = System.find_executable("docker")

    port =
      Port.open({:spawn_executable, docker}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :hide,
        args: args
      ])

    deadline = System.monotonic_time(:millisecond) + timeout_ms

    stream_docker(
      port,
      %{container: container, deadline: deadline, timeout_ms: timeout_ms},
      log,
      [],
      ""
    )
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
          "[#{@suite}] timed out after #{div(run.timeout_ms, 60_000)} min — killing the driver"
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
      "duration_ms" => c.duration_ms
    }
  end

  defp brief(output) when is_binary(output), do: String.slice(output, 0, 400)
  defp brief(output), do: output |> inspect() |> String.slice(0, 400)

  defp to_message(reason) when is_binary(reason), do: reason
  defp to_message(reason), do: inspect(reason)
end
