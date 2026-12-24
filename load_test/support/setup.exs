# Load test configuration
# This file is loaded via Code.require_file from the main load_test.exs
# (AFTER Mix.install, so Mint/Jason are available here).

defmodule LoadTest.Setup do
  @moduledoc """
  Configuration and identity plumbing for load testing.

  Four identity modes (FR-051/FR-054, feature 027; `:cert` added for 029),
  selected via TEST_AUTH_MODE:

    * `:ip` (default) — source-IP identity: every proxy-bound (and direct)
      connection binds to 127.0.0.4 so the proxy attributes traffic to the
      Load Test tenant by source IP.
    * `:basic` (TEST_AUTH_MODE=basic) — portable identity: no source binding
      at all. At startup `provision!/0` mints a basic-auth Client via the
      test-mode API and every proxy-bound request/CONNECT carries a
      `proxy-authorization` header. Credentials live only in memory
      (:persistent_term), never on disk (FR-055).
    * `:cert` (TEST_AUTH_MODE=cert) — client-certificate identity for the
      secure forward proxy (029): no source binding, no credentials header.
      `provision!/0` generates an RSA keypair **in this process**, registers
      only the public certificate with the Load Test tenant, and presents it
      on the TLS handshake to the proxy port. The private key never leaves
      memory and is never written anywhere (same discipline as FR-055).
    * `:none` (TEST_AUTH_MODE=none) — no identity of our own: no source
      binding, no credentials header, nothing provisioned. Something in front
      of the proxy authenticates on this run's behalf, typically the
      companion tunnel relaying a local plaintext port to the secure ingress
      over mTLS — the tunnel's client certificate is the identity the proxy
      sees. (Do not confuse this with the ingress mode of the same name
      below; the two axes are independent, though a tunnel run is usually
      `:none` on both — plaintext to the tunnel, no identity of our own.)

  Orthogonal to identity is the **proxy ingress mode** — how this run reaches
  the proxy port itself, set by `configure_proxy_ingress/1` from the runner's
  protocol name:

    * `:none` (default) — plaintext to the proxy, what every pre-029 protocol
      does.
    * `:tls` — TLS to the proxy, no client certificate.
    * `:mtls` — TLS to the proxy with the `:cert`-mode client certificate.

  Ingress mode and identity mode are separate axes on purpose: `tls_proxy_http`
  keeps source-IP identity so its delta against plain `http` is *only* the TLS
  cost, while `mtls_proxy_http` swaps in certificate identity so its delta
  against `tls_proxy_http` is *only* the client-cert cost.

  The actual tenant/user setup is done via the test-mode API by
  run_load_test.sh because it requires the Phoenix application context.
  """

  @tenant_name "Load Test"
  @client_display_name "Load Test User"
  @load_test_ip "127.0.0.4"
  @load_test_ip_tuple {127, 0, 0, 4}
  @credentials_key {:load_test_setup, :proxy_credentials}
  @client_cert_key {:load_test_setup, :proxy_client_cert}
  @client_cert_common_name "Load Test Client"
  @ingress_key {:load_test_setup, :proxy_ingress}
  @reverse_key {:load_test_setup, :reverse_site}
  @profile_key {:load_test_setup, :pipeline_profile}
  @abort_key {:load_test_setup, :abort_ratio}
  @slow_reader_key {:load_test_setup, :slow_reader_ms}
  @tunnel_mode_key {:load_test_setup, :expected_tunnel_mode}
  # setup.exs lives at load_test/support/ — project root is two levels up.
  @project_root Path.expand("../..", __DIR__)

  def tenant_name, do: @tenant_name
  def client_display_name, do: @client_display_name
  def load_test_ip, do: @load_test_ip

  @doc """
  Identity mode for this run: `:basic` when TEST_AUTH_MODE=basic, `:cert`
  when TEST_AUTH_MODE=cert, `:none` when TEST_AUTH_MODE=none, else `:ip`.
  """
  def auth_mode do
    case System.get_env("TEST_AUTH_MODE") do
      "basic" -> :basic
      "cert" -> :cert
      "none" -> :none
      _ -> :ip
    end
  end

  @doc """
  Source-IP identity bind tuple. The basic-auth, client-cert and none
  identity modes have no source-IP identity, so this returns nil — callers
  building socket options must use `bind_opts/0` (which omits the bind
  entirely).

  Cert mode deliberately does NOT bind: binding to the Load Test tenant's IP
  would let source-IP auth satisfy the connection and we would be measuring
  IP auth while believing we measured certificate auth.
  """
  def load_test_ip_tuple do
    case auth_mode() do
      :basic -> nil
      :cert -> nil
      :none -> nil
      :ip -> @load_test_ip_tuple
    end
  end

  @doc "Socket bind options: `[ip: {127,0,0,4}]` in ip mode, `[]` otherwise."
  def bind_opts do
    case load_test_ip_tuple() do
      nil -> []
      tuple -> [ip: tuple]
    end
  end

  @doc """
  Proxy auth headers for proxy-bound requests/CONNECTs:
  `[{"proxy-authorization", "Basic ..."}]` in basic mode, `[]` otherwise.
  """
  def proxy_auth_headers do
    case auth_mode() do
      :ip ->
        []

      :cert ->
        []

      :none ->
        []

      :basic ->
        case :persistent_term.get(@credentials_key, nil) do
          {_username, _password, header_value} ->
            [{"proxy-authorization", header_value}]

          nil ->
            raise "basic-auth identity mode: no minted credentials — " <>
                    "LoadTest.Setup.provision!/0 must run before any proxy traffic"
        end
    end
  end

  @doc ~S"""
  Raw header line for hand-written CONNECT heads:
  `"proxy-authorization: Basic ...\r\n"` in basic mode, `""` in ip mode.
  """
  def proxy_auth_line do
    case proxy_auth_headers() do
      [] -> ""
      [{name, value}] -> "#{name}: #{value}\r\n"
    end
  end

  ## ── proxy ingress (029) ────────────────────────────────────────────────

  @doc """
  Records how this run reaches the proxy port: `:none` (plaintext), `:tls`
  (TLS, no client cert) or `:mtls` (TLS + client cert). Called once at
  startup, before any provisioning or traffic.
  """
  def configure_proxy_ingress(mode) when mode in [:none, :tls, :mtls] do
    :persistent_term.put(@ingress_key, mode)
    :ok
  end

  @doc "The configured ingress mode; `:none` unless `configure_proxy_ingress/1` said otherwise."
  def proxy_ingress, do: :persistent_term.get(@ingress_key, :none)

  ## ── reverse door (047) ────────────────────────────────────────────────

  @doc """
  Records the reverse site a `--door reverse` run goes through
  (`%{host, http_port, tls_port}`, from `LoadTestSetup.enable_reverse_for_run/2`).
  With one set, the clients' proxy leg dials the reverse listener directly,
  with the site host as Host and SNI, instead of the forward port.
  """
  def configure_reverse_site(site), do: :persistent_term.put(@reverse_key, site)

  @doc "The reverse site of this run, or nil at the forward door."
  def reverse_site, do: :persistent_term.get(@reverse_key, nil)

  @doc "Records the share of large uploads to abort halfway (`--abort-ratio`)."
  def configure_abort_ratio(ratio), do: :persistent_term.put(@abort_key, ratio)

  @doc "The share of large uploads aborted halfway (0.0 unless set)."
  def abort_ratio, do: :persistent_term.get(@abort_key, 0.0)

  @doc "Records the pause after each read of a large download (`--slow-reader-ms`)."
  def configure_slow_reader_ms(ms), do: :persistent_term.put(@slow_reader_key, ms)

  @doc "The pause after each read of a large download through the proxy (0 unless set)."
  def slow_reader_ms, do: :persistent_term.get(@slow_reader_key, 0)

  @doc "Records the run's pipeline profile (`--pipeline-profile`)."
  def configure_pipeline_profile(profile), do: :persistent_term.put(@profile_key, profile)

  @doc """
  How the run's pipeline profile marks the bodies it rewrites
  (`Alternera.Testing.PipelineProfiles`): `:one` for the Transform
  profiles (a `{"lt":"req"}` / `{"lt":"res"}` element ahead of the array),
  `:each` for the Script, JavaScript, Lua 5.4 and WebAssembly module profiles
  (`"lt"` on every record), nil for a profile that leaves bodies as they
  are, their `:trivial` ones included. The large-file client checks these
  marks instead of the payload's hash.
  """
  def profile_body_marks do
    profile = :persistent_term.get(@profile_key, "none")

    # A `:trivial` profile reads no body, with or without a runtime suffix
    # (`lua54:trivial@wasmex`).
    if String.contains?(profile, ":trivial"), do: nil, else: body_marks(profile)
  end

  defp body_marks("transform:" <> _), do: :one
  defp body_marks("script:" <> _), do: :each
  defp body_marks("javascript:" <> _), do: :each
  defp body_marks("lua54:" <> _), do: :each
  defp body_marks("wasm:" <> _), do: :each
  defp body_marks(_other), do: nil

  @doc """
  The headers a request carries for the run's pipeline profile
  (`Alternera.Testing.PipelineProfiles`): `branching` picks one of its
  three branches at random and makes its Fail step fire on about 1 request
  in 10. Other profiles react to no header.
  """
  def profile_headers do
    case :persistent_term.get(@profile_key, "none") do
      "branching" ->
        branch = [{"x-loadtest-branch", Enum.random(~w(a b c))}]
        if :rand.uniform(10) == 1, do: [{"x-loadtest-fail", "1"} | branch], else: branch

      _other ->
        []
    end
  end

  @doc """
  What the running protocol expects the proxy to do with a CONNECT tunnel's
  inner TLS — `:intercepted`, `:passthrough`, or `nil` when this run opens no
  tunnels. `LoadTest.SecureTunnelClient` checks the first tunnel against it.
  """
  def expected_tunnel_mode, do: :persistent_term.get(@tunnel_mode_key, nil)

  @doc "Records the tunnel mode this run's protocol implies."
  def configure_expected_tunnel_mode(mode) when mode in [:intercepted, :passthrough, nil] do
    :persistent_term.put(@tunnel_mode_key, mode)
    :ok
  end

  @doc "Scheme for the Mint `:proxy` tuple — `:https` under TLS ingress, else `:http`."
  def proxy_scheme do
    case proxy_ingress() do
      :none -> :http
      _tls_or_mtls -> :https
    end
  end

  @doc """
  Options for the Mint `:proxy` tuple's 4th element.

  These are handed to the transport that dials the proxy
  (`Mint.HTTP.connect/4`), so the bind address and the TLS material have to
  travel together in one `:transport_opts` list — a second `:transport_opts`
  elsewhere would be replaced wholesale, not merged.

  `mode: :passive` belongs HERE, not only on the connection: for a plaintext
  (`:http`) target through a proxy, `Mint.UnsafeProxy.connect/2` dials the
  proxy with THESE opts alone and the connection's own opts never reach it.
  mint 1.9.3 merged the two and the caller's `mode:` carried; 1.10.0 does not,
  so the connection came back in `:active` mode and every `recv/3` raised
  "can't use recv/3 ... when the mode is :active" — which killed the whole
  http_passthrough tier at warmup. Setting it in both places is correct under
  either version.
  """
  def proxy_conn_opts, do: [mode: :passive, transport_opts: proxy_transport_opts()]

  @doc """
  Transport options for the client→proxy leg: the source bind plus, under TLS
  ingress, the TLS material. Also used by hand-written (non-Mint) clients.

  `verify: :verify_none` — the proxy's endpoint certificate is operator- or
  self-provisioned (SECURE_INGRESS_CERTFILE, else the in-app generated one)
  and the load test is not the thing that should be asserting its trust
  chain. Verification cost on the *client* would also land in our numbers.
  """
  def proxy_transport_opts do
    bind_opts() ++
      case proxy_ingress() do
        :none -> []
        :tls -> [verify: :verify_none]
        :mtls -> [verify: :verify_none] ++ client_cert_opts()
      end
  end

  @doc """
  `:ssl` options presenting the minted client certificate, or `[]` when this
  run has no certificate identity. Raises if cert ingress was configured but
  provisioning never ran — a silent `[]` there would quietly downgrade the
  run to an anonymous TLS connection and measure the wrong thing.
  """
  def client_cert_opts do
    case :persistent_term.get(@client_cert_key, nil) do
      {cert_der, key_der} ->
        [cert: cert_der, key: {:RSAPrivateKey, key_der}]

      nil ->
        if proxy_ingress() == :mtls do
          raise "client-cert identity mode: no minted certificate — " <>
                  "LoadTest.Setup.provision!/0 must run before any proxy traffic"
        else
          []
        end
    end
  end

  @doc """
  In basic mode, mints a fresh basic-auth proxy identity for the Load Test
  tenant via `POST /api/test/tenants/:id/test-identities` and stores the
  credentials in :persistent_term (memory only — FR-055). In cert mode,
  generates a keypair here and registers the public certificate via
  `POST /api/test/tenants/:id/test-client-certs`. No-op in ip and none modes
  (neither has anything to provision). Raises with a clear message on any
  failure.
  """
  def provision! do
    case auth_mode() do
      mode when mode in [:ip, :none] ->
        :ok

      :cert ->
        provision_client_cert!()

      :basic ->
        tenant_id = load_test_tenant_id!()
        api_key = test_api_key!()
        url = "#{api_base_url()}/api/test/tenants/#{tenant_id}/test-identities"

        headers = [
          {"authorization", "Bearer #{api_key}"},
          {"content-type", "application/json"}
        ]

        case post_json(url, headers, Jason.encode!(%{count: 1})) do
          {:ok, 200, body} ->
            {username, _password, _header} = creds = parse_identity!(body, url)
            :persistent_term.put(@credentials_key, creds)
            IO.puts("✓ Basic-auth identity mode: minted proxy credentials (user: #{username})")
            :ok

          {:ok, status, body} ->
            raise "Failed to mint test identity: HTTP #{status} from #{url}: #{body}"

          {:error, reason} ->
            raise "Failed to mint test identity: could not complete POST #{url}: #{inspect(reason)}"
        end
    end
  end

  # Generates an RSA-2048 keypair and a self-signed certificate in THIS
  # process, registers only the public half with the Load Test tenant, and
  # keeps the private key in memory. The proxy pins client identity by
  # certificate fingerprint (029), so a self-signed leaf is exactly as valid
  # to it as a CA-issued one — the issuer is irrelevant.
  defp provision_client_cert! do
    tenant_id = load_test_tenant_id!()
    api_key = test_api_key!()
    url = "#{api_base_url()}/api/test/tenants/#{tenant_id}/test-client-certs"

    key = X509.PrivateKey.new_rsa(2048)
    cert = X509.Certificate.self_signed(key, "/CN=#{@client_cert_common_name}", template: :server)

    headers = [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/json"}
    ]

    body = Jason.encode!(%{cert_pem: X509.Certificate.to_pem(cert)})

    case post_json(url, headers, body) do
      {:ok, 200, response} ->
        fingerprint = parse_client_cert!(response, url)

        :persistent_term.put(
          @client_cert_key,
          {X509.Certificate.to_der(cert), X509.PrivateKey.to_der(key)}
        )

        IO.puts("✓ Client-cert identity mode: registered certificate #{fingerprint}")
        :ok

      {:ok, status, response} ->
        raise "Failed to register test client certificate: HTTP #{status} from #{url}: #{response}"

      {:error, reason} ->
        raise "Failed to register test client certificate: could not complete POST #{url}: " <>
                inspect(reason)
    end
  end

  defp parse_client_cert!(body, url) do
    case Jason.decode!(body) do
      %{"fingerprint_sha256" => fingerprint} when is_binary(fingerprint) ->
        fingerprint

      _other ->
        raise "Unexpected test-client-certs response shape from #{url}: #{body}"
    end
  end

  defp load_test_tenant_id! do
    case System.get_env("LOAD_TEST_TENANT_ID") do
      id when is_binary(id) and id != "" ->
        id

      _ ->
        raise "#{auth_mode()} identity mode requires LOAD_TEST_TENANT_ID to be set " <>
                "(the Load Test tenant UUID)"
    end
  end

  # Mirrors run_load_test.sh: TEST_API_KEY env var, falling back to the
  # .load_test_api_key file in the project root (the shell script does not
  # export the file-sourced key to this process).
  defp test_api_key! do
    case System.get_env("TEST_API_KEY") do
      key when is_binary(key) and key != "" ->
        String.trim(key)

      _ ->
        key_file = Path.join(@project_root, ".load_test_api_key")

        case File.read(key_file) do
          {:ok, contents} ->
            case String.trim(contents) do
              "" ->
                raise "#{auth_mode()} identity mode: #{key_file} is empty and TEST_API_KEY unset"

              key ->
                key
            end

          {:error, reason} ->
            raise "#{auth_mode()} identity mode requires TEST_API_KEY (env var unset and " <>
                    "#{key_file} unreadable: #{inspect(reason)})"
        end
    end
  end

  defp api_base_url do
    case System.get_env("API_BASE_URL") do
      url when is_binary(url) and url != "" ->
        String.trim_trailing(url, "/")

      _ ->
        host = System.get_env("PHOENIX_HOST", "127.0.0.1")
        port = System.get_env("PHOENIX_PORT", "4000")
        "http://#{host}:#{port}"
    end
  end

  defp parse_identity!(body, url) do
    json = Jason.decode!(body)
    identities = json["identities"] || get_in(json, ["data", "identities"])

    case identities do
      [%{"username" => username, "password" => password} | _]
      when is_binary(username) and is_binary(password) ->
        header_value = "Basic " <> Base.encode64("#{username}:#{password}")
        {username, password, header_value}

      _ ->
        raise "Unexpected test-identities response shape from #{url}: #{body}"
    end
  end

  # Minimal synchronous POST using Mint (available post-Mix.install).
  defp post_json(url, headers, body) do
    uri = URI.parse(url)
    scheme = if uri.scheme == "https", do: :https, else: :http
    path = (uri.path || "/") <> if(uri.query, do: "?#{uri.query}", else: "")

    connect_opts =
      if scheme == :https,
        do: [mode: :passive, transport_opts: [verify: :verify_none]],
        else: [mode: :passive]

    case Mint.HTTP.connect(scheme, uri.host, uri.port, connect_opts) do
      {:ok, conn} ->
        case Mint.HTTP.request(conn, "POST", path, headers, body) do
          {:ok, conn, ref} ->
            recv_response(conn, ref, nil, [])

          {:error, conn, reason} ->
            Mint.HTTP.close(conn)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp recv_response(conn, ref, status, body_acc) do
    case Mint.HTTP.recv(conn, 0, 15_000) do
      {:ok, conn, responses} ->
        {status, body_acc, done?} =
          Enum.reduce(responses, {status, body_acc, false}, fn
            {:status, ^ref, code}, {_status, acc, done?} -> {code, acc, done?}
            {:data, ^ref, data}, {status, acc, done?} -> {status, [acc | data], done?}
            {:done, ^ref}, {status, acc, _done?} -> {status, acc, true}
            _other, acc -> acc
          end)

        if done? do
          Mint.HTTP.close(conn)
          {:ok, status, IO.iodata_to_binary(body_acc)}
        else
          recv_response(conn, ref, status, body_acc)
        end

      {:error, conn, reason, _responses} ->
        Mint.HTTP.close(conn)
        {:error, reason}
    end
  end
end
