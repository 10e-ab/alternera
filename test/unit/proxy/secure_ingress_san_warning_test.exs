defmodule AlterneraProxy.Proxy.SecureIngressSanWarningTest do
  @moduledoc """
  Boot-time SAN-coverage advisory for the IN-APP GENERATED endpoint
  certificate (`SecureIngress.log_boot_status/0`).

  The certificate is generated exactly once — `ensure_provisioned/1` no-ops
  while an active row exists — so `SECURE_INGRESS_HOSTNAMES` set after that
  first boot never reaches it. Without this warning the only symptom is a
  client-side hostname-verification failure against a correctly pinned
  certificate. These tests pin both trigger shapes and, just as importantly,
  the two silent cases: a covered certificate and a loopback installation
  (every developer's boot, which must stay quiet).

  `async: false` — both the `:secure_ingress` config and the web endpoint's
  configured host are global application env.
  """

  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog
  import AlterneraProxy.SecureIngressTestHelpers, only: [put_secure_ingress_config: 1]

  alias AlterneraProxy.Proxy.SecureIngress
  alias AlterneraProxy.SSL.EndpointCertificateProvisioner, as: Provisioner

  setup do
    # The test env runs at `level: :none`, so nothing would reach capture_log.
    # Module-scoped rather than `Logger.configure/1` so other files keep their
    # own level (pkcs12_test's idiom).
    Logger.put_module_level(SecureIngress, :warning)
    on_exit(fn -> Logger.delete_module_level(SecureIngress) end)

    tmp_dir =
      Path.join(System.tmp_dir!(), "secure_ingress_san_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    # Process-scoped, so materialize/1 never touches the real priv/ssl dir.
    Provisioner.put_test_storage_dir(tmp_dir)

    :ok
  end

  # Generate + activate + materialize, so cert_paths/0 resolves to files on
  # disk exactly as it does on a real generated boot.
  defp provision!(hostnames) do
    {:ok, _cert} = Provisioner.ensure_provisioned(hostnames: hostnames)
    %{certfile: _, keyfile: _} = Provisioner.materialized_paths()
    :ok
  end

  # Replace the endpoint's `:url` wholesale, including with shapes Phoenix
  # would never produce.
  defp put_raw_endpoint_url(url) do
    original = Application.get_env(:alternera_proxy, AlterneraProxyWeb.Endpoint, [])

    Application.put_env(
      :alternera_proxy,
      AlterneraProxyWeb.Endpoint,
      Keyword.put(original, :url, url)
    )

    on_exit(fn ->
      Application.put_env(:alternera_proxy, AlterneraProxyWeb.Endpoint, original)
    end)

    :ok
  end

  defp put_web_host(host) do
    original = Application.get_env(:alternera_proxy, AlterneraProxyWeb.Endpoint, [])

    Application.put_env(
      :alternera_proxy,
      AlterneraProxyWeb.Endpoint,
      Keyword.put(original, :url, Keyword.put(Keyword.get(original, :url, []), :host, host))
    )

    on_exit(fn ->
      Application.put_env(:alternera_proxy, AlterneraProxyWeb.Endpoint, original)
    end)

    :ok
  end

  describe "configured hostnames the generated certificate does not cover" do
    test "warns, naming the missing hostname and the fact that it is never re-issued" do
      provision!(["localhost"])
      put_secure_ingress_config(hostnames: ["proxy.example.com"])

      log = capture_log(&SecureIngress.log_boot_status/0)

      assert log =~ "does not cover"
      assert log =~ "proxy.example.com"

      # The actionable half: changing the env var alone fixes nothing.
      assert log =~ "never re-issued"
      assert log =~ "SECURE_INGRESS_CERTFILE/KEYFILE"
    end

    test "stays quiet when every configured hostname is covered" do
      provision!(["proxy.example.com", "localhost"])
      put_secure_ingress_config(hostnames: ["proxy.example.com"])

      log = capture_log(&SecureIngress.log_boot_status/0)

      refute log =~ "does not cover"
      refute log =~ "only covers"
    end
  end

  describe "hostile configuration cannot break the listener" do
    test "a malformed endpoint url does not raise out of log_boot_status/0" do
      provision!(["localhost"])

      # `url:` as a string rather than a keyword list. log_boot_status/0 runs
      # inside HttpProxyServer.init/1, so a raise here would leave the proxy
      # in a supervisor restart loop over an advisory log line.
      put_raw_endpoint_url("https://proxy.example.com")

      log = capture_log(fn -> assert SecureIngress.log_boot_status() == :ok end)

      # Unreadable evidence about where the install is served means the
      # advisory stays quiet rather than guessing.
      refute log =~ "only covers"
    end

    test "blank configured hostnames are ignored, as the generator ignores them" do
      provision!(["proxy.example.com"])
      put_secure_ingress_config(hostnames: ["proxy.example.com", "", "   "])

      log = capture_log(&SecureIngress.log_boot_status/0)

      refute log =~ "does not cover"
    end
  end

  describe "loopback-only certificate on a remotely-served installation" do
    test "warns when the web host is not loopback and no hostnames are configured" do
      provision!(["localhost"])
      put_web_host("proxy.example.com")

      log = capture_log(&SecureIngress.log_boot_status/0)

      assert log =~ "only covers"
      assert log =~ "proxy.example.com"
      assert log =~ "SECURE_INGRESS_HOSTNAMES"
    end

    test "stays quiet on a loopback installation — the ordinary dev boot" do
      provision!(["localhost"])
      put_web_host("localhost")

      log = capture_log(&SecureIngress.log_boot_status/0)

      refute log =~ "only covers"
      refute log =~ "does not cover"
    end
  end
end
