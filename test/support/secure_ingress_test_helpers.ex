defmodule ReactiveProxy.SecureIngressTestHelpers do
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

  alias ReactiveProxy.Proxy.HttpProxyServer
  alias ReactiveProxy.Test.MtlsFixtures

  @doc """
  Start the forward-proxy listener on an ephemeral port. Returns
  `%{port: port}`. Stopped automatically via `start_supervised!`.
  """
  def start_forward_proxy!(opts \\ []) do
    accept_workers = Keyword.get(opts, :accept_workers, 2)

    _pid =
      ExUnit.Callbacks.start_supervised!(
        {HttpProxyServer, [port: 0, accept_workers: accept_workers]}
      )

    %{port: HttpProxyServer.bound_port()}
  end

  @doc """
  Merge overrides into `config :reactive_proxy, :secure_ingress` for the
  duration of the test (restored on exit). Keys: `:plaintext`, `:certfile`,
  `:keyfile`.
  """
  def put_secure_ingress_config(overrides) when is_list(overrides) do
    original = Application.get_env(:reactive_proxy, :secure_ingress, [])
    Application.put_env(:reactive_proxy, :secure_ingress, Keyword.merge(original, overrides))

    ExUnit.Callbacks.on_exit(fn ->
      Application.put_env(:reactive_proxy, :secure_ingress, original)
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
    original = Application.get_env(:reactive_proxy, :storage_paths, [])

    dir =
      Path.join(
        System.tmp_dir!(),
        "secure_ingress_ssl_base_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)

    Application.put_env(
      :reactive_proxy,
      :storage_paths,
      Keyword.put(original, :ca_cert_file, Path.join(dir, "ca-cert.pem"))
    )

    ExUnit.Callbacks.on_exit(fn ->
      Application.put_env(:reactive_proxy, :storage_paths, original)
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
    key = {ReactiveProxy.Licensing, :boot_features}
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
end
