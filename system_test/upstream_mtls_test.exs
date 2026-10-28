# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Reuse the feature-028 certificate fixture builder (chain generation,
# encrypted-key variants, in-test mTLS server). Not compiled in dev env,
# so it is loaded explicitly here.
Code.require_file("test/support/mtls_fixtures.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.UpstreamMtlsTest do
  @moduledoc """
  T025 — end-to-end validation of upstream mTLS client certificates
  against the LIVE proxy (quickstart.md §§2–6):

    §2 baseline: an mTLS-demanding upstream fails without an identity
    §3 MCP upload: metadata-only responses, encrypted-key variants,
       distinct error codes, never any key material
    §4 traffic succeeds; the upstream's peercert proves the FULL chain
       (leaf + intermediate) was transmitted
    §5 lifecycle: deactivate stops presentation (no restart, no manual
       pool flush), activate resumes
    §6 rejection visibility: classified failure, immediate and identical
       on repeat (no pooled zombie, no retry churn)

  Upstream-H2 identity presentation is covered by
  test/integration/upstream_mtls_pool_isolation_test.exs (H2 holder
  keys); the client-side `--http2` pass stays in the manual quickstart
  runbook (§4).

  Identities are uploaded through the live MCP endpoint on purpose: the
  create/update write hooks then run in the PROXY's BEAM, so its
  ClientIdentityStore refreshes synchronously — no cross-node cache
  wait.

  Run with:
      ./system_test/run_system_test.sh system_test/upstream_mtls_test.exs
  Requires: proxy on :8888, Phoenix on :4000 (dev defaults).
  """

  use ExUnit.Case, async: false

  @moduletag :system_test

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.Test.MtlsFixtures

  @phoenix_port System.get_env("PHOENIX_PORT", "4000")
  @mcp_url "http://localhost:#{@phoenix_port}/mcp"

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    unless phoenix_running do
      raise "Phoenix must be running on port #{@phoenix_port} for the MCP upload steps"
    end

    Authenticator.init_cache()

    {:ok, fx: MtlsFixtures.fixtures()}
  end

  setup %{fx: fx} do
    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()

    # The in-test upstream's server cert is under its own throwaway root —
    # the proxy dials it with verification skipped for localhost.
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

    on_exit(fn ->
      delete_all_client_certs(api_key)
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end)

    %{tenant: tenant, api_key: api_key, fx: fx}
  end

  # ---------------------------------------------------------------------------
  # MCP helpers (pattern: system_test/mcp_tools_test.exs)
  # ---------------------------------------------------------------------------

  defp mcp_call(tool_name, arguments, api_key) do
    case Req.post(@mcp_url,
           json: %{
             jsonrpc: "2.0",
             id: System.unique_integer([:positive]),
             method: "tools/call",
             params: %{name: tool_name, arguments: %{input: arguments}}
           },
           headers: [
             {"authorization", "Bearer #{api_key}"},
             {"content-type", "application/json"}
           ]
         ) do
      {:ok, resp} -> resp
      {:error, reason} -> raise "MCP request failed: #{inspect(reason)}"
    end
  end

  defp mcp_result_text(resp) do
    assert resp.status == 200, "Expected 200, got #{resp.status}: #{inspect(resp.body)}"
    result = resp.body["result"]
    assert is_map(result), "Expected result map, got: #{inspect(resp.body)}"
    [%{"text" => text} | _] = result["content"]
    {result["isError"] == true, text}
  end

  defp assert_mcp_success(resp) do
    {is_error, text} = mcp_result_text(resp)
    refute is_error, "Expected MCP success, got error: #{text}"
    Jason.decode!(text)
  end

  defp assert_mcp_error(resp, code_fragment) do
    {is_error, text} = mcp_result_text(resp)
    assert is_error, "Expected MCP error mentioning #{inspect(code_fragment)}, got: #{text}"
    assert text =~ code_fragment, "Expected error code #{inspect(code_fragment)} in: #{text}"
    text
  end

  defp create_identity(api_key, fx, overrides \\ %{}) do
    args =
      Map.merge(
        %{
          name: "sys-mtls-#{System.unique_integer([:positive])}",
          cert_pem: fx.client.cert_pem,
          chain_pem: fx.client.chain_pem,
          key_pem: fx.client.key_pem_plain,
          host_patterns: ["localhost"]
        },
        overrides
      )

    mcp_call("create_upstream_client_cert", args, api_key)
  end

  defp delete_all_client_certs(api_key) do
    case mcp_call("list_upstream_client_certs", %{}, api_key) do
      %{status: 200} = resp ->
        {is_error, text} = mcp_result_text(resp)

        unless is_error do
          for cert <- Jason.decode!(text)["upstream_client_certificates"] || [] do
            mcp_call("delete_upstream_client_cert", %{certificate_id: cert["id"]}, api_key)
          end
        end

      _other ->
        :ok
    end
  end

  # One HTTPS request through the live proxy to the in-test upstream.
  # Returns {:ok, response} | :unreachable (dial failures can surface as a
  # 5xx response OR as a torn-down MITM connection depending on timing).
  defp proxied_get(port) do
    case SystemTestHelper.make_proxy_request_bounded(
           [to: "https://localhost:#{port}/", method: :get],
           15_000
         ) do
      {:ok, response, _test_id} -> {:ok, response}
      :unreachable -> :unreachable
    end
  end

  defp assert_proxied_failure(port) do
    case proxied_get(port) do
      {:ok, response} ->
        assert response.status >= 500,
               "expected the request to fail, got status #{response.status}"

      :unreachable ->
        :ok
    end
  end

  # ---------------------------------------------------------------------------
  # §2 baseline
  # ---------------------------------------------------------------------------

  test "baseline: mTLS-demanding upstream fails without an identity", %{api_key: api_key} do
    delete_all_client_certs(api_key)
    server = MtlsFixtures.mtls_server(client_auth: :required, trust: :client_root)
    on_exit(server.stop)

    assert_proxied_failure(server.port)

    # The upstream refused at handshake — it never saw a client cert.
    assert Enum.any?(server.events.(), &match?({:handshake_error, _}, &1)),
           "expected a server-side handshake error, got: #{inspect(server.events.())}"
  end

  # ---------------------------------------------------------------------------
  # §3 MCP upload
  # ---------------------------------------------------------------------------

  test "MCP upload: metadata only, encrypted variants, distinct error codes", %{
    api_key: api_key,
    fx: fx
  } do
    # Plaintext key: success, metadata only.
    result = assert_mcp_success(create_identity(api_key, fx))
    assert result["fingerprint_sha256"] == fx.client.fingerprint_sha256
    assert result["subject"] != nil
    assert result["valid_until"] != nil
    assert result["active"] == true

    raw = Jason.encode!(result)
    refute raw =~ "PRIVATE KEY"
    refute Map.has_key?(result, "key_pem")
    refute Map.has_key?(result, "key_pem_encrypted")

    # Encrypted key + password: success, same leaf.
    result2 =
      assert_mcp_success(
        create_identity(api_key, fx, %{
          key_pem: fx.client.key_pem_traditional_encrypted,
          key_password: MtlsFixtures.password(),
          host_patterns: ["encrypted-variant.example.com"]
        })
      )

    assert result2["fingerprint_sha256"] == fx.client.fingerprint_sha256

    # Encrypted key, no password.
    create_identity(api_key, fx, %{key_pem: fx.client.key_pem_traditional_encrypted})
    |> assert_mcp_error("password_required")

    # Wrong password.
    create_identity(api_key, fx, %{
      key_pem: fx.client.key_pem_traditional_encrypted,
      key_password: "definitely-wrong"
    })
    |> assert_mcp_error("wrong_password")

    # Key from a different certificate.
    {key_type, key_der} = fx.server.key
    key_entity = :public_key.der_decode(key_type, key_der)
    other_key = :public_key.pem_encode([:public_key.pem_entry_encode(key_type, key_entity)])

    error_text =
      create_identity(api_key, fx, %{key_pem: other_key})
      |> assert_mcp_error("key_mismatch")

    refute error_text =~ "PRIVATE KEY"
  end

  # ---------------------------------------------------------------------------
  # §4 traffic succeeds with the identity — chain provably transmitted
  # ---------------------------------------------------------------------------

  test "identity is presented and the upstream sees the full chain", %{
    api_key: api_key,
    fx: fx
  } do
    assert_mcp_success(create_identity(api_key, fx))

    server = MtlsFixtures.mtls_server(client_auth: :required, trust: :client_root)
    on_exit(server.stop)

    assert {:ok, response} = proxied_get(server.port)
    assert response.status == 200

    # The server trusts ONLY the root, so this handshake can succeed only
    # if the intermediate travelled with the leaf.
    assert [{:handshake_ok, peer_der} | _] =
             Enum.filter(server.events.(), &match?({:handshake_ok, _}, &1))

    assert is_binary(peer_der)
    assert MtlsFixtures.cert_cn(peer_der) == MtlsFixtures.cert_cn(fx.client.cert_der)
  end

  # ---------------------------------------------------------------------------
  # §5 lifecycle
  # ---------------------------------------------------------------------------

  test "deactivate stops presentation immediately; activate resumes", %{
    api_key: api_key,
    fx: fx
  } do
    created = assert_mcp_success(create_identity(api_key, fx))
    cert_id = created["id"]

    server = MtlsFixtures.mtls_server(client_auth: :required, trust: :client_root)
    on_exit(server.stop)

    assert {:ok, %{status: 200}} = proxied_get(server.port)

    # Deactivate: the next dial uses an identity-less pool key — no
    # restart, no manual pool flush.
    deactivated =
      assert_mcp_success(
        mcp_call("deactivate_upstream_client_cert", %{certificate_id: cert_id}, api_key)
      )

    assert deactivated["active"] == false
    assert_proxied_failure(server.port)

    # Activate: presentation resumes.
    activated =
      assert_mcp_success(
        mcp_call("activate_upstream_client_cert", %{certificate_id: cert_id}, api_key)
      )

    assert activated["active"] == true
    assert {:ok, %{status: 200}} = proxied_get(server.port)
  end

  # ---------------------------------------------------------------------------
  # §6 rejection visibility
  # ---------------------------------------------------------------------------

  test "rejecting upstream: immediate, identical failures — no pooled zombie", %{
    api_key: api_key,
    fx: fx
  } do
    assert_mcp_success(create_identity(api_key, fx))

    # This server trusts the WRONG root: the presented identity is
    # rejected at/right after the handshake, classified upstream-side as
    # {:client_cert_rejected, host, fp} (see docs/user/certificates.md,
    # "When an upstream rejects or demands a client certificate").
    server = MtlsFixtures.mtls_server(client_auth: :required, trust: :wrong_root)
    on_exit(server.stop)

    for attempt <- 1..3 do
      {elapsed_us, _} = :timer.tc(fn -> assert_proxied_failure(server.port) end)

      # Non-retryable classification: each attempt fails promptly, with no
      # retry churn keeping the connection attempt alive for seconds.
      assert elapsed_us < 10_000_000,
             "attempt #{attempt} took #{div(elapsed_us, 1000)}ms — retry churn?"
    end

    # And a repeat still fails identically — nothing poisoned entered the
    # pool to produce an intermittent success.
    assert_proxied_failure(server.port)
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
