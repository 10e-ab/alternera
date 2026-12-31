defmodule Alternera.Mcp.ProxyToolsBodyMaskingTest do
  @moduledoc """
  MCP body-masking enforcement (`search_http_proxy_logs` body summaries and
  `get_http_exchange_body`, including `save_to_file`).

  Headers/query params were already masked on the MCP surface, but bodies were
  returned raw regardless of the tenant's `mask_body_patterns` — a recorded
  token-endpoint exchange handed out the real client_secret/access_token.
  Every body is masked per tenant patterns before leaving the server, one
  whose content type says it is binary included.
  """

  # SettingsCache is global state — keep this file sync.
  use Alternera.DataCase, async: false

  import Alternera.TestHelpers
  import Alternera.ListFixtures, only: [create_http_exchange: 2]

  alias Alternera.Accounts.ApiKey
  alias Alternera.Mcp.ProxyTools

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

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    exchange =
      Alternera.Proxy.HttpExchange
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
  # (`ApiKey.from_actor/1`): the ProxyTools policy
  # checks the actor's EFFECTIVE role (`Alternera.Accounts.EffectiveRole`,
  # the lower of the key's role and the user's current membership role), and
  # HttpExchange's read policy matches the user against `tenant.memberships`.
  defp run(action, args, tenant, role \\ :log_viewer) do
    # log_viewer, not tenant_admin: this tool authorizes any real tenant
    # role, but a tenant_admin has UNMASKED view of recorded values
    # (Alternera.MaskingAccess) — this file is about masking being
    # applied, so the actor must qualify for the tool without also
    # qualifying to see the raw bodies.
    actor = member_with_key(tenant, role)

    ProxyTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  test "search_http_proxy_logs masks body summaries per tenant patterns", %{tenant: tenant} do
    assert {:ok, %{logs: [log]}} = run(:search_http_proxy_logs, %{hours: 1, detail: true}, tenant)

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

  # The type is the peer's word: a login form is multipart, and JSON may
  # come as octet-stream. It decides the encoding, not the masking.
  for type <- ["multipart/form-data; boundary=x", "application/octet-stream"] do
    test "get_http_exchange_body masks a #{type} body", %{tenant: tenant} do
      exchange =
        create_http_exchange(tenant, %{
          method: "POST",
          request_storage_type: :inline_text,
          request_text_body: "--x client_secret=#{@secret} --x",
          request_body_size: byte_size("--x client_secret=#{@secret} --x"),
          request_content_type: unquote(type)
        })

      args = %{exchange_id: exchange.id, body_type: "request"}

      assert {:ok, %{content: content, encoding: "base64"}} =
               run(:get_http_exchange_body, args, tenant)

      refute Base.decode64!(content) =~ @secret

      assert {:ok, %{content: content}} =
               run(:get_http_exchange_body, args, tenant, :tenant_admin)

      assert Base.decode64!(content) =~ @secret
    end
  end

  test "save_to_file writes the masked body", %{tenant: tenant, exchange: exchange} do
    relative = "mcp_masking_test_#{System.unique_integer([:positive])}"
    expected = Path.join([export_dir(), tenant.id, relative])
    on_exit(fn -> File.rm_rf(Path.join(export_dir(), tenant.id)) end)

    assert {:ok, %{saved: true, file_path: shown}} =
             run(
               :get_http_exchange_body,
               %{exchange_id: exchange.id, body_type: "request", save_to_file: relative},
               tenant,
               :developer
             )

    # The path under the export root, in the tenant's own folder; where the
    # root is on the server is not said.
    assert shown == Path.join(tenant.id, relative)

    content = File.read!(expected)
    refute content =~ @secret
    assert content =~ "grant_type=client_credentials"
  end

  describe "save_to_file keeps to its tenant's folder and its limits" do
    setup %{tenant: tenant} do
      limits = Application.get_env(:alternera, :mcp_export_limits)

      on_exit(fn ->
        File.rm_rf(Path.join(export_dir(), tenant.id))

        if limits,
          do: Application.put_env(:alternera, :mcp_export_limits, limits),
          else: Application.delete_env(:alternera, :mcp_export_limits)
      end)

      :ok
    end

    defp save(tenant, exchange, name, body_type \\ "request") do
      run(
        :get_http_exchange_body,
        %{exchange_id: exchange.id, body_type: body_type, save_to_file: name},
        tenant,
        :developer
      )
    end

    # A log viewer only reads; the files land on a volume all tenants share.
    test "a log viewer may not save a file", %{tenant: tenant, exchange: exchange} do
      assert {:error, error} =
               run(
                 :get_http_exchange_body,
                 %{exchange_id: exchange.id, body_type: "request", save_to_file: "lv.txt"},
                 tenant
               )

      assert Exception.message(error) =~ "developer role or above"
      refute File.exists?(Path.join([export_dir(), tenant.id, "lv.txt"]))
    end

    test "a name already taken is refused, not written over", %{
      tenant: tenant,
      exchange: exchange
    } do
      assert {:ok, %{saved: true}} = save(tenant, exchange, "taken.txt")
      path = Path.join([export_dir(), tenant.id, "taken.txt"])
      before = File.read!(path)

      assert {:error, error} = save(tenant, exchange, "taken.txt", "response")
      assert Exception.message(error) =~ "A file of that name exists"
      assert File.read!(path) == before
    end

    test "another tenant's file of the same name is another file", %{
      tenant: tenant,
      exchange: exchange
    } do
      other = Path.join([export_dir(), Ecto.UUID.generate(), "shared-name.txt"])
      File.mkdir_p!(Path.dirname(other))
      File.write!(other, "the other tenant's export")
      on_exit(fn -> File.rm_rf(Path.dirname(other)) end)

      assert {:ok, %{saved: true}} = save(tenant, exchange, "shared-name.txt")
      assert File.read!(other) == "the other tenant's export"
      assert File.exists?(Path.join([export_dir(), tenant.id, "shared-name.txt"]))
      refute File.exists?(Path.join(export_dir(), "shared-name.txt"))
    end

    test "a save that fails leaves no folder, and a deep or long path is refused", %{
      tenant: tenant,
      exchange: exchange
    } do
      root = Path.join(export_dir(), tenant.id)

      for path <- ["d1/" <> String.duplicate("x", 300), "a/b/c/d/e.txt"] do
        assert {:error, error} = save(tenant, exchange, path)
        assert Exception.message(error) =~ "4 parts"
      end

      refute File.exists?(root)

      # The name is taken by a folder, so the write fails after its own
      # folders are made; the one that was there stays.
      assert {:ok, _} = save(tenant, exchange, "kept/1.txt")
      assert {:error, _} = save(tenant, exchange, "kept/1.txt/new/2.txt")
      assert File.ls!(root) == ["kept"]
      assert File.ls!(Path.join(root, "kept")) == ["1.txt"]
    end

    test "a full folder refuses further saves, by files and by bytes", %{
      tenant: tenant,
      exchange: exchange
    } do
      # A folder counts as a file.
      Application.put_env(:alternera, :mcp_export_limits, max_files: 4)
      assert {:ok, _} = save(tenant, exchange, "a/1.txt")
      assert {:ok, _} = save(tenant, exchange, "b/2.txt")
      assert {:error, error} = save(tenant, exchange, "c/3.txt")
      assert Exception.message(error) =~ "export folder is full"
      refute File.exists?(Path.join([export_dir(), tenant.id, "c/3.txt"]))

      Application.put_env(:alternera, :mcp_export_limits, max_bytes: 10)
      assert {:error, error} = save(tenant, exchange, "d.txt")
      assert Exception.message(error) =~ "no room"
      refute File.exists?(Path.join([export_dir(), tenant.id, "d.txt"]))
    end

    test "the assistant's conversation key may not save a file", %{
      tenant: tenant,
      exchange: exchange
    } do
      actor = member_with_key(tenant, :tenant_admin)
      key = ApiKey.from_actor(actor)

      as_assistant =
        Ash.Resource.put_metadata(
          actor,
          :api_key,
          Map.put(key, :conversation_id, Ecto.UUID.generate())
        )

      assert {:error, error} =
               ProxyTools
               |> Ash.ActionInput.for_action(
                 :get_http_exchange_body,
                 %{exchange_id: exchange.id, body_type: "request", save_to_file: "x.txt"},
                 actor: as_assistant,
                 tenant: tenant.id
               )
               |> Ash.run_action()

      assert Exception.message(error) =~ "not available to the assistant"
      refute File.exists?(Path.join([export_dir(), tenant.id, "x.txt"]))
    end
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
                 tenant,
                 :developer
               )

      assert Exception.message(error) =~ "must be a relative path inside the export directory"
      # Where the export directory is on the server is not disclosed.
      refute Exception.message(error) =~ Path.expand(export_dir())
      refute File.exists?(Path.expand(path, export_dir()))
    end
  end

  defp export_dir do
    Application.get_env(:alternera, :storage_paths, [])[:mcp_export_dir] ||
      "priv/mcp_exports"
  end

  test "a tenant without body patterns still gets the raw body", %{
    tenant: tenant,
    exchange: exchange
  } do
    bare = %{tenant | mask_body_patterns: []}
    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, bare)

    assert {:ok, %{content: content}} =
             run(
               :get_http_exchange_body,
               %{exchange_id: exchange.id, body_type: "request"},
               tenant
             )

    assert content =~ @secret
  end
end
