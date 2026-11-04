defmodule AlterneraProxy.Conformance.TestsslRunner do
  @moduledoc """
  Runs testssl.sh (https://github.com/testssl/testssl.sh) against a LIVE
  proxy's TLS listeners and produces the report described in
  `AlterneraProxy.Conformance`.

  Two targets, two SUITES, because they are different endpoints with
  different certificates, different ALPN and different fixtures — and
  therefore unrelated failing sets, each wanting its own run-to-run diff:

      target: :ingress    testssl ──TLS──► the proxy port :8888 (Proxy.SecureIngress)
      target: :reverse    testssl ──TLS──► the reverse listener :8443 ──► OkUpstream

  ## Why there is no mTLS suite

  testssl's `--mtls` only adds `-cert` to its `openssl s_client`
  invocations; the socket-based probes — protocols, cipher enumeration,
  forward secrecy, preferences, vulnerabilities, client simulation, i.e.
  nearly the whole scan — never present the certificate. An mTLS run
  would differ only in the handful of openssl-driven checks and produce a
  near-identical matrix.

  It would also measure nothing that features 029/030 built. The ingress
  requests a certificate but does not require one
  (`fail_if_no_peer_cert: false`), so testssl completes its handshakes
  without one and reports `clientAuth: optional` with
  `clientAuth_CA_list: empty` — which IS the 029 wire contract (no CA
  hints, so clients do not filter their certificates), observed for free
  by the plain scan. What 029/030 actually built is authentication
  SEMANTICS — fingerprint pinning, refusal of unmatched certificates,
  `auth_match: :all` extras, the rpsr/1 preamble — and a TLS scanner
  cannot see any of it. `test/integration/secure_ingress_*.exs` covers
  that, and tlsfuzzer is the tool for abusing the handshake itself.

  ## Why the ingress suite does not run testssl's HTTP checks

  Every HTTP probe testssl sends is `GET / Host: localhost:8888` — a
  forward-proxy request naming the proxy itself. Unauthenticated it earns
  a 407 (and one `AuthRateLimiter` failure); authenticated it is refused
  by `SelfLoopGuard`. Grading those response headers would grade
  the proxy's own error page, so `-h` is off for `:ingress` and on for
  `:reverse`, where a site actually forwards to `OkUpstream`.

  ## Trust anchors

  Both endpoints serve throwaway certificates, so an out-of-the-box scan
  reports a permanently failed chain of trust that says nothing. Each
  target therefore hands testssl a trust anchor with `--add-ca`:

    * `:reverse` — the ROOT of a two-level CA minted for the run. The
      site's uploaded `chain_pem` is the INTERMEDIATE, so the leaf does
      not verify on its own: a good chain proves the listener actually
      served the intermediate it was given (`SiteCache` concatenates
      `chain_pem` onto the leaf). A one-level CA would prove nothing here.
    * `:ingress` — the endpoint certificate itself, read off the listener
      during preflight. This is tautological — it only says the endpoint
      serves what it serves — but it removes a permanent CRITICAL that
      would otherwise drown the matrix. The certificate checks that still
      carry information (key size, signature algorithm, lifetime, SAN
      match, revocation URIs) remain live, and two of them fail today.

  Findings that are red for a reason other than the listener's
  configuration are listed in `attributions/1` and marked `[fixture]` or
  `[scanner]` in their detail. They still FAIL — reclassifying them would
  hide the day one of them changes, which is the only interesting thing
  they can do.

  ## Run validity

  A dropped probe does not look like an error to testssl, it looks like a
  finding ("TLS 1.2: not offered"), and the diff would faithfully report
  it as a regression. Docker Desktop drops connections to the host often
  enough for this to be real, so every run is checked against control
  findings (`TestsslReport.validity_problems/1`) and reported as an ERROR
  rather than recorded as a matrix when they disagree with reality.

  This module runs in the RUNNER's BEAM (`mix run --no-start`, see
  `conformance/suites/testssl-*.exs`), not in the proxy's.
  """

  alias AlterneraProxy.Conformance.Fixtures
  alias AlterneraProxy.Conformance.OkUpstream
  alias AlterneraProxy.Conformance.TestsslReport
  alias AlterneraProxy.Conformance.Waivers

  require Logger

  @docker_image "ghcr.io/testssl/testssl.sh:3.2"
  @docker_hostname "host.docker.internal"

  # The name the scan uses in SNI and in certificate name checks, unless
  # `TESTSSL_SCAN_HOSTNAME` says otherwise. Both endpoints' generated
  # certificates cover `localhost`; the ADDRESS is supplied separately with
  # `--ip`, which is why a docker run can reach the host gateway without
  # turning every certificate-name check red. An ingress serving an
  # operator-provided certificate (SECURE_INGRESS_CERTFILE — e.g. the
  # front's Let's Encrypt cert) needs the scan to say THAT name, or
  # `cert_trust` is red for the runner's choice, not the listener's.
  @default_scan_hostname "localhost"

  # The one waiver whose precondition the runner can observe: N8 is about
  # the endpoint's SELF-SIGNED leaf being the trust anchor. When the
  # ingress serves a CA-issued certificate no anchor is passed at all, the
  # chain verifies (or not) against testssl's own bundles, and the case is
  # real again — so the waiver is not applied. See `ingress_fixtures/4`.
  @anchor_waiver "serverDefaults/cert_chain_of_trust"

  # A default scan of one endpoint took 93 s and 264 handshakes when this
  # was built. 20 minutes is generous room for a slower box or a wider
  # selection, and well under the Observatory worker's 70-minute timeout.
  @default_timeout_ms 20 * 60 * 1_000

  # testssl probes serially, so per-connection timeouts dominate a bad
  # run; 5 s keeps a wedged probe cheap.
  @connect_timeout_s 5

  # Section → the flag that runs it. The selection unit for this suite is
  # the SECTION, because testssl cannot run a subset of one: a post-filter
  # would record cases as "not run" that were in fact run, which is
  # exactly what `selection` exists to prevent.
  @section_flags %{
    "protocols" => ["-p"],
    "ciphers" => ["-s"],
    "serverPreferences" => ["-P"],
    "fs" => ["-f"],
    "serverDefaults" => ["-S"],
    "headerResponse" => ["-h"],
    "vulnerabilities" => ["-U"],
    "browserSimulations" => ["-c"],
    # Not in either default set: expensive or noisy.
    "cipherTests" => ["-E"],
    "grease" => ["-g"],
    "rating" => ["--rating"]
  }

  @ingress_sections ~w(protocols ciphers serverPreferences fs serverDefaults
                       vulnerabilities browserSimulations)

  @reverse_sections ~w(protocols ciphers serverPreferences fs serverDefaults
                       headerResponse vulnerabilities browserSimulations)

  # Findings that are red for a reason that is NOT the listener's
  # configuration. They still fail; the label is what makes the first
  # baseline triageable instead of a wall of unexplained red.
  #
  # `:fixture` — true of the run's own throwaway certificate and always
  # will be: a locally minted certificate carries no CRL or OCSP URI.
  #
  # `:scanner` — testssl is wrong. **No finding carries this label today**,
  # and the reason is worth keeping: `FS_KEMs` did, twice, and was wrong
  # the first time. From 2026-08-22 it was labelled `[scanner]` on
  # evidence gathered against the HOST BEAM (OpenSSL 3.5, ML-KEM present)
  # while the proxy ran in a container with OpenSSL 3.0 and no KEMs at
  # all — a real gap wearing a "the tool is wrong" label for two days
  # (F28). The gap is fixed, the label became true, and the case then
  # graduated to a WAIVER (N10) because it can never be green without
  # making the proxy worse — see `Conformance.Waivers`, which carries the
  # measurements. A label explains a red; a waiver is for a red that
  # cannot go away. Before adding anything here, reproduce the claim
  # inside the process the scanner is scanning.
  @attributions %{
    ingress: %{
      "cert_revocation" => :fixture,
      "cert_crlDistributionPoints" => :fixture,
      "cert_ocspURL" => :fixture
    },
    reverse: %{
      "cert_revocation" => :fixture,
      "cert_crlDistributionPoints" => :fixture,
      "cert_ocspURL" => :fixture,
      # Both are the run's own upstream talking, not the listener:
      # OkUpstream sends no HSTS header and Bandit compresses its
      # responses. They say nothing about the proxy's TLS configuration.
      "HSTS" => :fixture,
      "BREACH" => :fixture
    }
  }

  # testssl's hard failure exits (`ERR_*` in its source). Anything below
  # 242 means it ran and wrote findings.
  @exit_errors %{
    242 => "a child process was killed (ERR_CHILD)",
    244 => "a resource could not be read (ERR_RESOURCE)",
    245 => "testssl ended in a state it could not explain (ERR_CLUELESS)",
    246 => "could not connect to the target (ERR_CONNECT)",
    247 => "DNS resolution failed (ERR_DNSLOOKUP)",
    248 => "a helper client failed (ERR_OTHERCLIENT)",
    249 => "the DNS lookup binary failed (ERR_DNSBIN)",
    250 => "the openssl binary is unusable (ERR_OSSLBIN)",
    251 => "an unsupported feature was requested (ERR_NOSUPPORT)",
    252 => "an input file could not be parsed (ERR_FNAMEPARSE)",
    253 => "an output file could not be created (ERR_FCREATE)",
    254 => "the command line was rejected (ERR_CMDLINE)",
    255 => "the bash version is too old (ERR_BASH)"
  }

  @type target :: :ingress | :reverse

  @type opts :: [
          target: target(),
          api_base_url: String.t(),
          api_key: String.t(),
          tenant_id: String.t(),
          proxy_port: pos_integer(),
          reverse_tls_port: pos_integer(),
          reports_dir: Path.t(),
          cases: [String.t()],
          exclude_cases: [String.t()],
          testssl: String.t() | nil,
          docker_image: String.t() | nil,
          timeout_ms: pos_integer(),
          log: (String.t() -> any())
        ]

  @doc "Suite id for a target, as registered in `AlterneraProxy.Conformance`."
  @spec suite_id(target()) :: String.t()
  def suite_id(:ingress), do: "testssl-ingress"
  def suite_id(:reverse), do: "testssl-reverse"

  @doc "Sections a full run of this target executes, in testssl's order."
  @spec default_sections(target()) :: [String.t()]
  def default_sections(:ingress), do: @ingress_sections
  def default_sections(:reverse), do: @reverse_sections

  @doc """
  Findings whose red is not the listener's configuration, mapped to why.
  See `@attributions` for the evidence behind each one.
  """
  @spec attributions(target()) :: %{String.t() => :fixture | :scanner}
  def attributions(target), do: Map.fetch!(@attributions, target)

  @doc "Every selectable section name, for error messages and docs."
  @spec known_sections() :: [String.t()]
  def known_sections, do: @section_flags |> Map.keys() |> Enum.sort()

  @doc """
  Builds `run/1` options from the runner environment.

  The `:ingress` target needs NO dashboard credentials: it creates no
  fixtures, so `TEST_API_KEY` and `TEST_TENANT_ID` are only required for
  `:reverse`. That makes it the first conformance suite that can run
  against a bare proxy port.
  """
  @spec opts_from_env(target(), keyword()) :: {:ok, opts()} | {:error, String.t()}
  def opts_from_env(target, extra \\ []) do
    with {:ok, api} <- api_opts(target) do
      {:ok,
       Keyword.merge(
         api ++
           [
             target: target,
             proxy_port: env_integer("PROXY_PORT", 8888),
             reverse_tls_port: env_integer("CONFORMANCE_REVERSE_TLS_PORT", 8443),
             reports_dir: env("CONFORMANCE_REPORTS_DIR", "conformance/reports"),
             cases: env_patterns("CONFORMANCE_CASES"),
             exclude_cases: env_patterns("CONFORMANCE_EXCLUDE_CASES"),
             testssl: System.get_env("TESTSSL"),
             scan_hostname: env("TESTSSL_SCAN_HOSTNAME", @default_scan_hostname),
             docker_image: System.get_env("TESTSSL_IMAGE"),
             timeout_ms: env_integer("TESTSSL_TIMEOUT_MS", @default_timeout_ms)
           ],
         extra
       )}
    end
  end

  defp api_opts(:ingress), do: {:ok, []}

  defp api_opts(:reverse) do
    with {:ok, api_key} <- env_api_key(),
         {:ok, tenant_id} <- env_tenant_id() do
      {:ok, [api_base_url: env_api_base_url(), api_key: api_key, tenant_id: tenant_id]}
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
      {value, ""} when value > 0 -> value
      _ -> default
    end
  end

  defp env_patterns(name) do
    name |> env("") |> String.split([",", " "], trim: true)
  end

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

  @doc """
  Runs the suite. Returns `{:ok, report}` when testssl executed
  (regardless of how many findings failed) and `{:error, reason}` when it
  could not run or the run could not be believed. In both cases the JSON
  report is written to `opts[:reports_dir]`; on error it carries
  `"status" => "error"` so the Observatory run is marked `:error`, not
  `:failed`.
  """
  @spec run(opts()) :: {:ok, map()} | {:error, String.t()}
  def run(opts) do
    log = Keyword.get(opts, :log, &IO.puts/1)
    target = Keyword.fetch!(opts, :target)
    suite = suite_id(target)
    started_at = DateTime.utc_now()
    reports_dir = Keyword.fetch!(opts, :reports_dir)
    stamp = Calendar.strftime(started_at, "%Y%m%d_%H%M%S")
    File.mkdir_p!(reports_dir)

    paths = paths(reports_dir, suite, stamp)
    File.mkdir_p!(paths.work)

    base = %{
      "schema" => 1,
      "suite" => suite,
      "started_at" => DateTime.to_iso8601(started_at),
      "selection" => selection(opts),
      "target" => %{"host" => scan_hostname(opts), "port" => port(opts)},
      "artifacts" => %{"testssl_json" => paths.raw, "log" => paths.log}
    }

    result =
      with {:ok, runner} <- resolve_runner(opts),
           :ok <- check_listener(opts),
           {:ok, cases, document, _output, meta} <- with_fixtures(opts, runner, paths, log) do
        summary = TestsslReport.summary(cases)

        {:ok,
         Map.merge(base, %{
           "status" => "completed",
           "error" => nil,
           "runner" => runner_description(runner),
           "finished_at" => DateTime.to_iso8601(DateTime.utc_now()),
           "total" => summary.total,
           "passed" => summary.passed,
           "failed" => summary.failed,
           "skipped" => summary.skipped,
           "observations" =>
             cases
             |> TestsslReport.observations(document)
             |> Map.merge(meta)
             |> Map.put("sections_requested", sections(opts, target)),
           "cases" => Enum.map(cases, &case_to_json/1)
         })}
      else
        {:error, reason} ->
          message = to_message(reason)
          Logger.error("[Conformance.#{suite}] #{message}")

          {:error, message,
           Map.merge(base, %{
             "status" => "error",
             "error" => message,
             "runner" => nil,
             "finished_at" => DateTime.to_iso8601(DateTime.utc_now()),
             "total" => 0,
             "passed" => 0,
             "failed" => 0,
             "skipped" => 0,
             "cases" => []
           })}
      end

    write_report(result, paths, suite, log)
  end

  defp write_report({:ok, report}, paths, suite, log) do
    File.write!(paths.json, Jason.encode!(report, pretty: true))
    log.("[#{suite}] report written to #{paths.json}")
    {:ok, Map.put(report, "report_path", paths.json)}
  end

  defp write_report({:error, message, report}, paths, suite, log) do
    File.write!(paths.json, Jason.encode!(report, pretty: true))
    log.("[#{suite}] ERROR: #{message}")
    log.("[#{suite}] report written to #{paths.json}")
    {:error, message}
  end

  defp paths(reports_dir, suite, stamp) do
    work = Path.join(reports_dir, "#{suite}_#{stamp}")

    %{
      json: Path.join(reports_dir, "conformance_#{suite}_#{stamp}.json"),
      log: Path.join(reports_dir, "conformance_#{suite}_#{stamp}.log"),
      work: work,
      raw: Path.join(work, "testssl.json"),
      anchor: Path.join(work, "trust_anchor.pem"),
      stamp: stamp
    }
  end

  defp port(opts) do
    case Keyword.fetch!(opts, :target) do
      :ingress -> Keyword.fetch!(opts, :proxy_port)
      :reverse -> Keyword.fetch!(opts, :reverse_tls_port)
    end
  end

  @doc false
  # `[]` on both sides means "this suite's default section set", which is
  # unambiguous because the diff only ever compares runs of the SAME
  # suite. A narrowed run records the sections it asked for, so it is
  # compared only against equally narrowed runs.
  def selection(opts) do
    %{
      "cases" => opts |> Keyword.get(:cases, []) |> Enum.sort(),
      "exclude" => opts |> Keyword.get(:exclude_cases, []) |> Enum.sort()
    }
  end

  @doc false
  # Sections this run executes: the default set for the target, or the
  # operator's own list, minus exclusions. Order follows testssl's.
  def sections(opts, target) do
    requested =
      case Keyword.get(opts, :cases, []) do
        [] -> default_sections(target)
        ["*"] -> default_sections(target)
        sections -> sections
      end

    excluded = Keyword.get(opts, :exclude_cases, [])

    @section_flags
    |> Map.keys()
    |> Enum.filter(&(&1 in requested and &1 not in excluded))
    |> Enum.sort_by(&Enum.find_index(section_order(), fn s -> s == &1 end))
  end

  defp section_order do
    ~w(pretest singleCipher protocols grease ciphers serverPreferences fs
       serverDefaults headerResponse vulnerabilities cipherTests
       browserSimulations rating)
  end

  @doc false
  def unknown_sections(opts) do
    (Keyword.get(opts, :cases, []) ++ Keyword.get(opts, :exclude_cases, []))
    |> Enum.reject(&(&1 == "*" or Map.has_key?(@section_flags, &1)))
    |> Enum.uniq()
  end

  # ── Runner resolution ────────────────────────────────────────────────

  @doc false
  def resolve_runner(opts) do
    explicit = Keyword.get(opts, :testssl)
    image = Keyword.get(opts, :docker_image) || @docker_image

    cond do
      is_binary(explicit) and explicit != "" ->
        {:ok, {:binary, explicit}}

      path = System.find_executable("testssl.sh") ->
        {:ok, {:binary, path}}

      System.find_executable("docker") ->
        {:ok, {:docker, image}}

      true ->
        {:error,
         "no testssl.sh runner: install it (the runner bundle bakes it in), set " <>
           "TESTSSL=/path/to/testssl.sh, or have docker available for " <>
           "#{image}"}
    end
  end

  defp runner_description({:binary, path}), do: path
  defp runner_description({:docker, image}), do: "docker #{image}"

  # ── Preflight ────────────────────────────────────────────────────────

  # Doubles as the trust-anchor fetch for :ingress — the endpoint
  # certificate is read straight off the listener, so the suite needs no
  # certificate fixture and no API call at all.
  defp check_listener(opts) do
    port = port(opts)

    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 2_000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        :ok

      {:error, reason} ->
        {:error, listener_unreachable(opts, port, reason)}
    end
  end

  defp listener_unreachable(opts, port, reason) do
    case Keyword.fetch!(opts, :target) do
      :ingress ->
        "the proxy port is not reachable on 127.0.0.1:#{port} (#{inspect(reason)}) — " <>
          "set PROXY_PORT if the proxy listens elsewhere"

      :reverse ->
        "the reverse TLS listener is not reachable on 127.0.0.1:#{port} " <>
          "(#{inspect(reason)}) — start the target with ALTERNERA_REVERSE_PROXY_ENABLED=true or set " <>
          "CONFORMANCE_REVERSE_TLS_PORT"
    end
  end

  @doc """
  Reads the certificate an endpoint serves, PEM-encoded.

  Used as the `:ingress` trust anchor: the endpoint certificate is minted
  at boot by `SSL.EndpointCertificateProvisioner` and cannot be replaced
  per run, so trusting it is the only way to stop a permanent CRITICAL
  from dominating the matrix.
  """
  @spec fetch_endpoint_certificate(pos_integer(), String.t() | nil) ::
          {:ok, String.t()} | {:error, String.t()}
  def fetch_endpoint_certificate(port, sni \\ nil) do
    connect_opts =
      [verify: :verify_none, active: false] ++
        if(sni, do: [server_name_indication: String.to_charlist(sni)], else: [])

    case :ssl.connect(~c"127.0.0.1", port, connect_opts, 5_000) do
      {:ok, socket} ->
        result =
          case :ssl.peercert(socket) do
            {:ok, der} ->
              {:ok, :public_key.pem_encode([{:Certificate, der, :not_encrypted}])}

            {:error, reason} ->
              {:error, "the endpoint on :#{port} served no certificate (#{inspect(reason)})"}
          end

        :ssl.close(socket)
        result

      {:error, reason} ->
        {:error,
         "TLS handshake with 127.0.0.1:#{port} failed (#{inspect(reason)}) — " <>
           "is TLS enabled on this listener?"}
    end
  end

  # ── Fixtures ─────────────────────────────────────────────────────────

  # :ingress creates NOTHING. No tenant flag, no site, no certificate, no
  # JSON:API call — the endpoint is already there and already serves TLS
  # (`provision_endpoint_cert: true` by default). This is deliberate and
  # is why the suite declares no dashboard requirement.
  defp with_fixtures(opts, runner, paths, log) do
    case Keyword.fetch!(opts, :target) do
      :ingress -> ingress_fixtures(opts, runner, paths, log)
      :reverse -> reverse_fixtures(opts, runner, paths, log)
    end
  end

  defp ingress_fixtures(opts, runner, paths, log) do
    with {:ok, anchor_pem} <-
           fetch_endpoint_certificate(Keyword.fetch!(opts, :proxy_port), scan_hostname(opts)) do
      if self_signed?(anchor_pem) do
        log.("[testssl-ingress] read the endpoint certificate to use as the scan's trust anchor")
        File.write!(paths.anchor, anchor_pem)
        execute(Keyword.put(opts, :trust_anchor, :written), runner, paths, log)
      else
        # An operator-provided, CA-issued certificate: let testssl judge the
        # chain against its own root bundles like any public server, and do
        # not waive the outcome (N8 is about the self-signed anchor).
        log.(
          "[testssl-ingress] the endpoint certificate is CA-issued — no trust anchor passed, " <>
            "the chain check runs against testssl's bundles and #{@anchor_waiver} is NOT waived"
        )

        execute(Keyword.put(opts, :trust_anchor, :none), runner, paths, log)
      end
    end
  end

  @doc "Whether a PEM certificate is self-signed (issuer == subject, self-verifying)."
  @spec self_signed?(String.t()) :: boolean()
  def self_signed?(pem) do
    case :public_key.pem_decode(pem) do
      [{:Certificate, der, :not_encrypted} | _] -> :public_key.pkix_is_self_signed(der)
      _ -> false
    end
  end

  # An IP literal cannot be scanned at the reverse door, and failing here is
  # the whole point: OpenSSL sends NO SNI for an IP target, so `SiteCache`
  # matches nothing and `ReverseProxy.Listener` cancels the handshake by
  # design (FR-004 — no certificate is ever served for unknown SNI). Naming
  # the address in the certificate does not help; a dNSName SAN is not what
  # the listener matches on, and there is no SNI to match at all. Without
  # this guard the run reproduces F31's symptom exactly — eight seconds and
  # "doesn't seem to be a TLS/SSL enabled server" — with nothing to say why.
  defp reverse_fixtures(opts, runner, paths, log) do
    suite = suite_id(:reverse)

    if ip_literal?(scan_hostname(opts)) do
      {:error,
       "TESTSSL_SCAN_HOSTNAME is the IP literal `#{scan_hostname(opts)}` — the reverse " <>
         "listener serves a certificate only for a matched SNI, and a scan of an IP " <>
         "sends none, so every handshake is cancelled and the port reads as plaintext. " <>
         "Set TESTSSL_SCAN_HOSTNAME to a DNS name that resolves to this host (add it to " <>
         "/etc/hosts if need be), or scan the ingress target instead."}
    else
      do_reverse_fixtures(opts, runner, paths, log, suite)
    end
  end

  defp ip_literal?(host) do
    match?({:ok, _}, host |> to_charlist() |> :inet.parse_address())
  end

  defp do_reverse_fixtures(opts, runner, paths, log, suite) do
    api =
      Fixtures.new(
        api_base_url: Keyword.fetch!(opts, :api_base_url),
        api_key: Keyword.fetch!(opts, :api_key),
        tenant_id: Keyword.fetch!(opts, :tenant_id),
        tag: suite
      )

    Fixtures.with_reverse_proxy_enabled(api, log, fn ->
      case OkUpstream.start_link() do
        {:ok, pid, upstream_port} ->
          log.("[#{suite}] OK upstream listening on 127.0.0.1:#{upstream_port}")

          try do
            # One list, used for both the certificate and the site: a name in
            # one but not the other is F31 all over again.
            names = fixture_hostnames(opts)

            Fixtures.with_ca_signed_certificate(api, log, names, fn {cert_id, ca_pem} ->
              File.write!(paths.anchor, ca_pem)

              Fixtures.with_site(
                api,
                log,
                names,
                %{
                  upstream_scheme: "http",
                  upstream_host: "127.0.0.1",
                  upstream_port: upstream_port,
                  host_header_policy: "preserve",
                  # Without this the site exists but serves nothing: the
                  # listener matches the SNI, finds no certificate and
                  # cancels the handshake, and testssl concludes the port
                  # is not TLS at all.
                  server_certificate_id: cert_id
                },
                fn _site_id ->
                  # SiteCache refresh is synchronous with the write on the
                  # serving node; a small settle margin for good measure.
                  Process.sleep(300)
                  execute(opts, runner, paths, log)
                end
              )
            end)
          after
            OkUpstream.stop(pid)
          end

        {:error, reason} ->
          {:error, "could not start the OK upstream: #{inspect(reason)}"}
      end
    end)
  end

  @doc false
  # The name the scan will actually put in SNI, first — then `localhost` for
  # a native runner and `host.docker.internal` so a containerized scan
  # matches too. First place wins twice: it is the leaf's CN (the rest are
  # SANs), so the certificate is named for the endpoint being scanned.
  #
  # Leaving the scanned name out is what made both 2026-08-25 scheduled
  # runs die in eight seconds with "172.17.0.1:8443 doesn't seem to be a
  # TLS/SSL enabled server" (CONFORMANCE_FINDINGS.md F31). The site existed
  # under two names the scan never sent, the listener matched no SNI and
  # cancelled every handshake — which is indistinguishable, on the wire,
  # from a plaintext port. Same failure as a site with no certificate (see
  # `server_certificate_id` above), reached one step earlier.
  def fixture_hostnames(opts) do
    Enum.uniq([scan_hostname(opts), @default_scan_hostname, @docker_hostname])
  end

  # ── Execution ────────────────────────────────────────────────────────

  defp execute(opts, runner, paths, log) do
    target = Keyword.fetch!(opts, :target)
    suite = suite_id(target)

    case unknown_sections(opts) do
      [] -> do_execute(opts, runner, paths, log, target, suite)
      unknown -> {:error, unknown_section_message(unknown)}
    end
  end

  defp unknown_section_message(unknown) do
    "unknown section(s) #{Enum.join(unknown, " ")} — this suite selects by testssl SECTION, " <>
      "one of: #{Enum.join(known_sections(), " ")}"
  end

  defp do_execute(opts, runner, paths, log, target, suite) do
    sections = sections(opts, target)

    if sections == [] do
      {:error, "the selection excludes every section — nothing to run"}
    else
      with {:ok, ip} <- resolve_scan_ip(runner, log) do
        args = scan_args(opts, runner, paths, sections, ip)

        log.("[#{suite}] runner=#{runner_description(runner)} target=#{scan_uri(opts)} (#{ip})")
        log.("[#{suite}] sections: #{Enum.join(sections, " ")}")

        {output, status} = run_scan(runner, args, paths, timeout_ms(opts), log)
        File.write!(paths.log, output)

        collect(opts, paths, output, status, target, suite, log)
      end
    end
  end

  # The scan connects to this ADDRESS but keeps `localhost` as the name
  # for SNI and certificate checks. Without that split a containerized run
  # would scan `host.docker.internal`, which no served certificate covers,
  # and every name check would be red for a reason that is purely about
  # where the scanner runs.
  defp resolve_scan_ip({:binary, _path}, _log), do: {:ok, "127.0.0.1"}

  defp resolve_scan_ip({:docker, image}, log) do
    args =
      ["run", "--rm"] ++
        host_gateway_args() ++ ["--entrypoint", "getent", image, "hosts", @docker_hostname]

    case System.cmd("docker", args, stderr_to_stdout: true) do
      {output, 0} ->
        case output |> String.split(~r/\s+/, trim: true) do
          [ip | _] ->
            {:ok, ip}

          [] ->
            {:error, "could not resolve #{@docker_hostname} from inside the container"}
        end

      {output, status} ->
        log.("[testssl] getent #{@docker_hostname} failed (#{status}): #{brief(output)}")

        {:error,
         "could not resolve #{@docker_hostname} from inside a container (#{status}) — " <>
           "docker cannot reach the host, so the scan would have nothing to connect to"}
    end
  end

  defp host_gateway_args do
    case :os.type() do
      {:unix, :linux} -> ["--add-host=#{@docker_hostname}:host-gateway"]
      _ -> []
    end
  end

  @doc false
  # The full testssl command line, minus the executable itself.
  #
  # No `--severity`: it filters what reaches the output FILE, and the
  # matrix wants every finding including the `OK` ones — a check that
  # passes is a case that passes, and dropping it would make the totals
  # move whenever a finding improved.
  def scan_args(opts, runner, paths, sections, ip) do
    section_flags = Enum.flat_map(sections, &Map.fetch!(@section_flags, &1))

    [
      "--warnings",
      "batch",
      "--quiet",
      "--color",
      "0",
      # `localhost` needs no resolver, and skipping DNS also skips the CAA
      # and PTR lookups, which would otherwise be permanent noise.
      "--nodns",
      "none",
      "--connect-timeout",
      to_string(@connect_timeout_s),
      "--openssl-timeout",
      to_string(@connect_timeout_s)
    ] ++
      anchor_args(opts, runner, paths) ++
      ["--jsonfile-pretty", in_runner(runner, paths, :raw)] ++
      section_flags ++
      ["--ip", ip, scan_uri(opts)]
  end

  # `:trust_anchor` is `:written` unless the ingress fixture found a
  # CA-issued certificate (`:none`); the reverse suite always writes its
  # run-minted root.
  defp anchor_args(opts, runner, paths) do
    case Keyword.get(opts, :trust_anchor, :written) do
      :written -> ["--add-ca", in_runner(runner, paths, :anchor)]
      :none -> []
    end
  end

  # Where a work-dir file is visible to the runner: under the bind mount
  # for docker, at its real path for a local binary.
  defp in_runner({:docker, _image}, _paths, :anchor), do: "/work/trust_anchor.pem"
  defp in_runner({:docker, _image}, _paths, :raw), do: "/work/testssl.json"
  defp in_runner({:binary, _path}, paths, key), do: Path.expand(Map.fetch!(paths, key))

  @doc false
  def scan_uri(opts), do: "#{scan_hostname(opts)}:#{port(opts)}"

  @doc "The hostname the scan names (SNI + certificate name checks)."
  @spec scan_hostname(keyword()) :: String.t()
  def scan_hostname(opts), do: Keyword.get(opts, :scan_hostname) || @default_scan_hostname

  defp timeout_ms(opts), do: Keyword.get(opts, :timeout_ms) || @default_timeout_ms

  # ── Report collection ────────────────────────────────────────────────

  defp collect(opts, paths, output, status, target, suite, log) do
    if File.exists?(paths.raw) do
      case TestsslReport.decode(File.read!(paths.raw)) do
        {:ok, document, repaired?} ->
          interpret(opts, document, repaired?, output, status, target, suite, log)

        {:error, reason} ->
          {:error, "#{reason} (testssl exited #{inspect(status)}; see #{paths.log})"}
      end
    else
      {:error, no_report_message(status, output, paths)}
    end
  end

  defp interpret(opts, document, repaired?, output, status, target, suite, log) do
    with {:ok, cases} <-
           TestsslReport.parse(document, attributions: attributions(target)) do
      problems = TestsslReport.validity_problems(cases, sections(opts, target))

      cond do
        cases == [] ->
          {:error,
           "testssl wrote a report with no findings (exit #{inspect(status)}) — " <>
             "see the .log artifact"}

        problems != [] ->
          {:error,
           "the run cannot be believed: #{Enum.join(problems, "; ")}. A dropped probe is " <>
             "recorded by testssl as a finding, so this run is reported as an error rather " <>
             "than diffed as a regression. Re-run it."}

        true ->
          # After `validity_problems/1`: a waiver must never be able to hide a
          # run that cannot be believed.
          cases = waive(cases, suite, opts, log)
          summary = TestsslReport.summary(cases)

          log.(
            "[#{suite}] #{summary.total} findings: #{summary.passed} passed, " <>
              "#{summary.failed} failed, #{summary.skipped} skipped"
          )

          maybe_log_exit(status, suite, log)
          maybe_log_truncation(repaired?, suite, log)

          {:ok, cases, document, output, meta(opts, repaired?, status)}
      end
    end
  end

  # The register is `AlterneraProxy.Conformance.Waivers` — what qualifies, the
  # long-form reasons, and the deliberate reds that are pointedly NOT waived.
  # Same shape as the h2spec and probe runners: the case stays in the run
  # and in the totals, as a `skip` carrying its reason.
  defp waive(cases, suite, opts, log) do
    waivers =
      case Keyword.get(opts, :trust_anchor, :written) do
        :written -> Waivers.for_suite(suite)
        :none -> Map.delete(Waivers.for_suite(suite), @anchor_waiver)
      end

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

  defp meta(_opts, repaired?, status) do
    %{
      "truncated" => repaired?,
      "testssl_exit" => if(status == :timeout, do: "timeout", else: status)
    }
  end

  defp maybe_log_truncation(false, _suite, _log), do: :ok

  defp maybe_log_truncation(true, suite, log) do
    log.(
      "[#{suite}] NOTE: testssl's report was incomplete and had to be closed — the scan did " <>
        "not finish, so these findings are only the checks it reached"
    )
  end

  defp maybe_log_exit(0, _suite, _log), do: :ok

  defp maybe_log_exit(:timeout, suite, log) do
    log.("[#{suite}] NOTE: the scan timed out; the findings below are what it had written")
  end

  defp maybe_log_exit(status, suite, log) when is_integer(status) do
    case Map.get(@exit_errors, status) do
      nil ->
        log.(
          "[#{suite}] note: testssl exited #{status} (it reports the number of ambiguous " <>
            "results this way) but wrote a usable report"
        )

      description ->
        log.("[#{suite}] NOTE: testssl exited #{status}: #{description}")
    end
  end

  defp no_report_message(status, output, paths) do
    reason =
      case status do
        :timeout -> "it timed out"
        code when is_integer(code) -> Map.get(@exit_errors, code) || "it exited #{code}"
      end

    last =
      output
      |> String.split("\n", trim: true)
      |> Enum.reverse()
      |> Enum.find(&(String.trim(&1) != ""))

    "testssl wrote no report — #{reason}" <>
      if(last, do: "; it last said: #{String.trim(last)}", else: "") <>
      " — its console output is in #{paths.log}"
  end

  # ── Execution with streaming output and a hard timeout ───────────────

  defp run_scan({:binary, path}, args, _paths, timeout_ms, log) do
    run_command(path, args, timeout_ms, log, nil)
  end

  defp run_scan({:docker, image}, args, paths, timeout_ms, log) do
    container = "alternera-testssl-#{paths.stamp}-#{System.unique_integer([:positive])}"

    docker_args =
      ["run", "--rm", "--name", container] ++
        [
          "-v",
          "#{AlterneraProxy.Conformance.docker_mount_path(paths.work)}:/work",
          "--workdir",
          "/work"
        ] ++
        host_gateway_args() ++ [image] ++ args

    run_command(System.find_executable("docker"), docker_args, timeout_ms, log, container)
  end

  # `System.cmd/3` would hold the whole scan in silence; testssl prints a
  # line per check and an operator watching a run needs to see them.
  defp run_command(executable, args, timeout_ms, log, container) do
    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :hide,
        args: args
      ])

    deadline = System.monotonic_time(:millisecond) + timeout_ms

    stream(port, %{container: container, deadline: deadline, timeout_ms: timeout_ms}, log, [], "")
  end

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
        log.("[testssl] timed out after #{div(run.timeout_ms, 60_000)} min — stopping the scan")

        # testssl appends findings as it goes, so the partial report on
        # disk is worth keeping; killing the container is only about not
        # leaving it running.
        if run.container do
          System.cmd("docker", ["kill", run.container], stderr_to_stdout: true)
        end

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

  defp brief(output), do: String.slice(output, 0, 300)

  defp to_message(reason) when is_binary(reason), do: reason
  defp to_message(reason), do: inspect(reason)
end
