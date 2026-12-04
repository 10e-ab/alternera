defmodule Alternera.SecureIngressTestHelpers do
  @moduledoc """
  Shared harness for feature 029 (secure forward-proxy ingress) integration
  tests.

  The test env boots the whole `Proxy.Supervisor` tree EXCEPT the listener
  (`DISABLE_PROXY_SERVER=true` in config/test.exs), so a test only needs to
  start `HttpProxyServer` itself on an ephemeral port — every dependency
  (AcceptWorkerSupervisor, ConnectionReaper, ConnectionAdmission,
  SettingsCache, …) is already running in the app tree.

  All of this mutates global state (app env, persistent_term, a shared
  listener) — callers MUST be `async: false`.
  """

  # Test support reaches across the boundaries, so it is a boundary of its
  # own that is not checked (see `Alternera.MaskingFixtures`).
  use Boundary, top_level?: true, check: [in: false, out: false]

  import ExUnit.Assertions, only: [flunk: 1]

  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.Proxy.HttpProxyServer
  alias Alternera.SettingsCache
  alias Alternera.SSL.ProxyClientCertificate
  alias Alternera.SSL.ProxyClientCertStore
  alias Alternera.Test.MtlsFixtures

  @doc """
  Start the forward-proxy listener on an ephemeral port. Returns
  `%{port: port}`. Stopped automatically via `start_supervised!`.

  Also empties the `AuthRateLimiter`, now and on exit. Every harness client
  connects from 127.0.0.1, and every refusal an earlier test provoked is a
  failure recorded against that one address — enough of them and this
  test's credential-less request is answered 429 instead of the 407 it
  asserts. Which test hits that depended on the order the seed picked.
  """
  def start_forward_proxy!(opts \\ []) do
    accept_workers = Keyword.get(opts, :accept_workers, 2)

    AuthRateLimiter.clear_all()
    ExUnit.Callbacks.on_exit(&AuthRateLimiter.clear_all/0)

    # The listener's `terminate/2` polls 300 ms for connections an accept
    # worker hands over after its snapshot (`ConnectionTracker`'s late
    # sweep). At a test's end its connections are done, so that window is
    # spent for nothing on every test that starts a listener; pinned small,
    # as `http_proxy_server_shutdown_test.exs` does. ExUnit stops the
    # listener before it runs `on_exit`, so the restore comes after.
    prev_sweep = Application.get_env(:alternera, :shutdown_late_sweep_max_ms)
    Application.put_env(:alternera, :shutdown_late_sweep_max_ms, 20)

    ExUnit.Callbacks.on_exit(fn ->
      case prev_sweep do
        nil -> Application.delete_env(:alternera, :shutdown_late_sweep_max_ms)
        val -> Application.put_env(:alternera, :shutdown_late_sweep_max_ms, val)
      end
    end)

    _pid =
      ExUnit.Callbacks.start_supervised!(
        {HttpProxyServer, [port: 0, accept_workers: accept_workers]}
      )

    # The listener's `terminate/2` sets the node-wide `:shutting_down` flag,
    # which only its next `init/1` clears: left set, every later test reads
    # the node as shutting down (the health endpoints answer 503). ExUnit
    # stops supervised children before it runs `on_exit`, so this runs
    # after that `terminate/2`.
    ExUnit.Callbacks.on_exit(fn ->
      :persistent_term.put({HttpProxyServer, :shutting_down}, false)
    end)

    %{port: HttpProxyServer.bound_port()}
  end

  @doc """
  Update tenant settings and push them into the SettingsCache synchronously,
  so the listener's next accept sees them. Returns the updated tenant.
  """
  def set_tenant!(tenant, attrs) when is_map(attrs) do
    updated =
      tenant
      |> Ash.Changeset.for_update(:update, attrs)
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(updated.id, updated)
    updated
  end

  @doc """
  Run `fun` with the SSRF allowlist emptied, so loopback targets are refused.

  `:ssrf_connect_allowlist` is VM-global application env (read per dial, no
  per-process override exists), so this is only safe in an `async: false`
  module — every concurrently running test that dials a loopback origin
  would otherwise get `502 request blocked by SSRF protection` for the
  duration. The previous value is restored even if `fun` raises.
  """
  def without_ssrf_allowlist(fun) when is_function(fun, 0) do
    previous = Application.get_env(:alternera, :ssrf_connect_allowlist, [])
    Application.put_env(:alternera, :ssrf_connect_allowlist, [])

    try do
      fun.()
    after
      Application.put_env(:alternera, :ssrf_connect_allowlist, previous)
    end
  end

  @doc """
  Merge overrides into `config :alternera, :secure_ingress` for the
  duration of the test (restored on exit). Keys: `:plaintext`, `:certfile`,
  `:keyfile`.
  """
  def put_secure_ingress_config(overrides) when is_list(overrides) do
    original = Application.get_env(:alternera, :secure_ingress, [])
    Application.put_env(:alternera, :secure_ingress, Keyword.merge(original, overrides))

    ExUnit.Callbacks.on_exit(fn ->
      Application.put_env(:alternera, :secure_ingress, original)
    end)

    :ok
  end

  @doc """
  Point the generated-endpoint-certificate storage at an empty temp dir for
  the duration of the test, so `SecureIngress.cert_paths/0` cannot fall back
  to a real materialized certificate.

  Needed because `EndpointCertificateProvisioner.put_test_storage_dir/1` is
  process-scoped, and the accept path runs in a listener-spawned process
  that never sees the test's dictionary — while `priv/ssl/endpoint/` is very
  much populated on any machine that has run the app with in-app
  provisioning. Without this, "no endpoint certificate" tests silently pass
  only on a clean filesystem.
  """
  def isolate_generated_endpoint_cert! do
    original = Application.get_env(:alternera, :storage_paths, [])

    dir =
      Path.join(
        System.tmp_dir!(),
        "secure_ingress_ssl_base_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)

    Application.put_env(
      :alternera,
      :storage_paths,
      Keyword.put(original, :ca_cert_file, Path.join(dir, "ca-cert.pem"))
    )

    ExUnit.Callbacks.on_exit(fn ->
      Application.put_env(:alternera, :storage_paths, original)
      File.rm_rf(dir)
    end)

    :ok
  end

  @doc """
  Materialize the fixture server identity (`CN=localhost` SAN) as endpoint
  cert/key PEM files in a temp dir (removed on exit). Returns
  `%{certfile: path, keyfile: path}` — feed to `put_secure_ingress_config/1`.
  """
  def write_endpoint_cert_files! do
    fx = MtlsFixtures.fixtures()

    dir =
      Path.join(
        System.tmp_dir!(),
        "secure_ingress_endpoint_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(dir) end)

    certfile = Path.join(dir, "endpoint.cert.pem")
    keyfile = Path.join(dir, "endpoint.key.pem")

    File.write!(
      certfile,
      :public_key.pem_encode([{:Certificate, fx.server.cert_der, :not_encrypted}])
    )

    {key_type, key_der} = fx.server.key
    key_entity = :public_key.der_decode(key_type, key_der)

    File.write!(
      keyfile,
      :public_key.pem_encode([:public_key.pem_entry_encode(key_type, key_entity)])
    )

    %{certfile: certfile, keyfile: keyfile}
  end

  @doc """
  Convenience: endpoint cert files + config in one call. Returns the
  `%{certfile:, keyfile:}` map.
  """
  def configure_endpoint_cert! do
    files = write_endpoint_cert_files!()
    put_secure_ingress_config(certfile: files.certfile, keyfile: files.keyfile)
    files
  end

  @doc """
  Override one feature in the Licensing BOOT snapshot (what
  `feature_enabled_at_boot?/1` reads — the listener's gate) for the duration
  of the test. Restored on exit. The process-scoped
  `Licensing.put_test_override/2` does NOT reach the accept path (handler
  processes are spawned outside the test's `$callers` chain), hence this.
  """
  def put_boot_feature(feature, enabled?) when is_boolean(enabled?) do
    key = {Alternera.Licensing, :boot_features}
    original = :persistent_term.get(key, nil)

    snapshot =
      case original do
        nil -> %{feature => enabled?}
        map -> Map.put(map, feature, enabled?)
      end

    :persistent_term.put(key, snapshot)

    ExUnit.Callbacks.on_exit(fn ->
      case original do
        nil -> :persistent_term.erase(key)
        map -> :persistent_term.put(key, map)
      end
    end)

    :ok
  end

  @doc """
  Plain TCP connect to the listener. Returns the socket (binary, passive).
  """
  def tcp_connect!(port, timeout \\ 2_000) do
    {:ok, socket} =
      :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: :raw], timeout)

    socket
  end

  ## ── registration / store helpers ─────────────────────────────────────────

  @doc """
  Register a client certificate (the shared mTLS fixture leaf by default,
  override with `cert_pem:`) for `proxy_user`. Callers refresh the store
  themselves when they need the accept path to see it (`refresh_cert_store!/0`).
  """
  def register_cert!(tenant, proxy_user, opts \\ []) do
    cert_pem = Keyword.get(opts, :cert_pem, MtlsFixtures.fixtures().client.cert_pem)

    ProxyClientCertificate
    |> Ash.Changeset.for_create(:create, %{
      name: "access cert #{System.unique_integer([:positive])}",
      cert_pem: cert_pem,
      proxy_user_id: proxy_user.id
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  @doc "Synchronously reload the per-node cert store from the DB."
  def refresh_cert_store! do
    :ok = ProxyClientCertStore.refresh()
  end

  @doc "Deactivate a cert registration and refresh the store."
  def deactivate_registration!(registration, tenant) do
    registration
    |> Ash.Changeset.for_update(:deactivate, %{})
    |> Ash.update!(authorize?: false, tenant: tenant.id)

    refresh_cert_store!()
  end

  ## ── rpsr/1 channel-auth preamble helpers (feature 030) ───────────────────

  @doc """
  Build an `rpsr/1` channel-auth preamble binary
  (`specs/030-relay-channel-auth/contracts/preamble_protocol.md` §2–§3).

  Options:

    * `:auth` — `{username, password}` for a `basic` credential, or a raw
      `"scheme value"` string; omitted ⇒ no auth line
    * `:client_ip` / `:client_port` — attribution fields
    * `:extra_lines` — raw `"key: value"` strings appended verbatim (for
      malformed/unknown-key cases)
  """
  def build_preamble(opts \\ []) do
    auth_line =
      case Keyword.get(opts, :auth) do
        nil -> []
        {user, pass} -> ["auth: basic " <> Base.encode64("#{user}:#{pass}")]
        raw when is_binary(raw) -> ["auth: " <> raw]
      end

    ip_line =
      case Keyword.get(opts, :client_ip) do
        nil -> []
        ip -> ["client-ip: #{ip}"]
      end

    port_line =
      case Keyword.get(opts, :client_port) do
        nil -> []
        port -> ["client-port: #{port}"]
      end

    lines = auth_line ++ ip_line ++ port_line ++ Keyword.get(opts, :extra_lines, [])

    "RPSR/1\r\n" <> Enum.map_join(lines, "", &(&1 <> "\r\n")) <> "\r\n"
  end

  @doc """
  TLS-connect to the listener the way the companion relay does: offer
  `["rpsr/1", "http/1.1"]`, assert `rpsr/1` was negotiated, write the
  preamble, return the socket.

  Options (rest forwarded to `MtlsFixtures.mtls_client/2`):

    * `:identity` — `:client` (default) / `:stranger` / `:none`
    * `:preamble` — a prebuilt binary; otherwise built from `:auth` /
      `:client_ip` / `:client_port` via `build_preamble/1`
    * `:trailing` — bytes coalesced into the SAME send as the preamble
      (the relay's deliberate over-read, contract §2)
  """
  def rpsr_connect!(port, opts \\ []) do
    preamble = Keyword.get_lazy(opts, :preamble, fn -> build_preamble(opts) end)
    trailing = Keyword.get(opts, :trailing, "")

    client_opts =
      opts
      |> Keyword.drop([:preamble, :trailing, :auth, :client_ip, :client_port, :extra_lines])
      |> Keyword.put(:alpn, ["rpsr/1", "http/1.1"])

    case MtlsFixtures.mtls_client(port, client_opts) do
      {:ok, sock} ->
        case :ssl.negotiated_protocol(sock) do
          {:ok, "rpsr/1"} ->
            :ok = :ssl.send(sock, preamble <> trailing)
            sock

          other ->
            flunk("expected the ingress to negotiate rpsr/1 when offered, got: #{inspect(other)}")
        end

      {:error, reason} ->
        flunk("rpsr/1 TLS connect failed: #{inspect(reason)}")
    end
  end

  ## ── raw HTTP-over-TLS client helpers ─────────────────────────────────────

  @doc """
  An absolute-form GET through the proxy (the forward-proxy wire format).
  """
  def absolute_get(upstream_port, path, extra_headers \\ [], connection \\ "close") do
    headers =
      ["Host: 127.0.0.1:#{upstream_port}" | extra_headers] ++ ["Connection: #{connection}"]

    "GET http://127.0.0.1:#{upstream_port}#{path} HTTP/1.1\r\n" <>
      Enum.map_join(headers, "\r\n", & &1) <> "\r\n\r\n"
  end

  @doc "A `Proxy-Authorization: Basic` header line (no trailing CRLF)."
  def basic_auth_header(username, password) do
    "Proxy-Authorization: Basic " <> Base.encode64("#{username}:#{password}")
  end

  @doc "Send `request` on the TLS socket and read one response; flunks on error."
  def request!(sock, request) do
    case try_request(sock, request) do
      {:ok, response} -> response
      {:error, reason} -> flunk("proxied request failed: #{inspect(reason)}")
    end
  end

  @doc "Like `request!/2` but returns `{:ok, response} | {:error, reason}`."
  def try_request(sock, request) do
    case :ssl.send(sock, request) do
      :ok -> recv_response(sock)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Read one HTTP/1.1 response (head + Content-Length or chunked body),
  keep-alive safe. A CONNECT 200 has no body and no Content-Length →
  complete at end of head.
  """
  def recv_response(sock, acc \\ <<>>) do
    if response_complete?(acc) do
      {:ok, acc}
    else
      case :ssl.recv(sock, 0, 5_000) do
        {:ok, bytes} -> recv_response(sock, acc <> bytes)
        {:error, :closed} when acc != <<>> -> {:ok, acc}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp response_complete?(<<>>), do: false

  defp response_complete?(bytes) do
    case :binary.split(bytes, "\r\n\r\n") do
      [head, body] ->
        if bytes =~ ~r/transfer-encoding:\s*chunked/i do
          String.contains?(body, "0\r\n\r\n")
        else
          byte_size(body) >= content_length_of(head)
        end

      _ ->
        false
    end
  end

  defp content_length_of(head) do
    head
    |> String.split("\r\n")
    |> Enum.find_value(0, fn line ->
      case String.split(line, ":", parts: 2) do
        [k, v] ->
          if String.downcase(String.trim(k)) == "content-length" do
            case Integer.parse(String.trim(v)) do
              {n, _} -> n
              _ -> nil
            end
          end

        _ ->
          nil
      end
    end)
  end

  ## ── raw plain-HTTP upstream (keep-alive, hit-counting) ───────────────────

  @doc """
  A minimal plain-HTTP/1.1 upstream serving `body` with keep-alive, counting
  accepted connections in `:counters` (the FR-009 "never contacted" spy).
  Returns `%{listener:, port:, hits:, body:}`; closed on exit.
  """
  def start_plain_upstream!(body) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    hits = :counters.new(1, [])

    spawn(fn -> h1_accept_loop(listener, hits, body) end)

    ExUnit.Callbacks.on_exit(fn -> :gen_tcp.close(listener) end)

    %{listener: listener, port: port, hits: hits, body: body}
  end

  defp h1_accept_loop(listener, hits, body) do
    case :gen_tcp.accept(listener) do
      {:ok, sock} ->
        :counters.add(hits, 1, 1)

        handler =
          spawn(fn ->
            receive do
              {:go, s} -> h1_serve_loop(s, body)
            end
          end)

        case :gen_tcp.controlling_process(sock, handler) do
          :ok -> send(handler, {:go, sock})
          {:error, _} -> :gen_tcp.close(sock)
        end

        h1_accept_loop(listener, hits, body)

      {:error, _} ->
        :ok
    end
  end

  defp h1_serve_loop(sock, body) do
    case read_h1_request(sock, <<>>) do
      :closed ->
        :ok

      {:ok, _head} ->
        resp =
          "HTTP/1.1 200 OK\r\n" <>
            "Content-Type: text/plain\r\n" <>
            "Content-Length: #{byte_size(body)}\r\n" <>
            "Connection: keep-alive\r\n\r\n" <> body

        _ = :gen_tcp.send(sock, resp)
        h1_serve_loop(sock, body)
    end
  end

  defp read_h1_request(sock, acc) do
    case :binary.match(acc, "\r\n\r\n") do
      {idx, 4} ->
        head = binary_part(acc, 0, idx)
        {:ok, head}

      :nomatch ->
        case :gen_tcp.recv(sock, 0, 30_000) do
          {:ok, bytes} -> read_h1_request(sock, acc <> bytes)
          {:error, _} -> :closed
        end
    end
  end
end
