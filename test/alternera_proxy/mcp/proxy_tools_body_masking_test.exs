defmodule AlterneraProxy.Mcp.ProxyToolsBodyMaskingTest do
  @moduledoc """
  MCP body-masking enforcement (`search_http_proxy_logs` body summaries and
  `get_http_exchange_body`, including `save_to_file`).

  Headers/query params were already masked on the MCP surface, but bodies were
  returned raw regardless of the tenant's `mask_body_patterns` — a recorded
  token-endpoint exchange handed out the real client_secret/access_token. Text
  bodies must now be masked per tenant patterns before leaving the server;
  binary bodies stay best-effort (unmasked), matching the UI's hex preview.
  """

  # SettingsCache is global state — keep this file sync.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Mcp.ProxyTools

  @secret "sup3r-s3cret-value"
  @token "eyJhbGciOiJSUzI1NiJ9.token-material"

  setup do
    tenant =
      create_tenant(%{
        mask_headers: [],
        mask_query_params: [],
        mask_body_patterns: [
          "client_secret=[^&\\s]*",
          "\"access_token\":\\s*\"[^\"]*\""
        ]
      })

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    exchange =
      AlterneraProxy.Proxy.HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "POST",
        url: "https://idp.example.com/token",
        status_code: 200,
        request_headers: %{"host" => "idp.example.com"},
        response_headers: %{"content-type" => "application/json"},
        request_storage_type: :inline_text,
        request_text_body: "grant_type=client_credentials&client_secret=#{@secret}",
        request_body_size: byte_size("grant_type=client_credentials&client_secret=#{@secret}"),
        request_content_type: "application/x-www-form-urlencoded",
        response_storage_type: :inline_text,
        response_text_body: ~s({"access_token":"#{@token}","expires_in":180}),
        response_body_size: byte_size(~s({"access_token":"#{@token}","expires_in":180})),
        response_content_type: "application/json",
        response_time_us: 1000,
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, tenant: tenant, exchange: exchange}
  end

  # MCP API-key authentication resolves the actor to the real User the key
  # belongs to, with the key in its Ash metadata
  # (`AlterneraProxy.Accounts.ApiKey.from_actor/1`): the ProxyTools policy
  # checks the actor's EFFECTIVE role (`AlterneraProxy.Accounts.EffectiveRole`,
  # the lower of the key's role and the user's current membership role), and
  # HttpExchange's read policy matches the user against `tenant.memberships`.
  defp run(action, args, tenant) do
    # log_viewer, not tenant_admin: this tool authorizes any real tenant
    # role, but a tenant_admin has UNMASKED view of recorded values
    # (AlterneraProxy.MaskingAccess) — this file is about masking being
    # applied, so the actor must qualify for the tool without also
    # qualifying to see the raw bodies.
    actor = member_with_key(tenant, :log_viewer)

    ProxyTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  test "search_http_proxy_logs masks body summaries per tenant patterns", %{tenant: tenant} do
    assert {:ok, %{logs: [log]}} = run(:search_http_proxy_logs, %{hours: 1}, tenant)

    refute log.request_body =~ @secret
    assert log.request_body =~ "grant_type=client_credentials"
    refute log.response.response_body =~ @token
  end

  test "get_http_exchange_body masks request and response text bodies", %{
    tenant: tenant,
    exchange: exchange
  } do
    assert {:ok, %{content: request_content}} =
             run(
               :get_http_exchange_body,
               %{exchange_id: exchange.id, body_type: "request"},
               tenant
             )

    refute request_content =~ @secret
    assert request_content =~ "grant_type=client_credentials"

    assert {:ok, %{content: response_content}} =
             run(
               :get_http_exchange_body,
               %{exchange_id: exchange.id, body_type: "response"},
               tenant
             )

    refute response_content =~ @token
    assert response_content =~ "expires_in"
  end

  test "save_to_file writes the masked body", %{tenant: tenant, exchange: exchange} do
    relative = "mcp_masking_test_#{System.unique_integer([:positive])}"
    expected = Path.join(export_dir(), relative)
    on_exit(fn -> File.rm(expected) end)

    assert {:ok, %{saved: true}} =
             run(
               :get_http_exchange_body,
               %{exchange_id: exchange.id, body_type: "request", save_to_file: relative},
               tenant
             )

    content = File.read!(expected)
    refute content =~ @secret
    assert content =~ "grant_type=client_credentials"
  end

  # save_to_file is client-supplied: an absolute path or a `..` escape used to
  # let an MCP caller write recorded body content anywhere the node can write.
  for {label, path} <- [
        {"an absolute path", "/tmp/mcp_escape_absolute.txt"},
        {"a parent-directory escape", "../mcp_escape_relative.txt"}
      ] do
    test "save_to_file rejects #{label}", %{tenant: tenant, exchange: exchange} do
      path = unquote(path)
      refute File.exists?(Path.expand(path, export_dir()))

      assert {:error, error} =
               run(
                 :get_http_exchange_body,
                 %{exchange_id: exchange.id, body_type: "request", save_to_file: path},
                 tenant
               )

      assert Exception.message(error) =~ "must be a relative path inside the export directory"
      refute File.exists?(Path.expand(path, export_dir()))
    end
  end

  defp export_dir do
    Application.get_env(:alternera_proxy, :storage_paths, [])[:mcp_export_dir] ||
      "priv/mcp_exports"
  end

  test "a tenant without body patterns still gets the raw body", %{
    tenant: tenant,
    exchange: exchange
  } do
    bare = %{tenant | mask_body_patterns: []}
    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, bare)

    assert {:ok, %{content: content}} =
             run(
               :get_http_exchange_body,
               %{exchange_id: exchange.id, body_type: "request"},
               tenant
             )

    assert content =~ @secret
  end
end
