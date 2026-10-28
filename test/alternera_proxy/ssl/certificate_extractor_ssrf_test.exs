defmodule AlterneraProxy.SSL.CertificateExtractorSsrfTest do
  @moduledoc """
  "Extract certificate from host" dials a host and port the user types, from
  the application host. It goes through the same guard as every other
  outbound dial: an internal address is refused before anything connects,
  and so is one of the proxy's own listeners.
  """

  # async: false — empties `:ssrf_connect_allowlist`, which is VM-global
  # application env (see `H1ConnectionSsrfTest`).
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.Streaming.SelfLoopGuard
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxy.SSL.CertificateExtractor
  alias AlterneraProxy.Test.MtlsFixtures

  setup do
    server = MtlsFixtures.mtls_server(client_auth: :none)
    on_exit(server.stop)
    %{server: server}
  end

  defp without_allowlist(fun) do
    previous = Application.get_env(:alternera_proxy, :ssrf_connect_allowlist, [])
    Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, [])

    try do
      fun.()
    after
      Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, previous)
    end
  end

  test "an allowlisted loopback host is reached", %{server: server} do
    assert {:ok, %{pem: "-----BEGIN CERTIFICATE-----" <> _}} =
             CertificateExtractor.extract_from_host("127.0.0.1", server.port, 5_000)
  end

  test "a loopback host is refused when it is not allowlisted, and is not dialed",
       %{server: server} do
    without_allowlist(fn ->
      assert {:error, "Destination not permitted"} =
               CertificateExtractor.extract_from_host("127.0.0.1", server.port, 2_000)
    end)

    assert server.events.() == []
  end

  # The guard knows the proxy's ports from configuration, so the configured
  # forward port is the one to ask about: `HttpProxyServer.bound_port/0` is
  # whatever ephemeral port the last test listener was given.
  test "the proxy's own forward port is refused" do
    port = Defaults.server_port()
    assert SelfLoopGuard.points_to_self?("127.0.0.1", port), "precondition: the configured port"

    assert {:error, "Destination not permitted"} =
             CertificateExtractor.extract_from_host("127.0.0.1", port, 2_000)
  end
end
