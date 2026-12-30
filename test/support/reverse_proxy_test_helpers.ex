defmodule Alternera.ReverseProxyTestHelpers do
  @moduledoc """
  Shared helpers for the feature-026 reverse-proxy integration tests
  (T008 reverse_proxy_h1_test.exs, T009 reverse_proxy_tls_test.exs,
  T013 reverse_proxy_gating_test.exs, and later T010–T012).

  This module is the single owner of the test-side API that the reverse-proxy
  implementation must satisfy. It deliberately references modules/actions that
  do not exist yet (`Alternera.Proxy.ReverseSite`,
  `Alternera.SSL.ServerCertificate`, the Tenant `:update_reverse_proxy`
  action, `Alternera.Proxy.SiteCache.refresh/0`) — calls fail at
  RUNTIME until the corresponding tasks land, which is the intended TDD state.
  Module atoms are only ever passed as values (to `Ash.Changeset`/`Ash` or via
  `apply/3`), so this file always compiles.

  Expectations baked into this helper (implementers must satisfy them):

    * The listener supervisor `Alternera.ReverseProxy.Supervisor` reads
      `Application.get_env(:alternera, :reverse_proxy)` (`:enabled`,
      `:tls_port`, `:http_port`, `:accept_workers`) and has both listen
      sockets bound by the time `Supervisor.start_link/2` returns, so tests
      can connect immediately after `start_reverse_listeners!/1`.
    * `ReverseSite` create accepts a `hostnames` list argument (managing the
      `ReverseSiteHostname` children), plus `enabled`, `upstream_scheme`,
      `upstream_host`, `upstream_port`, `host_header_policy`,
      `forward_headers`, `server_certificate_id`; `:enable`/`:disable`
      actions exist; resource uses attribute multitenancy (`tenant:` option).
    * `ServerCertificate` create accepts `name`, `cert_pem`, optional
      `chain_pem`, and a write-only raw `key_pem` argument.
    * Tenant gains an `:update_reverse_proxy` action accepting
      `reverse_proxy_enabled` and `max_reverse_sites`.
    * Ash write hooks give local-node SiteCache coherence before the write
      returns (so these helpers do NOT refresh the cache after site/tenant
      writes); `refresh_site_cache/0` exists for a change made outside
      Ash.
  """

  require Logger

  @localhost {127, 0, 0, 1}
  @listen_attempts 5

  # ────────────────────────────────────────────────────────────────────
  # Ports & listener lifecycle
  # ────────────────────────────────────────────────────────────────────

  @doc "Picks a free ephemeral TCP port."
  def free_port do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    port
  end

  @doc """
  Returns a port with nothing listening on it (connect ⇒ refused).
  Used for upstream-down 502 tests.
  """
  def refused_port, do: free_port()

  @doc """
  Starts the reverse-proxy listener supervisor for this test on fresh
  ephemeral ports (unless `:http_port`/`:tls_port` are given).

  Side effects (all restored via `on_exit`):
    * `config :alternera, :reverse_proxy` gets `enabled: true` + ports
    * the `AuthRateLimiter` is emptied, now and on exit: every harness
      client connects from 127.0.0.1, and enough failed sign-ins an earlier
      test provoked would answer this test's requests 429

  Returns `%{http_port: port, tls_port: port, supervisor: pid}`.

  A port `free_port/0` picked can be taken by another socket before the
  listener binds it (`:eaddrinuse`): with ports of its own choosing it
  tries fresh ones, up to #{@listen_attempts} times.
  """
  def start_reverse_listeners!(opts \\ []) do
    clear_auth_rate_limiter()
    ExUnit.Callbacks.on_exit(&clear_auth_rate_limiter/0)
    start_reverse_listeners!(opts, @listen_attempts)
  end

  defp start_reverse_listeners!(opts, attempts) do
    http_port = Keyword.get_lazy(opts, :http_port, &free_port/0)
    tls_port = Keyword.get_lazy(opts, :tls_port, &free_port/0)

    put_reverse_proxy_config(
      enabled: true,
      http_port: http_port,
      tls_port: tls_port,
      accept_workers: Keyword.get(opts, :accept_workers, 2)
    )

    case ExUnit.Callbacks.start_supervised(Alternera.ReverseProxy.Supervisor) do
      {:ok, supervisor} ->
        %{http_port: http_port, tls_port: tls_port, supervisor: supervisor}

      {:error, reason} ->
        own_ports? =
          not Keyword.has_key?(opts, :http_port) and not Keyword.has_key?(opts, :tls_port)

        if attempts > 1 and own_ports? and address_in_use?(reason) do
          start_reverse_listeners!(opts, attempts - 1)
        else
          raise "failed to start Alternera.ReverseProxy.Supervisor: #{inspect(reason)}"
        end
    end
  end

  # By name, as `refresh_site_cache/0` below: this module stays outside the
  # Proxy boundary.
  defp clear_auth_rate_limiter do
    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    apply(Alternera.Proxy.AuthRateLimiter, :clear_all, [])
  end

  defp address_in_use?(:eaddrinuse), do: true

  defp address_in_use?(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.any?(&address_in_use?/1)

  defp address_in_use?(term) when is_list(term), do: Enum.any?(term, &address_in_use?/1)
  defp address_in_use?(_term), do: false

  @doc """
  Polls until `port` accepts TCP connections. Returns `:ok` or
  `{:error, :timeout}`. Not called by `start_reverse_listeners!/1` — the
  listener contract is that ports are bound when supervisor start returns.
  """
  def await_listening(port, timeout \\ 1_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_await_listening(port, deadline)
  end

  defp do_await_listening(port, deadline) do
    case :gen_tcp.connect(@localhost, port, [:binary, active: false], 200) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        :ok

      {:error, _} ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, :timeout}
        else
          Process.sleep(25)
          do_await_listening(port, deadline)
        end
    end
  end

  # ────────────────────────────────────────────────────────────────────
  # Gating: installation config
  # ────────────────────────────────────────────────────────────────────

  @doc """
  Merges `overrides` into `config :alternera, :reverse_proxy`,
  restoring the original on test exit. Tests using this MUST be
  `async: false` (application env is global).
  """
  def put_reverse_proxy_config(overrides) when is_list(overrides) do
    original = Application.get_env(:alternera, :reverse_proxy, [])

    ExUnit.Callbacks.on_exit(fn ->
      Application.put_env(:alternera, :reverse_proxy, original)
    end)

    Application.put_env(:alternera, :reverse_proxy, Keyword.merge(original, overrides))
    :ok
  end

  @doc """
  Explicitly refreshes the reverse-proxy vhost cache. Ash writes refresh it
  via hooks before the write returns, so only a change made outside Ash
  needs this.
  """
  def refresh_site_cache do
    # apply/3 keeps this shared helper free of a compile-time dependency on the
    # reverse-proxy modules (see moduledoc); the arity is fixed, so Credo's
    # Apply check is suppressed here rather than obeyed.
    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    apply(Alternera.Proxy.SiteCache, :refresh, [])
  end

  # ────────────────────────────────────────────────────────────────────
  # Fixtures: tenant / site / server certificate
  # ────────────────────────────────────────────────────────────────────

  @doc "A globally-unique test hostname, e.g. `site-123.reverse.test`."
  def unique_hostname(prefix \\ "site") do
    "#{prefix}-#{System.unique_integer([:positive])}.reverse.test"
  end

  @doc """
  Creates a tenant with `reverse_proxy_enabled: true` (via the 026
  `:update_reverse_proxy` action). Extra tenant attrs (e.g.
  `max_concurrent_connections`) are passed to the regular create.
  """
  def create_reverse_tenant!(attrs \\ %{}) do
    tenant =
      Alternera.TestHelpers.create_tenant(
        Map.merge(
          %{name: "Reverse Proxy Tenant #{System.unique_integer([:positive])}"},
          attrs
        )
      )

    set_tenant_reverse_proxy!(tenant, true)
  end

  @doc "Names the tenant's correlation header and synchronizes the SettingsCache."
  def set_correlation_header!(tenant, name) do
    updated =
      Alternera.Accounts.Tenant
      |> Ash.get!(tenant.id, authorize?: false)
      |> Ash.Changeset.for_update(:update_recording, %{correlation_header: name})
      |> Ash.update!(authorize?: false)

    Alternera.SettingsCache.update_tenant_settings_sync(updated.id, updated)
    updated
  end

  @doc """
  Flips the tenant-level `reverse_proxy_enabled` setting through the
  `:update_reverse_proxy` action and synchronizes the SettingsCache.
  Returns the updated tenant.
  """
  def set_tenant_reverse_proxy!(tenant, enabled?, extra_attrs \\ %{}) do
    updated =
      tenant
      |> Ash.Changeset.for_update(
        :update_reverse_proxy,
        Map.merge(%{reverse_proxy_enabled: enabled?}, extra_attrs)
      )
      |> Ash.update!(authorize?: false)

    Alternera.SettingsCache.update_tenant_settings_sync(updated.id, updated)
    updated
  end

  @doc """
  Generates a self-signed EC (prime256v1) server certificate for `hostname`
  with a matching subjectAltName, via openssl (project precedent:
  `Alternera.SSL.CertificateHelper`).

  Returns `%{hostname:, cert_pem:, key_pem:, cert_der:, fingerprint_sha256:}`
  where `fingerprint_sha256` is the lowercase hex SHA-256 of the DER — the
  same value `peer_cert_sha256/1` yields for a served certificate.
  """
  def generate_self_signed_cert(hostname, opts \\ []) do
    work_dir = Path.join(System.tmp_dir!(), "alternera_reverse_cert_#{Ecto.UUID.generate()}")
    File.mkdir_p!(work_dir)
    key_file = Path.join(work_dir, "key.pem")
    cert_file = Path.join(work_dir, "cert.pem")
    days = Keyword.get(opts, :days, 30)

    # EC by default; `key_type: :rsa` for tests that need an RSA leaf (the
    # TLS 1.2 signature scheme a server picks depends on the key type).
    key_args =
      case Keyword.get(opts, :key_type, :ec) do
        :ec -> ["-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1"]
        :rsa -> ["-newkey", "rsa:2048"]
      end

    try do
      {output, exit_code} =
        System.cmd(
          "openssl",
          [
            "req",
            "-x509"
          ] ++
            key_args ++
            [
              "-nodes",
              "-keyout",
              key_file,
              "-out",
              cert_file,
              "-days",
              to_string(days),
              "-subj",
              "/CN=#{hostname}",
              "-addext",
              "subjectAltName=DNS:#{hostname}"
            ],
          stderr_to_stdout: true
        )

      if exit_code != 0 do
        raise "openssl self-signed cert generation failed (#{exit_code}): #{output}"
      end

      cert_pem = File.read!(cert_file)
      key_pem = File.read!(key_file)

      cert_der =
        cert_pem
        |> :public_key.pem_decode()
        |> Enum.find_value(fn
          {:Certificate, der, :not_encrypted} -> der
          _ -> nil
        end) || raise "no Certificate entry in generated PEM"

      %{
        hostname: hostname,
        cert_pem: cert_pem,
        key_pem: key_pem,
        cert_der: cert_der,
        fingerprint_sha256: sha256_hex(cert_der)
      }
    after
      File.rm_rf!(work_dir)
    end
  end

  @doc """
  Creates a `Alternera.SSL.ServerCertificate` for the tenant from a
  self-signed fixture (generated for `opts[:hostname]` unless a prebuilt
  fixture is passed as `opts[:cert]`).

  Returns `{certificate_record, cert_fixture}` so tests can assert on the
  fixture's `fingerprint_sha256`.
  """
  def create_server_certificate!(tenant, opts \\ []) do
    hostname = Keyword.get_lazy(opts, :hostname, fn -> unique_hostname("cert") end)
    fixture = Keyword.get_lazy(opts, :cert, fn -> generate_self_signed_cert(hostname) end)

    attrs =
      %{
        name: Keyword.get(opts, :name, "Server Cert #{System.unique_integer([:positive])}"),
        cert_pem: fixture.cert_pem,
        key_pem: fixture.key_pem
      }
      |> maybe_put(:chain_pem, Keyword.get(opts, :chain_pem))

    record =
      Alternera.SSL.ServerCertificate
      |> Ash.Changeset.for_create(:create, attrs)
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {record, fixture}
  end

  @doc """
  Creates a `Alternera.Proxy.ReverseSite` for the tenant.

  Required: `:upstream_port` and one of `:hostname` / `:hostnames`.
  `answer_only: true` instead of `:upstream_port` creates a site with no
  upstream. Defaults: upstream `http://127.0.0.1`, `host_header_policy: :preserve`,
  `forward_headers: true`, `enabled: true`.
  """
  def create_reverse_site!(tenant, opts) do
    hostnames =
      case {Keyword.get(opts, :hostnames), Keyword.get(opts, :hostname)} do
        {nil, nil} -> raise ArgumentError, "create_reverse_site!: :hostname(s) required"
        {nil, hostname} -> [hostname]
        {hostnames, _} -> List.wrap(hostnames)
      end

    attrs =
      %{
        name: Keyword.get(opts, :name, "reverse-site-#{System.unique_integer([:positive])}"),
        hostnames: hostnames,
        enabled: Keyword.get(opts, :enabled, true),
        host_header_policy: Keyword.get(opts, :host_header_policy, :preserve),
        forward_headers: Keyword.get(opts, :forward_headers, true)
      }
      |> maybe_put(:server_certificate_id, Keyword.get(opts, :server_certificate_id))
      |> Map.merge(site_upstream(opts))

    Alternera.Proxy.ReverseSite
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp site_upstream(opts) do
    if Keyword.get(opts, :answer_only, false) do
      %{}
    else
      %{
        upstream_scheme: Keyword.get(opts, :upstream_scheme, :http),
        upstream_host: Keyword.get(opts, :upstream_host, "127.0.0.1"),
        upstream_port: Keyword.fetch!(opts, :upstream_port)
      }
    end
  end

  @doc """
  The dial classes (the pool key's fifth element) of the tenant's HTTP/1.1
  pools that belong to a reverse site: `{:site, site_id, size}`.
  """
  def reverse_site_pool_classes(tenant_id) do
    Alternera.Proxy.Streaming.H1PoolRegistry
    |> Registry.select([
      {{{:"$1", :_, :_, :_, :"$2", :_, :_, :_}, :_, :_}, [{:==, :"$1", tenant_id}], [:"$2"]}
    ])
    |> Enum.filter(&match?({:site, _, _}, &1))
    |> Enum.uniq()
  end

  @doc "Updates a reverse site via its `:update` action (tenant-scoped)."
  def update_reverse_site!(site, attrs) do
    site
    |> Ash.Changeset.for_update(:update, attrs)
    |> Ash.update!(authorize?: false, tenant: site.tenant_id)
  end

  @doc "Enables/disables a site via its dedicated `:enable`/`:disable` action."
  def set_reverse_site_enabled!(site, true), do: run_site_action!(site, :enable)
  def set_reverse_site_enabled!(site, false), do: run_site_action!(site, :disable)

  defp run_site_action!(site, action) do
    site
    |> Ash.Changeset.for_update(action, %{})
    |> Ash.update!(authorize?: false, tenant: site.tenant_id)
  end

  @doc "Re-reads a reverse site from the DB (for config-remains-stored asserts)."
  def reload_reverse_site!(site) do
    Ash.get!(Alternera.Proxy.ReverseSite, site.id,
      authorize?: false,
      tenant: site.tenant_id
    )
  end

  # ────────────────────────────────────────────────────────────────────
  # Spy upstream server (raw :gen_tcp — records exact request bytes)
  # ────────────────────────────────────────────────────────────────────

  @doc """
  Starts a raw-TCP HTTP/1.1 upstream on an ephemeral port that records the
  EXACT bytes of every request it receives (for header-casing/origin-form
  assertions) and the number of accepted connections.

  Options: `:status` (200), `:body` ("upstream-ok"), `:response_headers`
  (list of `{k, v}`), `:delay_ms` (hold the response — for concurrency
  tests), `:keep_alive` (false). Every connection is served one request then
  closed, unless `:keep_alive` is set: then it answers `Connection:
  keep-alive` and serves until the peer closes.

  Returns `%{port: port, agent: pid}` — pass the whole map to
  `upstream_requests/1`, `upstream_request_count/1`,
  `upstream_connection_count/1`.
  """
  def start_upstream!(opts \\ []) do
    {:ok, agent} = Agent.start_link(fn -> %{connections: 0, requests: []} end)

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: @localhost])

    {:ok, port} = :inet.port(listener)
    acceptor = spawn_link(fn -> upstream_accept_loop(listener, agent, opts) end)

    ExUnit.Callbacks.on_exit(fn ->
      :gen_tcp.close(listener)
      if Process.alive?(acceptor), do: Process.exit(acceptor, :kill)

      try do
        if Process.alive?(agent), do: Agent.stop(agent)
      catch
        :exit, _ -> :ok
      end
    end)

    %{port: port, agent: agent}
  end

  @doc "Raw request binaries received by the spy upstream, in arrival order."
  def upstream_requests(%{agent: agent}) do
    Agent.get(agent, & &1.requests)
  end

  @doc "Number of complete requests the spy upstream received."
  def upstream_request_count(upstream), do: length(upstream_requests(upstream))

  @doc "Number of TCP connections the spy upstream accepted."
  def upstream_connection_count(%{agent: agent}) do
    Agent.get(agent, & &1.connections)
  end

  defp upstream_accept_loop(listener, agent, opts) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        Agent.update(agent, fn state -> %{state | connections: state.connections + 1} end)
        handler = spawn_link(fn -> upstream_handle(socket, agent, opts) end)
        :ok = :gen_tcp.controlling_process(socket, handler)
        send(handler, :socket_ready)
        upstream_accept_loop(listener, agent, opts)

      {:error, reason} ->
        Logger.debug("Test spy upstream acceptor stopping: #{inspect(reason)}")
        :ok
    end
  end

  defp upstream_handle(socket, agent, opts) do
    receive do
      :socket_ready -> :ok
    after
      5_000 -> exit(:normal)
    end

    upstream_serve(socket, agent, opts)
  end

  defp upstream_serve(socket, agent, opts) do
    keep_alive? = Keyword.get(opts, :keep_alive, false)

    case read_h1_request(socket, <<>>) do
      {:ok, raw_request} ->
        Agent.update(agent, fn state ->
          %{state | requests: state.requests ++ [raw_request]}
        end)

        if delay = Keyword.get(opts, :delay_ms), do: Process.sleep(delay)

        status = Keyword.get(opts, :status, 200)
        body = Keyword.get(opts, :body, "upstream-ok")

        extra_headers =
          opts
          |> Keyword.get(:response_headers, [])
          |> Enum.map_join(fn {k, v} -> "#{k}: #{v}\r\n" end)

        response =
          "HTTP/1.1 #{status} #{reason_phrase(status)}\r\n" <>
            "Content-Length: #{byte_size(body)}\r\n" <>
            "Connection: #{if keep_alive?, do: "keep-alive", else: "close"}\r\n" <>
            extra_headers <>
            "\r\n" <>
            body

        :gen_tcp.send(socket, response)

        if keep_alive? do
          upstream_serve(socket, agent, opts)
        else
          :gen_tcp.close(socket)
        end

      {:error, reason} ->
        Logger.debug("Test spy upstream read failed: #{inspect(reason)}")
        :gen_tcp.close(socket)
    end
  end

  # Reads exactly one request (head + Content-Length body) and returns its
  # exact bytes as received.
  defp read_h1_request(socket, buffer) do
    case :binary.match(buffer, "\r\n\r\n") do
      {head_end, 4} ->
        head = binary_part(buffer, 0, head_end)
        content_length = content_length_from_head(head)
        read_h1_body(socket, buffer, head_end + 4 + content_length)

      :nomatch ->
        case :gen_tcp.recv(socket, 0, 10_000) do
          {:ok, data} -> read_h1_request(socket, buffer <> data)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp read_h1_body(_socket, buffer, needed) when byte_size(buffer) >= needed do
    {:ok, binary_part(buffer, 0, needed)}
  end

  defp read_h1_body(socket, buffer, needed) do
    case :gen_tcp.recv(socket, 0, 10_000) do
      {:ok, data} -> read_h1_body(socket, buffer <> data, needed)
      {:error, reason} -> {:error, reason}
    end
  end

  defp content_length_from_head(head) do
    head
    |> String.split("\r\n")
    |> Enum.find_value(0, fn line ->
      case :binary.split(line, ":") do
        [key, value] ->
          if String.downcase(String.trim(key)) == "content-length" do
            case Integer.parse(String.trim(value)) do
              {n, _} -> n
              :error -> nil
            end
          end

        _ ->
          nil
      end
    end)
  end

  defp reason_phrase(200), do: "OK"
  defp reason_phrase(404), do: "Not Found"
  defp reason_phrase(500), do: "Internal Server Error"
  defp reason_phrase(_), do: "Status"

  # ────────────────────────────────────────────────────────────────────
  # HTTP clients (raw sockets — explicit Host / SNI / ALPN control)
  # ────────────────────────────────────────────────────────────────────

  @doc "Opens a plain-TCP client to `127.0.0.1:port`."
  def open_http_client(port, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 2_000)

    case :gen_tcp.connect(@localhost, port, [:binary, active: false], timeout) do
      {:ok, socket} -> {:ok, %{transport: :tcp, socket: socket}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Opens a TLS client to `127.0.0.1:port` with explicit SNI and ALPN.

  Options:
    * `:sni` — hostname string, or `:none` to omit SNI entirely (default `:none`)
    * `:alpn` — advertised protocols (default `["http/1.1"]`)
    * `:timeout` — handshake timeout ms (default 3_000)
    * `:ssl` — further `:ssl.connect/4` options, appended (a client
      certificate: `certs_keys:`)

  Uses `verify: :verify_none` (self-signed fixtures). Returns
  `{:ok, client}` or the `:ssl.connect/4` error (aborted handshakes show up
  here — a client only ever *has* the server certificate if this succeeds).
  """
  def open_tls_client(port, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 3_000)

    sni_opts =
      case Keyword.get(opts, :sni, :none) do
        :none ->
          [server_name_indication: :disable]

        hostname when is_binary(hostname) ->
          [server_name_indication: String.to_charlist(hostname)]
      end

    ssl_opts =
      [
        :binary,
        active: false,
        verify: :verify_none,
        alpn_advertised_protocols: Keyword.get(opts, :alpn, ["http/1.1"])
      ] ++ sni_opts ++ Keyword.get(opts, :ssl, [])

    case :ssl.connect(@localhost, port, ssl_opts, timeout) do
      {:ok, socket} -> {:ok, %{transport: :ssl, socket: socket}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "ALPN protocol negotiated on a TLS client: `{:ok, proto}` or error."
  def negotiated_alpn(%{transport: :ssl, socket: socket}) do
    :ssl.negotiated_protocol(socket)
  end

  @doc "Lowercase hex SHA-256 of the certificate the TLS peer presented."
  def peer_cert_sha256(%{transport: :ssl, socket: socket}) do
    {:ok, der} = :ssl.peercert(socket)
    sha256_hex(der)
  end

  @doc "Sends raw bytes on a client."
  def send_raw(%{transport: :tcp, socket: socket}, data), do: :gen_tcp.send(socket, data)
  def send_raw(%{transport: :ssl, socket: socket}, data), do: :ssl.send(socket, data)

  @doc "Closes a client socket."
  def close_client(%{transport: :tcp, socket: socket}), do: :gen_tcp.close(socket)
  def close_client(%{transport: :ssl, socket: socket}), do: :ssl.close(socket)

  @doc """
  Builds an HTTP/1.1 request binary. `headers` is an ordered list of
  `{key, value}` written VERBATIM (casing preserved — supply the Host header
  yourself). Adds `Connection: close` and, when a body is given,
  `Content-Length`, unless already present.
  """
  def build_h1_request(method, target, headers, opts \\ []) do
    body = Keyword.get(opts, :body, "")

    headers =
      headers
      |> ensure_header("content-length", fn -> to_string(byte_size(body)) end, body != "")
      |> ensure_header("connection", fn -> "close" end, true)

    header_lines = Enum.map_join(headers, fn {k, v} -> "#{k}: #{v}\r\n" end)
    "#{method} #{target} HTTP/1.1\r\n#{header_lines}\r\n#{body}"
  end

  defp ensure_header(headers, _name, _value_fun, false), do: headers

  defp ensure_header(headers, name, value_fun, true) do
    if Enum.any?(headers, fn {k, _} -> String.downcase(k) == name end) do
      headers
    else
      headers ++ [{header_case(name), value_fun.()}]
    end
  end

  defp header_case("content-length"), do: "Content-Length"
  defp header_case("connection"), do: "Connection"
  defp header_case(other), do: other

  @doc """
  One-shot plain-HTTP request: connect, send, read the full response, close.
  Returns `{:ok, %{status:, status_line:, headers:, body:, raw:}}` or
  `{:error, reason}` (`:econnrefused` while the listener doesn't exist).
  """
  def h1_request(port, method, target, headers, opts \\ []) do
    raw_h1_request(port, build_h1_request(method, target, headers, opts), opts)
  end

  @doc "One-shot plain-HTTP request from a prebuilt request binary."
  def raw_h1_request(port, request_binary, opts \\ []) do
    with {:ok, client} <- open_http_client(port, opts) do
      try do
        :ok = send_raw(client, request_binary)
        recv_http_response(client, opts)
      after
        close_client(client)
      end
    end
  end

  @doc """
  One-shot HTTPS request with explicit SNI/Host split.

  Options: `:sni` (required unless `:none`), `:host` (Host header value —
  defaults to the SNI), `:method` ("GET"), `:path` ("/"), `:headers` (extra
  verbatim header tuples), `:alpn` (default `["http/1.1"]`), `:body`.
  """
  def tls_h1_request(port, opts) do
    sni = Keyword.get(opts, :sni, :none)

    host =
      Keyword.get(opts, :host) || (is_binary(sni) && sni) ||
        raise(ArgumentError, "tls_h1_request needs :host when :sni is :none")

    with {:ok, client} <- open_tls_client(port, opts) do
      try do
        request =
          build_h1_request(
            Keyword.get(opts, :method, "GET"),
            Keyword.get(opts, :path, "/"),
            [{"Host", host} | Keyword.get(opts, :headers, [])],
            opts
          )

        # Under TLS 1.3 the client's handshake completes before the server
        # has checked a client certificate, so a refusal can arrive as a
        # closed socket on this send rather than in the handshake.
        with :ok <- send_raw(client, request) do
          recv_http_response(client, opts)
        end
      after
        close_client(client)
      end
    end
  end

  @doc """
  Reads a full HTTP/1.1 response off a client: returns once the head is
  complete AND Content-Length (when present) is satisfied, or on close.
  """
  def recv_http_response(client, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 5_000)
    do_recv_response(client, <<>>, timeout)
  end

  defp do_recv_response(client, buffer, timeout) do
    if response_complete?(buffer) do
      {:ok, parse_response(buffer)}
    else
      case client_recv(client, timeout) do
        {:ok, data} ->
          do_recv_response(client, buffer <> data, timeout)

        {:error, closed} when closed in [:closed, :einval] ->
          if head_complete?(buffer) do
            {:ok, parse_response(buffer)}
          else
            {:error, {:closed_before_response, buffer}}
          end

        {:error, reason} ->
          if head_complete?(buffer) do
            {:ok, parse_response(buffer)}
          else
            {:error, reason}
          end
      end
    end
  end

  defp client_recv(%{transport: :tcp, socket: socket}, timeout),
    do: :gen_tcp.recv(socket, 0, timeout)

  defp client_recv(%{transport: :ssl, socket: socket}, timeout),
    do: :ssl.recv(socket, 0, timeout)

  defp head_complete?(buffer), do: :binary.match(buffer, "\r\n\r\n") != :nomatch

  defp response_complete?(buffer) do
    case :binary.match(buffer, "\r\n\r\n") do
      :nomatch ->
        false

      {head_end, 4} ->
        head = binary_part(buffer, 0, head_end)

        case response_content_length(head) do
          nil -> false
          length -> byte_size(buffer) >= head_end + 4 + length
        end
    end
  end

  defp response_content_length(head) do
    head
    |> String.split("\r\n")
    |> Enum.find_value(fn line ->
      case :binary.split(line, ":") do
        [key, value] ->
          if String.downcase(String.trim(key)) == "content-length" do
            case Integer.parse(String.trim(value)) do
              {n, _} -> n
              :error -> nil
            end
          end

        _ ->
          nil
      end
    end)
  end

  defp parse_response(raw) do
    {head, body} =
      case :binary.split(raw, "\r\n\r\n") do
        [head, body] -> {head, body}
        [head] -> {head, ""}
      end

    [status_line | header_lines] = String.split(head, "\r\n")

    status =
      with [_http_version, code | _] <- String.split(status_line, " ", parts: 3),
           {n, _} <- Integer.parse(code) do
        n
      else
        _ -> nil
      end

    %{
      status: status,
      status_line: status_line,
      headers: parse_header_lines(header_lines),
      body: body,
      raw: raw
    }
  end

  # ────────────────────────────────────────────────────────────────────
  # H1 parsing helpers (for asserting on spy-upstream raw bytes)
  # ────────────────────────────────────────────────────────────────────

  @doc """
  Splits a raw H1 message into `{first_line, headers}` where `headers` keeps
  original key casing and order.
  """
  def parse_h1_head(raw) do
    [head | _] = :binary.split(raw, "\r\n\r\n")
    [first_line | header_lines] = String.split(head, "\r\n")
    {first_line, parse_header_lines(header_lines)}
  end

  @doc """
  The recorded exchange of `tenant_id` whose URL ends in `path`, once the
  recorder has written it: its status, its request headers as forwarded,
  the head before the pipelines (`original_request`, nil when none changed
  it), the forwarding headers the site dropped (`dropped_request_headers`),
  its id and its `correlation_id`.
  """
  def await_recorded_exchange(tenant_id, path, attempts \\ 250) do
    result =
      Alternera.TrafficRepo.query(
        "SELECT status_code, request_headers, original_request, dropped_request_headers, " <>
          "id::text, correlation_id " <>
          "FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2 AND status_code IS NOT NULL",
        [Ecto.UUID.dump!(tenant_id), "%" <> path]
      )

    case result do
      {:ok, %{rows: [[status, headers, original, dropped, id, correlation_id]]}} ->
        %{
          status: status,
          request_headers: headers,
          original_request: original,
          dropped_request_headers: dropped,
          id: id,
          correlation_id: correlation_id
        }

      _ when attempts > 0 ->
        Process.sleep(20)
        await_recorded_exchange(tenant_id, path, attempts - 1)

      other ->
        ExUnit.Assertions.flunk("no recorded exchange for #{path}: #{inspect(other)}")
    end
  end

  @doc "Case-insensitive single-header lookup; returns the value or nil."
  def header_value(headers, name) do
    down = String.downcase(name)

    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(k) == down, do: v
    end)
  end

  defp parse_header_lines(lines) do
    Enum.flat_map(lines, fn line ->
      case :binary.split(line, ":") do
        [key, value] -> [{key, String.trim(value)}]
        _ -> []
      end
    end)
  end

  # ────────────────────────────────────────────────────────────────────
  # Internals
  # ────────────────────────────────────────────────────────────────────

  defp sha256_hex(binary) do
    :sha256 |> :crypto.hash(binary) |> Base.encode16(case: :lower)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
