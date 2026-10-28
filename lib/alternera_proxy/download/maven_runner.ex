defmodule AlterneraProxy.Download.MavenRunner do
  @moduledoc """
  Orchestrates one download run (037): resolve a large Maven dependency tree
  twice — once straight from Maven Central, once through the proxy — and
  SHA-256 compare the two repositories.

  Maven executes in a docker sidecar (`AlterneraProxy.Download.image/0`)
  because the proxy's own image carries neither `mvn` nor a JDK. Both halves
  of the comparison run in the SAME image, so the two repositories differ
  only by the proxy — which is the entire point.

  ## Order of operations, and why

      prerequisites → mint credential → reset+configure tenant →
      clear scratch → maven (direct) → maven (proxied) → verify →
      write report → restore tenant

  Prerequisites are checked before anything else because a run that fails
  half-way has already reconfigured a tenant somebody else is using. The
  tenant restore runs from an `after` block so it happens on every exit path,
  including a crash.

  ## Traps this module exists to avoid

    * A loopback proxy host means "the host", which inside a sibling
      container means that container. `container_proxy_host/1` rewrites it to
      `host.docker.internal` and the run adds an explicit `host-gateway`
      mapping on Linux.
    * Under Docker-outside-of-Docker every `-v` source is resolved by the
      HOST's daemon, so `/app/...` would silently become an empty directory.
      Sources go through `AlterneraProxy.Conformance.docker_mount_path/1`.
    * `--user` keeps the repository trees owned by us instead of root — but
      then Maven needs a writable home, hence `/var/maven` and `MAVEN_CONFIG`.
    * The minted credential exists only in the generated settings file. It is
      never printed, logged or written to the report: `--quiet` keeps Maven
      from echoing the proxy URL that carries it.
  """

  require Logger

  alias AlterneraProxy.Conformance
  alias AlterneraProxy.Download
  alias AlterneraProxy.Download.Settings
  alias AlterneraProxy.Download.Verifier

  @loopback_hosts ~w(127.0.0.1 localhost ::1 0.0.0.0)

  @docker_hostname "host.docker.internal"

  # No timeout of our own around `docker run`: a full JRuby resolution takes
  # minutes, and the run is already bounded twice over — the Observatory
  # worker's 70-minute port timeout kills the runner, and
  # StuckRunCleanupWorker reconciles anything that outlives even that.

  @api_timeout_ms 15_000

  @type opts :: keyword()

  @doc """
  Runs one protocol end to end and writes its report.

  Returns `{:ok, report}` when a comparison was performed (pass or fail), or
  `{:error, reason}` when it could not be — the distinction the report's
  `status` field carries and FR-018 turns on.
  """
  @spec run(String.t(), opts()) :: {:ok, map()} | {:error, String.t()}
  def run(protocol, opts \\ []) do
    unless Download.protocol?(protocol) do
      raise ArgumentError, "unknown download protocol #{inspect(protocol)}"
    end

    project_root = Keyword.get(opts, :project_root, File.cwd!())
    started_at = DateTime.utc_now()

    case Download.unavailable_reason(project_root) do
      nil -> do_run(protocol, project_root, started_at, opts)
      reason -> fail(protocol, started_at, project_root, reason)
    end
  end

  defp do_run(protocol, project_root, started_at, opts) do
    case build_context(protocol, project_root, started_at, opts) do
      {:ok, ctx} ->
        try do
          execute(protocol, ctx)
        after
          # FR-010: the tenant goes back however this run ends, including a
          # crash. Only restore what we actually changed.
          if :atomics.get(ctx.tenant_touched, 1) == 1 do
            restore_tenant(ctx.api_base, ctx.tenant_id, ctx.api_key)
          end
        end

      {:error, message} ->
        fail(protocol, started_at, project_root, message)
    end
  end

  # Everything the run needs, resolved from options first and the runner
  # environment second, with the two credentials it cannot proceed without
  # checked up front rather than half-way through a download.
  defp build_context(_protocol, project_root, started_at, opts) do
    tenant_id = opt(opts, :tenant_id, "LOAD_TEST_TENANT_ID")
    api_key = opt(opts, :api_key, "TEST_API_KEY")

    cond do
      blank?(tenant_id) -> {:error, "LOAD_TEST_TENANT_ID is not set"}
      blank?(api_key) -> {:error, "TEST_API_KEY is not set"}
      true -> {:ok, context(project_root, started_at, opts, tenant_id, api_key)}
    end
  end

  defp context(project_root, started_at, opts, tenant_id, api_key) do
    %{
      project_root: project_root,
      started_at: started_at,
      tenant_id: tenant_id,
      api_key: api_key,
      api_base: Keyword.get(opts, :api_base_url) || api_base_url(),
      proxy_host: opt(opts, :proxy_host, "PROXY_HOST") || "127.0.0.1",
      proxy_port: port(opt(opts, :proxy_port, "PROXY_PORT") || 8888),
      tenant_touched: :atomics.new(1, [])
    }
  end

  # Explicit option first, runner environment second — the shape every value
  # in a run's context takes.
  defp opt(opts, key, env_var), do: Keyword.get(opts, key) || System.get_env(env_var)

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(_value), do: false

  defp execute(protocol, ctx) do
    log("Minting proxy credentials for tenant #{ctx.tenant_id}")

    with {:ok, credentials} <- mint_credentials(ctx),
         :ok <- configure_tenant(protocol, ctx),
         {:ok, ca_pem} <- fetch_interception_ca(ctx),
         {:ok, dirs} <- prepare_scratch(protocol, ctx, credentials, ca_pem),
         {:ok, direct_ms} <- resolve(:direct, protocol, dirs, ctx),
         {:ok, proxy_ms} <- resolve(:proxy, protocol, dirs, ctx),
         {:ok, comparison} <- compare(dirs) do
      report =
        Verifier.build_report(comparison,
          protocol: protocol,
          runner: Download.image(),
          artifact_set: Download.artifact_set(),
          target: %{
            "proxy_host" => ctx.proxy_host,
            "proxy_port" => ctx.proxy_port,
            "tenant_id" => ctx.tenant_id,
            "auth" => "basic"
          },
          started_at: ctx.started_at,
          finished_at: DateTime.utc_now(),
          direct_duration_ms: direct_ms,
          proxy_duration_ms: proxy_ms
        )

      write_report(protocol, report, ctx.project_root)
      print_summary(report)
      {:ok, report}
    else
      {:error, reason} ->
        message = describe(reason)
        Logger.error("Download run (#{protocol}) failed: #{message}")
        fail(protocol, ctx.started_at, ctx.project_root, message)
    end
  end

  # -- steps -----------------------------------------------------------------

  defp mint_credentials(ctx) do
    url = "#{ctx.api_base}/api/test/tenants/#{ctx.tenant_id}/test-identities"

    case post_json(url, ctx.api_key, %{count: 1}) do
      {:ok, %{"identities" => [%{"username" => username, "password" => password} | _]}} ->
        log("Minted proxy credentials (user: #{username})")
        {:ok, {username, password}}

      {:ok, body} ->
        {:error, {:mint_failed, "unexpected response shape: #{inspect(body)}"}}

      {:error, reason} ->
        {:error, {:mint_failed, reason}}
    end
  end

  # The CA the proxy signs intercepted certificates with. `nil` is a real
  # answer: a tenant with no active CA is not intercepted, so the sidecar
  # needs no extra trust — but say so, because it also means this run measured
  # a passthrough rather than the interception path.
  defp fetch_interception_ca(ctx) do
    url = "#{ctx.api_base}/api/test/tenants/#{ctx.tenant_id}/ca"

    case get_json(url, ctx.api_key) do
      {:ok, %{"certificate" => pem}} when is_binary(pem) and pem != "" ->
        log("Trusting the tenant's interception CA in the Maven container")
        {:ok, pem}

      {:ok, _body} ->
        log(
          "NOTE: the tenant has no active CA — this run is NOT intercepted, " <>
            "so it measures a passthrough tunnel"
        )

        {:ok, nil}

      {:error, reason} ->
        {:error, {:ca_fetch_failed, reason}}
    end
  end

  defp configure_tenant(protocol, ctx) do
    tenant_protocol = Download.tenant_protocol(protocol)
    base = "#{ctx.api_base}/api/test/tenants/#{ctx.tenant_id}"
    :atomics.put(ctx.tenant_touched, 1, 1)

    with {:ok, _} <- post_json("#{base}/reset", ctx.api_key, %{}),
         {:ok, _} <- post_json("#{base}/configure", ctx.api_key, %{protocol: tenant_protocol}) do
      log("Configured tenant for #{tenant_protocol}")
      :ok
    else
      {:error, reason} -> {:error, {:tenant_config_failed, reason}}
    end
  end

  defp restore_tenant(api_base, tenant_id, api_key) do
    case post_json("#{api_base}/api/test/tenants/#{tenant_id}/reset", api_key, %{}) do
      {:ok, _} ->
        log("Restored tenant settings")

      {:error, reason} ->
        Logger.error("Download run: failed to restore tenant #{tenant_id}: #{inspect(reason)}")
        log("WARNING: failed to restore tenant settings: #{inspect(reason)}")
    end
  end

  # FR-020: a run compares only what it just downloaded, so both trees start
  # empty. A stale tree from an earlier run would compare a proxied download
  # against a direct download that never happened.
  defp prepare_scratch(protocol, ctx, credentials, ca_pem) do
    tmp = Path.join([ctx.project_root, "download_test", "tmp"])
    direct_dir = Path.join(tmp, "direct-#{protocol}")
    proxy_dir = Path.join(tmp, "proxy-#{protocol}")

    File.rm_rf!(direct_dir)
    File.rm_rf!(proxy_dir)
    File.mkdir_p!(direct_dir)
    File.mkdir_p!(proxy_dir)
    File.mkdir_p!(Path.join(tmp, "home"))

    direct_settings = "settings-direct-#{protocol}.xml"
    proxy_settings = "settings-proxy-#{protocol}.xml"

    File.write!(Path.join(tmp, direct_settings), Settings.direct("/repo"))

    File.write!(
      Path.join(tmp, proxy_settings),
      Settings.proxy("/repo", container_proxy_host(ctx.proxy_host), ctx.proxy_port, credentials)
    )

    # The generated settings carry the run's credential: keep them off other
    # users' eyes on a shared host.
    File.chmod(Path.join(tmp, proxy_settings), 0o600)

    copy_pom(ctx.project_root, tmp)

    ca_file =
      if ca_pem do
        name = "proxy-ca-#{protocol}.pem"
        File.write!(Path.join(tmp, name), ca_pem)
        name
      end

    {:ok,
     %{
       work_dir: tmp,
       direct_dir: direct_dir,
       proxy_dir: proxy_dir,
       direct_settings: direct_settings,
       proxy_settings: proxy_settings,
       ca_file: ca_file
     }}
  rescue
    e -> {:error, {:scratch_failed, Exception.message(e)}}
  end

  defp copy_pom(project_root, tmp) do
    source = Path.join([project_root, "download_test", "maven", "pom.xml"])
    File.cp!(source, Path.join(tmp, "pom.xml"))
  end

  defp resolve(leg, protocol, dirs, ctx) do
    {repo_dir, settings_file, ca_file} =
      case leg do
        # The direct leg talks to Maven Central itself and needs no extra
        # trust; giving it the CA would hide a broken trust chain.
        :direct -> {dirs.direct_dir, dirs.direct_settings, nil}
        :proxy -> {dirs.proxy_dir, dirs.proxy_settings, dirs.ca_file}
      end

    log("Running #{leg} download (#{protocol})...")

    args =
      docker_args(
        repo_dir: repo_dir,
        work_dir: dirs.work_dir,
        settings_file: settings_file,
        ca_file: ca_file,
        proxy_host: ctx.proxy_host
      )

    started = System.monotonic_time(:millisecond)

    case run_docker(args) do
      {:ok, _output} ->
        duration = System.monotonic_time(:millisecond) - started
        log("#{String.capitalize(to_string(leg))} download complete (#{duration}ms)")
        {:ok, duration}

      {:error, {status, output}} ->
        {:error, {:maven_failed, leg, status, tail(output)}}
    end
  end

  defp compare(dirs) do
    log("Verifying downloads...")

    case Verifier.compare(dirs.direct_dir, dirs.proxy_dir) do
      {:ok, comparison} -> {:ok, comparison}
      {:error, reason} -> {:error, {:verify_failed, reason}}
    end
  end

  # -- docker ----------------------------------------------------------------

  @doc """
  The proxy host as seen from inside the sidecar.

  A loopback address names the container itself once we are inside one, so it
  is rewritten to the docker host gateway. A routable host — a remote target —
  is reachable directly and passes through untouched.
  """
  @spec container_proxy_host(String.t()) :: String.t()
  def container_proxy_host(host) when host in @loopback_hosts, do: @docker_hostname
  def container_proxy_host(host), do: host

  @doc "True when `host` names the machine the runner is on."
  @spec loopback?(String.t()) :: boolean()
  def loopback?(host), do: host in @loopback_hosts

  @doc """
  Builds the `docker run` argv for one Maven resolution.

  Pure: takes every environment-dependent value as an option so the
  invocation can be asserted without running it.
  """
  @spec docker_args(opts()) :: [String.t()]
  def docker_args(opts) do
    repo_dir = Keyword.fetch!(opts, :repo_dir)
    work_dir = Keyword.fetch!(opts, :work_dir)
    settings_file = Keyword.fetch!(opts, :settings_file)
    ca_file = Keyword.get(opts, :ca_file)
    proxy_host = Keyword.get(opts, :proxy_host, "127.0.0.1")
    uid = Keyword.get_lazy(opts, :uid, &current_uid/0)
    gid = Keyword.get_lazy(opts, :gid, &current_gid/0)
    os_type = Keyword.get_lazy(opts, :os_type, &:os.type/0)

    home_dir = Path.join(work_dir, "home")

    ["run", "--rm", "--user", "#{uid}:#{gid}"] ++
      add_host(proxy_host, os_type) ++
      ["-e", "MAVEN_CONFIG=/var/maven/.m2"] ++
      ["-v", "#{mount(repo_dir)}:/repo"] ++
      ["-v", "#{mount(work_dir)}:/work:ro"] ++
      ["-v", "#{mount(home_dir)}:/var/maven"] ++
      maven_command(ca_file, settings_file)
  end

  # Without a CA the container runs Maven directly. With one it runs a short
  # shell that first trusts the CA — see `trust_script/2` for why that is not
  # optional.
  defp maven_command(nil, settings_file) do
    [Download.image(), "mvn" | mvn_args(settings_file, [])]
  end

  defp maven_command(ca_file, settings_file) do
    ["--entrypoint", "sh", Download.image(), "-c", trust_script(ca_file, settings_file)]
  end

  # ⚠️ The proxy MITMs TLS: every certificate Maven sees inside the tunnel is
  # minted by the tenant's CA, which no JVM trusts out of the box. Without
  # this the handshake dies with `certificate_unknown`, every transfer fails,
  # and Maven reports it as "No plugin found for prefix 'dependency'" — a
  # message that points nowhere near the actual problem.
  #
  # The JDK's own trust store is COPIED and extended rather than replaced, so
  # a host the proxy passes through (real certificate, no interception) still
  # verifies normally. /tmp because `--user` cannot write into the image.
  defp trust_script(ca_file, settings_file) do
    """
    set -e
    cp "$JAVA_HOME/lib/security/cacerts" /tmp/truststore.p12
    keytool -importcert -noprompt -alias alternera-proxy \
      -file "/work/#{ca_file}" -keystore /tmp/truststore.p12 -storepass changeit > /dev/null
    exec mvn #{Enum.join(mvn_args(settings_file, trust_props()), " ")}
    """
  end

  defp trust_props do
    [
      "-Djavax.net.ssl.trustStore=/tmp/truststore.p12",
      "-Djavax.net.ssl.trustStorePassword=changeit"
    ]
  end

  defp mvn_args(settings_file, extra) do
    [
      "-s",
      "/work/#{settings_file}",
      "-f",
      "/work/pom.xml",
      "-Dmaven.repo.local=/repo",
      "-Duser.home=/var/maven"
    ] ++
      extra ++
      [
        # --quiet keeps Maven from echoing the proxy URL, which carries the
        # run's credential.
        "--quiet",
        "dependency:resolve"
      ]
  end

  # Only Linux needs the mapping spelled out; Docker Desktop resolves
  # host.docker.internal itself, and a routable host needs no gateway at all.
  defp add_host(proxy_host, {:unix, :linux}) do
    if loopback?(proxy_host), do: ["--add-host=#{@docker_hostname}:host-gateway"], else: []
  end

  defp add_host(_proxy_host, _os_type), do: []

  defp mount(path), do: Conformance.docker_mount_path(path)

  defp run_docker(args) do
    case System.cmd("docker", args, stderr_to_stdout: true, into: stream_collector()) do
      {output, 0} -> {:ok, collected(output)}
      {output, status} -> {:error, {status, collected(output)}}
    end
  catch
    :exit, reason -> {:error, {:docker_exit, inspect(reason)}}
  end

  # Maven's output streams straight through to the run's live output; we keep
  # only the tail for an error message.
  defp stream_collector do
    %AlterneraProxy.Download.MavenOutput{}
  end

  defp collected(%{lines: lines}), do: Enum.join(Enum.reverse(lines), "\n")
  defp collected(other) when is_binary(other), do: other

  defp current_uid, do: System.cmd("id", ["-u"]) |> elem(0) |> String.trim()
  defp current_gid, do: System.cmd("id", ["-g"]) |> elem(0) |> String.trim()

  # -- reporting -------------------------------------------------------------

  defp write_report(protocol, report, project_root) do
    dir = Download.reports_dir(project_root)
    File.mkdir_p!(dir)
    path = Path.join(dir, Download.report_filename(protocol, DateTime.utc_now()))
    File.write!(path, Jason.encode!(report, pretty: true))
    log("Report written to: #{path}")
    path
  end

  defp fail(protocol, started_at, project_root, message) do
    report =
      Verifier.error_report(
        protocol: protocol,
        error: message,
        started_at: started_at,
        finished_at: DateTime.utc_now()
      )

    write_report(protocol, report, project_root)
    log("ERROR: #{message}")
    {:error, message}
  end

  defp print_summary(report) do
    summary = report["summary"]
    performance = report["performance"]

    log("")
    log("=== Verification Summary ===")
    log("  Total files:    #{summary["total_files"]}")
    log("  Matching:       #{summary["matching_files"]}")
    log("  Missing:        #{summary["missing_files"]}")
    log("  Unexpected:     #{summary["unexpected_files"]}")
    log("  Mismatched:     #{summary["mismatched_files"]}")
    log("  Total bytes:    #{summary["total_bytes"]}")
    log("  Direct time:    #{performance["direct_duration_ms"]}ms")
    log("  Proxy time:     #{performance["proxy_duration_ms"]}ms")
    log("  Overhead:       #{performance["overhead_pct"]}%")
    log("  Result:         #{String.upcase(report["result"] || "error")}")

    for failure <- report["failures"] do
      log("  [#{failure["reason"]}] #{failure["file"]}")
    end
  end

  defp describe({:mint_failed, reason}),
    do: "Could not mint proxy credentials: #{inspect(reason)}"

  defp describe({:ca_fetch_failed, reason}),
    do: "Could not read the tenant's interception CA: #{inspect(reason)}"

  defp describe({:tenant_config_failed, reason}),
    do: "Could not configure the tenant: #{inspect(reason)}"

  defp describe({:scratch_failed, reason}),
    do: "Could not prepare the download directories: #{reason}"

  defp describe({:maven_failed, leg, status, output}),
    do: "Maven #{leg} download failed (exit #{status}): #{output}"

  defp describe({:verify_failed, {:missing_directory, dir}}),
    do: "Download directory missing after the run: #{dir}"

  defp describe({:verify_failed, {:unreadable, path, reason}}),
    do: "Could not read a downloaded artifact (#{path}): #{inspect(reason)}"

  defp describe(other), do: inspect(other)

  defp tail(output) do
    output
    |> String.split("\n")
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.take(-10)
    |> Enum.join(" | ")
  end

  # -- helpers ---------------------------------------------------------------

  defp api_base_url do
    System.get_env("API_BASE_URL") ||
      "http://#{System.get_env("PHOENIX_HOST", "127.0.0.1")}:#{System.get_env("PHOENIX_PORT", "4000")}"
  end

  defp port(value) when is_integer(value), do: value
  defp port(value) when is_binary(value), do: String.to_integer(value)

  defp get_json(url, api_key) do
    case Req.get(url,
           headers: [{"authorization", "Bearer #{api_key}"}],
           receive_timeout: @api_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %{status: status, body: body}} ->
        {:error, "HTTP #{status} from #{url}: #{inspect(body)}"}

      {:error, reason} ->
        {:error, "GET #{url} failed: #{inspect(reason)}"}
    end
  end

  defp post_json(url, api_key, body) do
    case Req.post(url,
           json: body,
           headers: [{"authorization", "Bearer #{api_key}"}],
           receive_timeout: @api_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %{status: status, body: body}} ->
        {:error, "HTTP #{status} from #{url}: #{inspect(body)}"}

      {:error, reason} ->
        {:error, "POST #{url} failed: #{inspect(reason)}"}
    end
  end

  defp log(message), do: IO.puts(message)
end
