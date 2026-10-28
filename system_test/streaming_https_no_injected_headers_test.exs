Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingHttpsNoInjectedHeadersTest do
  @moduledoc """
  T049 / FR-005 over HTTPS: the proxy MUST NOT inject `X-Forwarded-For`,
  `Via`, `X-Real-IP`, `X-Forwarded-Proto`, or `Forwarded` on the HTTPS
  byte-faithful path. The upstream sees only the headers the client sent.

  Mirrors `streaming_no_injected_headers_test.exs` for the
  CONNECT-MITM-then-TLS-upstream path. T047 (Caddy case test) covers a
  subset of these asserts in passing; this is the dedicated coverage.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :streaming

  alias AlterneraProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias AlterneraProxy.SystemTest.SystemTestHelper

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end)

    %{tenant: tenant}
  end

  test "no proxy-injected headers reach the upstream over HTTPS byte-faithful" do
    {upstream_port, server_task} = BF.start_tls_capture_upstream()

    request =
      [
        "GET /noinject HTTP/1.1\r\n",
        "Host: localhost:#{upstream_port}\r\n",
        "User-Agent: StreamingHttpsNoInjectTest/1.0\r\n",
        "Accept: */*\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, ssl_sock} = BF.connect_https_proxy("localhost", upstream_port)
    :ok = :ssl.send(ssl_sock, request)
    _ = BF.recv_tls_response(ssl_sock, 3_000)
    :ssl.close(ssl_sock)

    upstream_bytes = Task.await(server_task, 10_000)

    assert is_binary(upstream_bytes),
           "TLS upstream did not return captured bytes. Got: #{inspect(upstream_bytes)}"

    [head, _body] = :binary.split(upstream_bytes, "\r\n\r\n")
    header_lines = head |> String.split("\r\n") |> Enum.drop(1)

    forbidden = ["x-forwarded-for", "x-forwarded-proto", "x-real-ip", "via", "forwarded"]

    Enum.each(forbidden, fn name ->
      refute Enum.any?(header_lines, fn line ->
               case String.split(line, ":", parts: 2) do
                 [n, _] -> String.downcase(String.trim(n)) == name
                 _ -> false
               end
             end),
             "Found injected header #{inspect(name)} in upstream HTTPS request:\n#{head}"
    end)

    assert Enum.any?(header_lines, &String.starts_with?(&1, "User-Agent:")),
           "Expected client User-Agent to reach upstream"
  end
end

ExUnit.run()
