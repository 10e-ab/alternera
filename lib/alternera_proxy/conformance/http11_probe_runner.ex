defmodule AlterneraProxy.Conformance.Http11ProbeRunner do
  @moduledoc """
  Runs [Http11Probe](https://github.com/MDA2AV/Http11Probe) against a LIVE
  proxy and produces the report described in `AlterneraProxy.Conformance`.

  The probe asserts what RFC 9110/9112 **require** — 213 tests over
  compliance, request smuggling, malformed input, normalization, cookies,
  capabilities and WebSocket upgrades — and publishes the same corpus's
  results for 40+ reference servers, so a run comes with an external
  yardstick rather than only our own numbers.

  It is the normative half of HTTP/1.1. The HTTP Garden suites are the
  differential half: their verdict is "are we the odd one out among four
  proxies", which is green whenever all four are wrong together. Every
  finding those suites produced was found because a REFERENCE differed,
  never because a spec was consulted.

  Two listeners, two suites, one runner:

      listener: :reverse   probe ──► reverse plain listener :8080 ──► ProbeUpstream
      listener: :forward   probe ──► relay ──► proxy port :8888 ──────► ProbeUpstream

  ## The origin is a fixture, and a strict one is a bug

  `AlterneraProxy.Conformance.ProbeUpstream` answers the probe's four-route
  contract and never refuses anything. Measured 2026-08-23 with a strict
  origin instead: eleven cases scored as OUR pass because the ORIGIN
  answered `400` to bytes the proxy had forwarded. See that module and
  `Http11ProbeReport.validity_problems/1`.

  ## Why the forward door is a different topology, not a port swap

  `TestContext.HostHeader` is the address the probe connected to, and a
  forward proxy **dials `Host`**. Point the probe at a relay and the proxy
  dials the relay: a loop, by construction, that `SelfLoopGuard`
  does not catch because the port is not ours. A pipeline cannot fix
  it either — a transforming rule makes the forwarder rebuild the header
  block from its parsed view, which erases the very leniency the suite
  measures.

  The way out is **split-horizon naming**: one name, one port, two
  addresses.

      probe (container) ─► NAME:P ─(--add-host NAME:<gateway>)─► host:P   LoopbackRelay
                                                                    └─► 127.0.0.1:8888 from 127.0.0.3
      proxy: Host: NAME:P ─► /etc/hosts 127.0.0.5 NAME ──────────► 127.0.0.5:P  ProbeUpstream

  where NAME is `http11probe` by default — see `target_name/1` and
  `HTTP11PROBE_TARGET_NAME`.

  So the forward suite needs, as PREREQUISITES the preflight verifies with
  real requests: `127.0.0.5 http11probe` in the proxy host's
  `/etc/hosts`, that name on the SSRF allowlist, and the loopback aliases
  `127.0.0.3` (the relay's IP-authed source) and `127.0.0.5`.

  The reverse suite needs none of them: the reverse listener MATCHES the
  `Host` against a site instead of resolving it.

  ## `--add-host <name>:<gateway>`, not `<name>:host-gateway`

  Measured on Docker Desktop 29.6: `host-gateway` resolves to an IPv6
  gateway address while `host.docker.internal` resolves to IPv4, so the
  literal alias would send the probe somewhere the relay is not listening.
  The gateway is therefore resolved from inside a container first, the
  same way `TestsslRunner` does it.

  This module runs in the RUNNER's BEAM (`mix run --no-start`, see
  `conformance/suites/http11probe-*.exs`), not in the proxy's.
  """

  alias AlterneraProxy.Conformance
  alias AlterneraProxy.Conformance.Fixtures
  alias AlterneraProxy.Conformance.Http11ProbeReport
  alias AlterneraProxy.Conformance.LoopbackRelay
  alias AlterneraProxy.Conformance.ProbeUpstream
  alias AlterneraProxy.Conformance.Waivers
  alias AlterneraProxy.SsrfAllowlist

  require Logger

  # Pinned: the corpus AND every verdict live in the checkout, so a bump
  # moves the baseline with no code change here. Keep in step with
  # conformance/http11probe_prepare.sh.
  @probe_sha "d4bc93f2843ac77fcaae71f25069ce1534952e1a"
  @probe_repo "https://github.com/MDA2AV/Http11Probe"

  @default_image "http11probe"
  @docker_hostname "host.docker.internal"

  # The name the probe connects to, the reverse site's hostname, and the
  # name the proxy resolves on the forward path. One name, because
  # `Host` carries it to all three.
  #
  # The tool's own name, so the `/etc/hosts` line says what it is for a
  # year later, next to whatever else lives there.
  #
  # Deliberately no suffix. `.local` is reserved for multicast DNS
  # (RFC 6762) and `.test` for testing (RFC 6761); both are somebody
  # else's namespace with resolver behaviour attached, and a bare label
  # is answered from `/etc/hosts` with no special casing anywhere. The
  # HTTP Garden's `a` is a bare label for the same reason.
  #
  # Free to change, unlike the garden's `Host: a`: every probe payload
  # that embeds the host inside a smuggled request computes its
  # `Content-Length` at run time (`Encoding.ASCII.GetByteCount`), so no
  # case depends on how long this is. The garden authors those lengths as
  # literal bytes and cannot be renamed the same way.
  @target_name "http11probe"

  # `--add-host probe:<gateway>` needs an address, and the reverse site is
  # claimed under `probe` — see the moduledoc.
  @default_probe_port 18_080

  # The forward relay's source address: bound to the System Test tenant's
  # IP-authed proxy user by `system_test/setup_tenants.exs`.
  @default_source_ip "127.0.0.3"

  # Where the forward origin binds, so the proxy's dial for `probe` lands
  # on it rather than on the relay.
  @default_origin_ip "127.0.0.5"

  # A full run is 213 sequential tests in ~90 s. Fifteen minutes is room
  # for a loaded box and several stalled cases, and well under the
  # Observatory worker's 70-minute timeout.
  @default_timeout_ms 15 * 60 * 1_000

  # The probe's own per-test connect/read timeout. Its default.
  @default_case_timeout_s 5

  # Purpose-built by the tool: "Valid GET request — confirms server is
  # reachable".
  @canary_case "COMP-BASELINE"

  @categories ~w(Capabilities Compliance Cookies Injection MalformedInput
                 Normalization ResourceLimits Smuggling WebSockets)

  @suites %{reverse: "http11probe-reverse", forward: "http11probe-forward"}
  @listeners Map.keys(@suites)

  @type listener :: :reverse | :forward

  @type opts :: [
          listener: listener(),
          api_base_url: String.t(),
          api_key: String.t(),
          tenant_id: String.t(),
          reverse_http_port: pos_integer(),
          proxy_host: String.t(),
          proxy_port: pos_integer(),
          probe_port: pos_integer(),
          target_name: String.t(),
          relay_bind: String.t(),
          source_ip: String.t(),
          origin_ip: String.t(),
          reports_dir: Path.t(),
          image: String.t(),
          grid_file: Path.t(),
          cases: [String.t()],
          exclude_cases: [String.t()],
          retry_errors: boolean(),
          case_timeout_s: pos_integer(),
          timeout_ms: pos_integer(),
          log: (String.t() -> any())
        ]

  @doc "Suite id for a listener, as registered in `AlterneraProxy.Conformance`."
  @spec suite_id(listener()) :: String.t()
  def suite_id(listener \\ :reverse), do: Map.fetch!(@suites, listener)

  @doc "The listeners this runner knows."
  def listeners, do: @listeners

  @doc "The Http11Probe commit this suite is pinned to."
  def probe_sha, do: @probe_sha

  @doc "Upstream repository, for the prepare script and error messages."
  def probe_repo, do: @probe_repo

  @doc "The image tag the prepare script builds."
  def image_tag, do: String.slice(@probe_sha, 0, 8)

  @doc """
  The name the probe, the site and the proxy all know the target by.

  Configurable because it has to be a name the OPERATOR controls at both
  ends: a reverse-site hostname is globally unique across tenants, and on
  the forward path the name needs an `/etc/hosts` entry and a place on
  the SSRF allowlist.
  """
  def target_name(opts \\ []), do: Keyword.get(opts, :target_name) || @target_name

  @doc "The port the probe connects to, for `opts`' listener."
  @spec probe_target_port(opts()) :: pos_integer()
  def probe_target_port(opts) do
    case Keyword.fetch!(opts, :listener) do
      :reverse -> Keyword.fetch!(opts, :reverse_http_port)
      :forward -> Keyword.fetch!(opts, :probe_port)
    end
  end

  defp suite(opts), do: suite_id(Keyword.fetch!(opts, :listener))
  defp tag(opts), do: "[#{suite(opts)}]"

  @doc """
  Builds `run/1` options from the runner environment for a listener
  (`:reverse` when only extra options are given).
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
           probe_port: env_integer("HTTP11PROBE_PORT", @default_probe_port),
           target_name: env("HTTP11PROBE_TARGET_NAME", @target_name),
           relay_bind: env("HTTP11PROBE_RELAY_BIND", ""),
           source_ip: env("HTTP11PROBE_SOURCE_IP", @default_source_ip),
           origin_ip: env("HTTP11PROBE_ORIGIN_IP", @default_origin_ip),
           reports_dir: env("CONFORMANCE_REPORTS_DIR", "conformance/reports"),
           image: env("HTTP11PROBE_IMAGE", "#{@default_image}:#{image_tag()}"),
           grid_file: env("HTTP11PROBE_GRID", default_grid_file()),
           cases: env_patterns("CONFORMANCE_CASES"),
           exclude_cases: env_patterns("CONFORMANCE_EXCLUDE_CASES"),
           retry_errors: env("HTTP11PROBE_RETRY", "1") not in ~w(0 false no),
           case_timeout_s: env_integer("HTTP11PROBE_CASE_TIMEOUT_S", @default_case_timeout_s),
           timeout_ms: env_integer("HTTP11PROBE_TIMEOUT_MS", @default_timeout_ms)
         ],
         extra
       )}
    end
  end

  @doc "Where the prepare script leaves the distilled comparison grid."
  def default_grid_file, do: Path.join(["conformance", "vendor", "http11probe-grid.json"])

  defp env(name, default) do
    case System.get_env(name) do
      value when is_binary(value) and value != "" -> value
      _ -> default
    end
  end

  defp env_integer(name, default) do
    case Integer.parse(env(name, "")) do
      {value, ""} when value > 0 -> value
      _ -> default
    end
  end

  defp env_patterns(name), do: name |> env("") |> String.split([" ", ","], trim: true)

  defp env_api_base_url do
    env(
      "API_BASE_URL",
      "http://#{env("PHOENIX_HOST", "127.0.0.1")}:#{env("PHOENIX_PORT", "4000")}"
    )
  end

  defp env_api_key do
    case env("TEST_API_KEY", nil) do
      key when is_binary(key) ->
        {:ok, key}

      nil ->
        case File.read(".system_test_api_key") do
          {:ok, content} -> {:ok, String.trim(content)}
          {:error, _} -> {:error, "TEST_API_KEY not set and .system_test_api_key not found"}
        end
    end
  end

  defp env_tenant_id do
    case env("TEST_TENANT_ID", nil) do
      id when is_binary(id) -> {:ok, id}
      nil -> {:error, "TEST_TENANT_ID not set (the tenant the fixtures are created in)"}
    end
  end

  # ── run ───────────────────────────────────────────────────────────────

  @doc """
  Runs the suite. `{:ok, report}` when the probe executed (regardless of
  how many cases failed), `{:error, reason}` when it could not run or the
  run could not be believed. The JSON report is written either way; on
  error it carries `"status" => "error"` so the Observatory marks the run
  `:error`, not `:failed`.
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

    opts = Keyword.put(opts, :paths, paths)

    result =
      with :ok <- check_selection(opts),
           :ok <- check_docker(),
           :ok <- check_image(opts, log),
           {:ok, gateway} <- resolve_gateway(log),
           {:ok, raw, output} <- with_fixtures(opts, gateway, paths, log),
           {:ok, document} <- Http11ProbeReport.decode(raw) do
        File.write!(paths.log, output)
        collect(opts, document, gateway, base, reports_dir, log)
      end

    finish(result, base, paths, log)
  end

  defp collect(opts, document, gateway, base, reports_dir, log) do
    with {:ok, cases} <- Http11ProbeReport.parse(document),
         {:ok, cases} <- apply_exclusions(opts, cases),
         :ok <- check_executed(opts, cases),
         {:ok, cases, retry_info} <- retry_errors(opts, cases, gateway, log) do
      case Http11ProbeReport.validity_problems(cases) do
        [] ->
          waived = waive(cases, suite(opts), log)
          {annotated, base_extra} = annotate(opts, waived, reports_dir, log)
          extra = Map.merge(base_extra, retry_info)
          summary = Http11ProbeReport.summary(annotated)

          log_summary(opts, summary, annotated, log)

          {:ok,
           Map.merge(base, %{
             "status" => "completed",
             "error" => nil,
             "runner" => "docker #{Keyword.fetch!(opts, :image)}",
             "target" => target(opts, gateway),
             "finished_at" => DateTime.to_iso8601(DateTime.utc_now()),
             "total" => summary.total,
             "passed" => summary.passed,
             "failed" => summary.failed,
             "skipped" => summary.skipped,
             "observations" =>
               annotated
               |> Http11ProbeReport.observations(document, read_grid(opts, log))
               |> Map.merge(extra),
             "cases" => Enum.map(annotated, &case_to_json/1)
           })}

        problems ->
          {:error,
           "the run cannot be believed: #{Enum.join(problems, "; ")}. Reported as an error " <>
             "rather than diffed as a regression."}
      end
    end
  end

  # A case the probe could not connect for is environment noise, not a
  # verdict — and it is not free noise: the tool drops errored cases from
  # its own `scored` denominator, so one flaky connect moves the score a
  # run-to-run diff is supposed to hold still. One or two per run were
  # measured on 2026-08-23, always as a connect timeout shortly after a
  # block of cases the proxy holds open for the full per-case timeout.
  #
  # So they are re-run once, and the retry is RECORDED — a case that only
  # answers on the second try is exactly what a silent retry would bury.
  defp retry_errors(opts, cases, gateway, log) do
    errored = Enum.filter(cases, &(&1.status == :error))

    cond do
      errored == [] ->
        {:ok, cases, %{}}

      not Keyword.get(opts, :retry_errors, true) ->
        {:ok, cases, %{"retried" => %{"skipped" => Enum.map(errored, & &1.id)}}}

      true ->
        do_retry(opts, cases, errored, gateway, log)
    end
  end

  defp do_retry(opts, cases, errored, gateway, log) do
    ids = Enum.map(errored, &bare_id(&1.id))

    log.(
      "#{tag(opts)} #{length(ids)} case(s) could not be executed (#{Enum.join(ids, " ")}) — " <>
        "re-running them once; the retry is recorded in observations.retried"
    )

    paths = Keyword.fetch!(opts, :paths)
    args = docker_args(opts, gateway, paths, Enum.flat_map(ids, &["--test", &1]), "retry.json")
    _ = System.cmd("docker", args, stderr_to_stdout: true)

    with {:ok, contents} <- File.read(Path.join(paths.work, "retry.json")),
         {:ok, retried} <- Http11ProbeReport.parse(contents) do
      wanted = MapSet.new(errored, & &1.id)
      index = retried |> Enum.filter(&MapSet.member?(wanted, &1.id)) |> Map.new(&{&1.id, &1})
      merged = Enum.map(cases, fn kase -> Map.get(index, kase.id, kase) end)
      still_errored = merged |> Enum.filter(&(&1.status == :error)) |> Enum.map(& &1.id)

      log_retry_outcome(opts, errored, still_errored, log)

      {:ok, merged,
       %{
         "retried" => %{
           "cases" => Enum.map(errored, & &1.id),
           "still_errored" => still_errored,
           "resolved" => Enum.map(errored, & &1.id) -- still_errored
         }
       }}
    else
      _ ->
        log.("#{tag(opts)} the retry wrote no usable report; the original verdicts stand")
        {:ok, cases, %{"retried" => %{"failed" => Enum.map(errored, & &1.id)}}}
    end
  end

  defp log_retry_outcome(opts, errored, [], log) do
    log.("#{tag(opts)} all #{length(errored)} retried case(s) executed on the second attempt")
  end

  defp log_retry_outcome(opts, _errored, still, log) do
    log.(
      "#{tag(opts)} #{length(still)} case(s) still could not be executed: #{Enum.join(still, " ")}"
    )
  end

  defp log_summary(opts, summary, cases, log) do
    warns = Enum.count(cases, &("warn" in &1.tags))

    log.(
      "#{tag(opts)} #{summary.total} cases: #{summary.passed} passed (#{warns} of them warnings), " <>
        "#{summary.failed} failed, #{summary.skipped} skipped"
    )

    log.(
      "#{tag(opts)} score comparable with https://www.http-probe.com/ : " <>
        "#{summary.passed - warns}/#{summary.passed - warns + summary.failed + warns}"
    )
  end

  defp target(opts, gateway) do
    port = probe_target_port(opts)

    case Keyword.fetch!(opts, :listener) do
      :reverse ->
        %{"host" => target_name(opts), "port" => port, "via" => "#{gateway} (reverse listener)"}

      :forward ->
        %{
          "host" => Keyword.fetch!(opts, :proxy_host),
          "port" => Keyword.fetch!(opts, :proxy_port),
          "via" =>
            "#{target_name(opts)}:#{port} at #{gateway}, relayed from " <>
              "#{Keyword.fetch!(opts, :source_ip)}; the proxy resolves #{target_name(opts)} to " <>
              Keyword.fetch!(opts, :origin_ip)
        }
    end
  end

  # The forward suite reads the newest reverse report and tags every case
  # that behaved differently at the two doors — the single most useful
  # output of having two suites, and the reason they share a corpus.
  # ── Waived cases ────────────────────────────────────────────────────────
  #
  # The register is `AlterneraProxy.Conformance.Waivers` — what qualifies, the
  # long-form reasons, and the deliberate reds that are pointedly NOT waived.
  #
  # Applied BEFORE annotation so the two survive together: annotation prepends
  # its `[differs-from-reverse]` note to `detail`, and running it second would
  # otherwise overwrite the waiver reason with it. Note this does NOT take the
  # case out of the `differing` set — unlike h2spec, this suite's annotator
  # compares statuses, and a `skip` here against a `pass` at the reverse door
  # is still a difference. That is the honest answer for
  # `COMP-METHOD-CONNECT`: the doors really do differ on CONNECT, and a
  # waiver says "not a failure", not "not a difference".
  #
  # `validity_problems/1` has already run on the UNWAIVED cases — a waiver
  # must never be able to hide a run that cannot be believed.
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
            {annotated, info} = Http11ProbeReport.annotate_with_reverse(cases, reverse, path)

            log.(
              "#{tag(opts)} compared against #{path}: #{length(info["differing"])} of " <>
                "#{info["compared"]} case(s) differ from the reverse listener"
            )

            {annotated, %{"reverse_baseline" => info}}

          :none ->
            log.(
              "#{tag(opts)} no completed #{suite_id(:reverse)} report under #{reports_dir} — " <>
                "cases are not annotated against the reverse listener"
            )

            {cases, %{"reverse_baseline" => %{"missing" => true}}}
        end
    end
  end

  @doc """
  The best reverse baseline under `reports_dir`, as `{:ok, path, report}`,
  or `:none`: the newest COMPLETED report that ran the WHOLE corpus, else
  the newest completed subset run. A subset run compares only the cases it
  executed, so a full run from earlier in the day beats a three-case run
  from a minute ago.
  """
  @spec reverse_baseline(Path.t()) :: {:ok, Path.t(), map()} | :none
  def reverse_baseline(reports_dir) do
    regex = Conformance.report_file_regex(suite_id(:reverse))

    case File.ls(reports_dir) do
      {:ok, files} ->
        completed =
          files
          |> Enum.filter(&Regex.match?(regex, &1))
          |> Enum.sort(:desc)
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
      results: Path.join(work, "http11probe.json"),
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

  # ── selection ─────────────────────────────────────────────────────────

  @doc false
  # The probe filters by exact test id (`--test`, repeatable) or by ONE
  # category (`--category`). Anything else is a post-filter here, and a
  # post-filter has to be recorded in `selection` or the run-to-run diff
  # would compare a narrowed run against a full one.
  def selection_args(opts) do
    case Keyword.get(opts, :cases, []) do
      [] -> []
      ["*"] -> []
      [one] -> single_selection_args(one)
      many -> Enum.flat_map(many, &["--test", bare_id(&1)])
    end
  end

  defp single_selection_args(entry) do
    case category(entry) do
      nil -> ["--test", bare_id(entry)]
      name -> ["--category", name]
    end
  end

  defp category(entry) do
    Enum.find(@categories, &(String.downcase(&1) == String.downcase(entry)))
  end

  # `smuggling/SMUG-CHUNK-NEGATIVE` is what the report shows and what an
  # operator copies; the tool only knows the bare id.
  defp bare_id(entry), do: entry |> String.split("/") |> List.last()

  @doc false
  # `{:error, message}` when the selection asks for something the probe
  # cannot express, rather than a run that quietly narrows itself.
  def check_selection(opts) do
    cases = Keyword.get(opts, :cases, [])
    categories = Enum.filter(cases, &(category(&1) != nil))

    cond do
      length(categories) > 1 ->
        {:error,
         "the probe runs at most ONE category per invocation, and #{Enum.join(categories, " ")} " <>
           "were given — run them as separate suites, or select test ids instead"}

      categories != [] and length(cases) > 1 ->
        {:error,
         "mixing a category (#{hd(categories)}) with test ids is not something the probe can " <>
           "express — select either one category or a list of ids"}

      true ->
        :ok
    end
  end

  defp apply_exclusions(opts, cases) do
    {:ok, exclude(cases, Keyword.get(opts, :exclude_cases, []))}
  end

  @doc false
  # The probe has no exclude flag, so exclusions are a POST-filter. That
  # is only sound because `selection` records them and the Observatory
  # only diffs runs with an equal selection.
  def exclude(cases, []), do: cases
  def exclude(cases, patterns), do: Enum.reject(cases, &excluded?(&1, patterns))

  defp excluded?(kase, patterns) do
    Enum.any?(patterns, fn pattern ->
      kase.id == pattern or bare_id(kase.id) == bare_id(pattern) or
        kase.section == pattern or glob?(kase.id, pattern) or
        glob?(bare_id(kase.id), pattern)
    end)
  end

  defp glob?(id, pattern) do
    if String.contains?(pattern, "*") do
      regex = pattern |> String.split("*") |> Enum.map_join(".*", &Regex.escape/1)
      Regex.match?(~r/\A#{regex}\z/i, id)
    else
      false
    end
  end

  @doc false
  # A typo'd id is not an error to the probe: it skips all 213 cases and
  # exits 0.
  def check_executed(opts, cases) do
    executed = Enum.reject(cases, &("unscored" in &1.tags or &1.status == :skip))
    patterns = Keyword.get(opts, :cases, []) ++ Keyword.get(opts, :exclude_cases, [])

    if executed == [] and patterns != [] do
      {:error,
       "the selection #{Enum.join(patterns, " ")} executed no cases — ids are exact " <>
         "(categories: #{Enum.join(@categories, " ")})"}
    else
      :ok
    end
  end

  # ── preflight ─────────────────────────────────────────────────────────

  defp check_docker do
    if System.find_executable("docker") do
      :ok
    else
      {:error, "docker is required to run #{@default_image} (see #{prepare_hint()})"}
    end
  end

  defp check_image(opts, log) do
    image = Keyword.fetch!(opts, :image)

    case System.cmd("docker", ["image", "inspect", image], stderr_to_stdout: true) do
      {_out, 0} ->
        log.("#{tag(opts)} image #{image}")
        :ok

      {_out, _status} ->
        {:error,
         "the #{image} image is missing — run #{prepare_hint()} (it clones " <>
           "#{@probe_repo} at #{image_tag()} and builds the CLI; ~2 minutes, ~330 MB)"}
    end
  end

  defp prepare_hint, do: "./conformance/http11probe_prepare.sh"

  # `host-gateway` resolves to an IPv6 address on Docker Desktop while
  # `host.docker.internal` resolves to IPv4, so the literal alias would
  # send the probe somewhere nothing is listening. Ask a container what
  # the host's address actually is.
  defp resolve_gateway(log) do
    args = ["run", "--rm"] ++ host_gateway_args() ++ ["--entrypoint", "getent", gateway_image()]

    case System.cmd("docker", args ++ ["hosts", @docker_hostname], stderr_to_stdout: true) do
      {output, 0} ->
        case output |> String.split(~r/\s+/, trim: true) do
          [ip | _] ->
            log.("[http11probe] the host is #{ip} from inside a container")
            {:ok, ip}

          [] ->
            {:error, "could not resolve #{@docker_hostname} from inside a container"}
        end

      {output, status} ->
        {:error,
         "could not resolve #{@docker_hostname} from inside a container (#{status}: " <>
           "#{brief(output)}) — docker cannot reach the host, so the probe would have " <>
           "nothing to connect to"}
    end
  end

  # The probe image itself, so no second image has to be present.
  defp gateway_image, do: "#{@default_image}:#{image_tag()}"

  defp host_gateway_args do
    case :os.type() do
      {:unix, :linux} -> ["--add-host=#{@docker_hostname}:host-gateway"]
      _ -> []
    end
  end

  # Where the relay listens for the probe container. Docker Desktop
  # (macOS) delivers host traffic to the host's loopback — measured with
  # the garden — so loopback is enough there, and it keeps the System Test
  # identity off the LAN. On Linux the container arrives on the docker
  # bridge, so the relay binds the BRIDGE GATEWAY rather than `0.0.0.0`:
  # the origin holds `<origin_ip>:P` and a wildcard bind on the same port
  # would collide with it.
  @doc false
  def relay_bind(opts, gateway) do
    case Keyword.get(opts, :relay_bind) do
      bind when is_binary(bind) and bind != "" -> bind
      _ -> if match?({:unix, :linux}, :os.type()), do: gateway, else: "127.0.0.1"
    end
  end

  # ── fixtures ──────────────────────────────────────────────────────────

  defp with_fixtures(opts, gateway, paths, log) do
    api =
      Fixtures.new(
        api_base_url: Keyword.fetch!(opts, :api_base_url),
        api_key: Keyword.fetch!(opts, :api_key),
        tenant_id: Keyword.fetch!(opts, :tenant_id),
        tag: suite(opts)
      )

    with_fixtures(Keyword.fetch!(opts, :listener), api, opts, gateway, paths, log)
  end

  # Unwinds innermost-first: probe → site → origin → protocols → the
  # reverse-proxy flag.
  defp with_fixtures(:reverse, api, opts, gateway, paths, log) do
    Fixtures.with_reverse_proxy_enabled(api, log, fn ->
      Fixtures.with_protocols(api, log, [:http1], [:http1], fn ->
        with_origin(opts, {127, 0, 0, 1}, 0, log, fn _origin, port ->
          Fixtures.with_site(api, log, [target_name(opts)], site_attributes(port), fn _site_id ->
            # SiteCache refreshes synchronously with the write on the
            # serving node; a small settle margin for good measure.
            Process.sleep(300)
            run_probe(api, opts, gateway, paths, log)
          end)
        end)
      end)
    end)
  end

  # Forward: no site, no flag. The identity, the name resolution and the
  # SSRF allowlist entry are PREREQUISITES the preflight verifies with a
  # real request; the only tenant write is the protocol list.
  defp with_fixtures(:forward, api, opts, gateway, paths, log) do
    Fixtures.with_protocols(api, log, [:http1], [:http1], fn ->
      with {:ok, origin_ip} <- LoopbackRelay.parse_ip(Keyword.fetch!(opts, :origin_ip)) do
        port = Keyword.fetch!(opts, :probe_port)

        with_origin(opts, origin_ip, port, log, fn _origin, _port ->
          with_relay(opts, gateway, log, fn -> run_probe(api, opts, gateway, paths, log) end)
        end)
      end
    end)
  end

  # `host_header_policy: preserve` and `forward_headers: true` are the
  # product defaults, and defaults are what a suite should measure.
  defp site_attributes(origin_port) do
    %{
      upstream_scheme: "http",
      upstream_host: "127.0.0.1",
      upstream_port: origin_port,
      host_header_policy: "preserve",
      forward_headers: true
    }
  end

  defp with_origin(opts, ip, port, log, fun) do
    case ProbeUpstream.start(ip: ip, port: port) do
      {:ok, origin} ->
        actual = ProbeUpstream.port(origin)
        log.("#{tag(opts)} origin on #{:inet.ntoa(ip)}:#{actual}")

        try do
          check_origin_survived(fun.(origin, actual), origin, opts, log)
        after
          log.("#{tag(opts)} origin answered #{ProbeUpstream.request_count(origin)} request(s)")
          ProbeUpstream.stop(origin)
        end

      {:error, {:listen_failed, ip, port, reason}} ->
        {:error, origin_bind_message(ip, port, reason)}

      {:error, reason} ->
        {:error, "could not start the origin: #{inspect(reason)}"}
    end
  end

  # An origin that died half-way through turns every remaining case into a
  # `502` the PROXY produced — 48 failures and 9 errors, measured
  # 2026-08-23, none of them ours. That is worse than no run, so it is a
  # run-validity error rather than a matrix.
  defp check_origin_survived({:ok, _, _} = result, origin, opts, log) do
    if ProbeUpstream.alive?(origin) do
      result
    else
      log.("#{tag(opts)} the origin is gone")

      {:error,
       "the origin died during the run, so every case after it saw a 502 from the proxy " <>
         "rather than an answer — the matrix would be a wall of failures that say nothing " <>
         "about conformance. Re-run it."}
    end
  end

  defp check_origin_survived(other, _origin, _opts, _log), do: other

  defp origin_bind_message(ip, port, reason) do
    address = :inet.ntoa(ip)

    "could not bind the origin to #{address}:#{port} (#{inspect(reason)})" <>
      if reason == :eaddrnotavail do
        " — the alias is not up. On macOS: sudo ifconfig lo0 alias #{address} up"
      else
        " — set HTTP11PROBE_PORT to a free port"
      end
  end

  defp with_relay(opts, gateway, log, fun) do
    bind = relay_bind(opts, gateway)
    port = Keyword.fetch!(opts, :probe_port)

    with {:ok, bind_ip} <- LoopbackRelay.parse_ip(bind),
         {:ok, source_ip} <- LoopbackRelay.parse_ip(Keyword.fetch!(opts, :source_ip)),
         {:ok, relay} <- start_relay(opts, bind_ip, bind, port, source_ip) do
      log.(
        "#{tag(opts)} relay #{bind}:#{port} → #{Keyword.fetch!(opts, :proxy_host)}:" <>
          "#{Keyword.fetch!(opts, :proxy_port)} from #{Keyword.fetch!(opts, :source_ip)}"
      )

      try do
        fun.()
      after
        LoopbackRelay.stop(relay)
        log.("#{tag(opts)} relay stopped")
      end
    end
  end

  defp start_relay(opts, bind_ip, bind, port, source_ip) do
    case LoopbackRelay.start(
           listen_ip: bind_ip,
           listen_port: port,
           connect_host: String.to_charlist(Keyword.fetch!(opts, :proxy_host)),
           connect_port: Keyword.fetch!(opts, :proxy_port),
           source_ip: source_ip
         ) do
      {:ok, relay} ->
        {:ok, relay}

      {:error, {:listen_failed, _ip, _port, reason}} ->
        {:error,
         "could not listen for the probe on #{bind}:#{port} (#{inspect(reason)}) — set " <>
           "HTTP11PROBE_PORT to a port free on BOTH #{bind} and " <>
           Keyword.fetch!(opts, :origin_ip)}

      {:error, reason} ->
        {:error, "could not start the relay: #{inspect(reason)}"}
    end
  end

  # ── execution ─────────────────────────────────────────────────────────

  defp run_probe(api, opts, gateway, paths, log) do
    with :ok <- preflight(opts, gateway, paths, log) do
      warn_enabled_pipelines(api, log)

      case execute(opts, gateway, paths, log) do
        {:ok, _raw, _output} = result -> still_healthy(result, opts, gateway, paths, log)
        other -> other
      end
    end
  end

  # The same canary again, after the 213. The preflight proves the chain
  # worked when the run STARTED; this proves it still did when the run
  # finished, which the matrix alone cannot show — a target that stops
  # answering scores HIGHER on this corpus, because "closed without a
  # response" is a correct refusal for most of it. Measured 2026-08-23: a
  # run taken while the target was recompiling returned 129/30 against a
  # true 121/38.
  defp still_healthy(result, opts, gateway, paths, log) do
    case preflight(opts, gateway, paths, log, "canary_after.json") do
      :ok ->
        result

      {:error, problem} ->
        {:error,
         "the target stopped answering during the run — the cases before that are a " <>
           "measurement and the ones after are not, and on this corpus a silent target " <>
           "scores HIGHER. Re-run it. (#{problem})"}
    end
  end

  # One case through the whole chain before the other 212. Every failure
  # below is a prerequisite an operator has to fix, and on the forward
  # door a 407 here costs ONE `AuthRateLimiter` failure rather than 213.
  defp preflight(opts, gateway, paths, log, output_name \\ "canary.json") do
    args = docker_args(opts, gateway, paths, ["--test", @canary_case], output_name)

    case System.cmd("docker", args, stderr_to_stdout: true) do
      {output, _status} ->
        case canary_result(Path.join(paths.work, output_name)) do
          {:ok, result} -> classify_preflight(opts, result, log)
          {:error, reason} -> {:error, "#{preflight_prefix(opts)}#{reason}: #{brief(output)}"}
        end
    end
  end

  defp canary_result(path) do
    with {:ok, contents} <- File.read(path),
         {:ok, %{"results" => results}} <- Jason.decode(contents),
         %{} = result <- Enum.find(results, &(Map.get(&1, "id") == @canary_case)) do
      {:ok, result}
    else
      _ -> {:error, "the canary run wrote no usable report"}
    end
  end

  @doc false
  # The canary's verdict, turned into the operator's next action. The
  # distinction that matters is Error (nothing listening / no route) vs a
  # response we did not want (something is listening, and it said no).
  def classify_preflight(opts, result, log \\ fn _ -> :ok end) do
    case outcome(opts, result) do
      :ok ->
        log.("#{tag(opts)} preflight ok: the probe reached our origin through the proxy")
        :ok

      {:error, hint} ->
        {:error, preflight_prefix(opts) <> hint}
    end
  end

  defp outcome(opts, result) do
    status = Map.get(result, "statusCode")

    cond do
      unreachable?(result) -> {:error, unreachable_hint(opts)}
      status == 200 -> ours?(opts, result)
      is_integer(status) -> {:error, status_hint(opts, status)}
      true -> {:error, unreachable_hint(opts)}
    end
  end

  defp unreachable?(result) do
    Map.get(result, "verdict") == "Error" or Map.get(result, "connectionState") == "Error"
  end

  # A 200 proves reachability, not that the right thing answered.
  defp ours?(opts, result) do
    if String.contains?(Map.get(result, "rawResponse") || "", origin_stamp()) do
      :ok
    else
      {:error,
       "something other than our origin answered 200 — a mock, test or rule in the tenant " <>
         "intercepts `#{target_name(opts)}`; disable it for the run"}
    end
  end

  # Each status is a different prerequisite, and the message is the whole
  # point of a preflight: an operator should not have to read the runner
  # to find out what to fix.
  defp status_hint(opts, status) do
    listener = Keyword.fetch!(opts, :listener)

    cond do
      status == 421 and listener == :reverse ->
        "421: the reverse listener has no site for `#{target_name(opts)}`. The fixture should " <>
          "have created one — is `reverse_proxy_enabled` set on the tenant, and is the " <>
          "hostname already claimed by another tenant's site (they are globally unique)?"

      status == 407 ->
        "407: #{Keyword.fetch!(opts, :source_ip)} is not bound to a proxy user (run " <>
          "`mix run system_test/setup_tenants.exs`, and on macOS " <>
          "`sudo ifconfig lo0 alias #{Keyword.fetch!(opts, :source_ip)} up`)"

      status == 429 ->
        "429: the source address is rate-limited after earlier auth failures — wait 60s"

      listener == :forward ->
        "#{status}: " <> forward_route_hint(opts)

      true ->
        "#{status}: the listener answered, but not from our origin"
    end
  end

  defp origin_stamp, do: "Server: " <> ProbeUpstream.server_header()

  defp preflight_prefix(opts), do: "#{tag(opts)} preflight failed — "

  defp unreachable_hint(opts) do
    port = probe_target_port(opts)

    case Keyword.fetch!(opts, :listener) do
      :reverse ->
        "nothing answered on the reverse listener (port #{port}). Is the target running with " <>
          "ALTERNERA_REVERSE_PROXY_ENABLED=true, and is CONFORMANCE_REVERSE_HTTP_PORT right?"

      :forward ->
        "nothing answered through the relay (port #{port}). The container reaches the host at " <>
          "#{target_name(opts)}, which must be the relay — check that nothing else holds the port."
    end
  end

  # Two prerequisites produce the same `502`, and naming both when only
  # one is missing sends an operator to edit a file that is already
  # right. The name is resolved here to say which half it is.
  defp forward_route_hint(opts) do
    name = target_name(opts)
    port = Keyword.fetch!(opts, :probe_port)

    "the proxy could not reach `#{name}:#{port}`. " <> route_cause(opts, name)
  end

  defp route_cause(opts, name) do
    origin_ip = Keyword.fetch!(opts, :origin_ip)
    expected = LoopbackRelay.parse_ip(origin_ip)

    case {:inet.getaddr(String.to_charlist(name), :inet), expected} do
      {{:ok, ip}, {:ok, ip}} ->
        "It RESOLVES correctly here (#{origin_ip}), so /etc/hosts is fine and the block is " <>
          "the SSRF allowlist: add `#{name}@both` to ssrf_connect_allowlist, or start the " <>
          "target with SSRF_CONNECT_ALLOWLIST=localhost@both,127.0.0.1@both,#{name}@both " <>
          "— either needs a restart." <>
          SsrfAllowlist.admin_hint("#{name}@both")

      {{:ok, other}, _} ->
        "It resolves to #{:inet.ntoa(other)} here, not to the origin at #{origin_ip} — a " <>
          "`#{origin_ip} #{name}` line in /etc/hosts must win. If it points at the RELAY the " <>
          "proxy would dial itself, which is the loop this topology exists to avoid."

      {{:error, _}, _} ->
        "It does not resolve here: add `#{origin_ip} #{name}` to /etc/hosts, and put " <>
          "`#{name}@both` on the SSRF allowlist (ssrf_connect_allowlist / " <>
          "SSRF_CONNECT_ALLOWLIST — a config edit needs a restart)." <>
          SsrfAllowlist.admin_hint("#{name}@both")
    end
  end

  # A rule that matches a probe request makes the forwarder rebuild the
  # head from its parsed view, so every red that depends on verbatim
  # forwarding would quietly turn green. A warning, not a refusal.
  defp warn_enabled_pipelines(api, log) do
    path = "/tenants/#{api.tenant_id}/pipelines?filter[enabled]=true&page[limit]=100"

    case Fixtures.json_api(api, :get, path) do
      {:ok, 200, %{"data" => rules}} when is_list(rules) and rules != [] ->
        names = Enum.map_join(rules, ", ", &get_in(&1, ["attributes", "name"]))

        log.(
          "[#{api.tag}] WARNING: #{length(rules)} enabled pipeline(s) in tenant " <>
            "#{api.tenant_id} (#{names}) — a rule that matches a probe request re-serialises " <>
            "its head, which hides the lenient-parse findings"
        )

      {:ok, 200, _} ->
        :ok

      {:ok, status, body} ->
        Logger.warning(
          "[Conformance.#{api.tag}] could not list pipelines (#{status}): " <>
            Fixtures.brief(body)
        )

      {:error, message} ->
        Logger.warning("[Conformance.#{api.tag}] could not list pipelines: #{message}")
    end
  end

  defp execute(opts, gateway, paths, log) do
    args = docker_args(opts, gateway, paths, selection_args(opts), "http11probe.json")

    log.(
      "#{tag(opts)} probing #{target_name(opts)}:#{probe_target_port(opts)} " <>
        "(#{length(Keyword.get(opts, :cases, []))} selector(s), " <>
        "#{Keyword.fetch!(opts, :case_timeout_s)}s per case)"
    )

    {output, status} = run_docker(opts, args, paths, log)
    File.write!(paths.log, output)

    if File.exists?(paths.results) do
      {:ok, File.read!(paths.results), output}
    else
      {:error, no_report_message(opts, status, output, paths)}
    end
  end

  @doc false
  def docker_args(opts, gateway, paths, probe_args, output_name) do
    container =
      "alternera-http11probe-#{paths.stamp}-#{System.unique_integer([:positive])}"

    ["run", "--rm", "--name", container] ++
      [
        "-v",
        "#{AlterneraProxy.Conformance.docker_mount_path(paths.work)}:/work",
        "--workdir",
        "/work"
      ] ++
      ["--add-host", "#{target_name(opts)}:#{gateway}"] ++
      [Keyword.fetch!(opts, :image)] ++
      ["--host", target_name(opts), "--port", to_string(probe_target_port(opts))] ++
      ["--timeout", to_string(Keyword.fetch!(opts, :case_timeout_s))] ++
      ["--output", "/work/#{output_name}"] ++
      probe_args
  end

  defp no_report_message(opts, status, output, paths) do
    last =
      output
      |> String.split("\n", trim: true)
      |> Enum.reverse()
      |> Enum.find(&(String.trim(&1) != ""))

    reason =
      case status do
        :timeout -> "it timed out after #{div(timeout_ms(opts), 60_000)} min"
        code -> "it exited #{code}"
      end

    "the probe wrote no report — #{reason}" <>
      if(last, do: "; it last said: #{String.trim(last)}", else: "") <>
      " — its console output is in #{paths.log}"
  end

  defp timeout_ms(opts), do: Keyword.get(opts, :timeout_ms) || @default_timeout_ms

  # ── grid snapshot ─────────────────────────────────────────────────────

  # The published matrix of 40+ reference servers, distilled by the
  # prepare script. Never fetched during a run: a conformance run must
  # work offline, and a run that silently depended on a web page would
  # move its own yardstick.
  defp read_grid(opts, log) do
    path = Keyword.get(opts, :grid_file) || default_grid_file()

    with {:ok, contents} <- File.read(path),
         {:ok, %{"servers" => servers} = grid} when servers != %{} <- Jason.decode(contents) do
      grid
    else
      _ ->
        log.(
          "#{tag(opts)} no grid snapshot at #{path} — run #{prepare_hint()} to record the " <>
            "external comparison"
        )

        nil
    end
  end

  # ── docker, with streaming output and a hard timeout ──────────────────

  defp run_docker(opts, args, paths, log) do
    container = Enum.at(args, Enum.find_index(args, &(&1 == "--name")) + 1)

    port =
      Port.open({:spawn_executable, System.find_executable("docker")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :hide,
        args: args
      ])

    deadline = System.monotonic_time(:millisecond) + timeout_ms(opts)

    stream(
      port,
      %{container: container, deadline: deadline, timeout_ms: timeout_ms(opts), paths: paths},
      log,
      [],
      ""
    )
  end

  # `System.cmd/3` would hold the whole run in silence; the probe prints a
  # line per test and an operator watching a run needs to see them.
  defp stream(port, run, log, acc, buffer) do
    remaining = max(run.deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        {lines, rest} = split_lines(buffer <> data)
        Enum.each(lines, log)
        stream(port, run, log, [data | acc], rest)

      {^port, {:exit_status, status}} ->
        if buffer != "", do: log.(buffer)
        {collected(acc), status}
    after
      remaining ->
        log.(
          "[http11probe] timed out after #{div(run.timeout_ms, 60_000)} min — stopping the probe"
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
