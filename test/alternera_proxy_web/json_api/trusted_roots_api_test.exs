defmodule AlterneraProxyWeb.JsonApi.TrustedRootsApiTest do
  @moduledoc """
  The trust store on the JSON:API and as MCP tools (`SSL.TrustStoreApi`):
  the same answers, a super admin for the installation's list, the tenant
  tab's roles for a tenant's own, and an update applied only when it is the
  list the caller reviewed.

  `async: false`: every write rebuilds the VM-global trust snapshot, and the
  update test points the download at a local server through app env.
  """
  use AlterneraProxyWeb.ConnCase, async: false

  import AlterneraProxy.TestHelpers
  import AlterneraProxy.SSL.TrustedRootsFixtures

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Mcp.TrustStoreTools
  alias AlterneraProxy.SSL.TrustStore

  setup do
    previous = TrustStore.snapshot()

    on_exit(fn ->
      if previous, do: TrustStore.put_snapshot(previous), else: TrustStore.clear_snapshot()
      Licensing.delete_test_override(:features)
      Application.delete_env(:alternera_proxy, :trust_store_host_roots)
    end)

    Licensing.put_test_override(
      :features,
      Map.merge(Map.new(Licensing.configured_features()), %{
        super_admin_bypass: true,
        multi_user: true,
        scheduled_trust_updates: true
      })
    )

    [a, b, c, d | _] = sample_roots()
    # The host's store; d is a root it does not hold.
    Application.put_env(:alternera_proxy, :trust_store_host_roots, [a.der, b.der, c.der])
    {:ok, snapshot} = TrustStore.load()
    TrustStore.put_snapshot(snapshot)
    tenant = create_tenant()

    %{tenant: tenant, a: a, b: b, c: c, d: d}
  end

  defp key_conn(conn, user, role) do
    {:ok, api_key} =
      AlterneraProxy.Accounts.ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: user.id,
          name: "Key #{System.unique_integer([:positive])}",
          role: role,
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    conn
    |> put_req_header("authorization", "Bearer #{api_key.__metadata__[:plaintext_api_key]}")
    |> put_req_header("content-type", "application/vnd.api+json")
  end

  defp super_admin do
    id = System.unique_integer([:positive])
    create_user(%{email: "root-admin-#{id}@test.com", name: "Root #{id}", is_super_admin: true})
  end

  defp member(tenant, role) do
    user = create_user()
    create_membership(user, tenant, to_string(role))
    user
  end

  defp body(data), do: Jason.encode!(%{data: data})

  defp run(action, args, actor, tenant) do
    TrustStoreTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  describe "the installation's list on the JSON:API" do
    test "lists, turns a root off, blocks and unblocks", ctx do
      admin = fn -> key_conn(build_conn(), super_admin(), :super_admin) end

      assert %{"roots" => roots, "count" => 3, "settings" => %{"dropped_policy" => "flag"}} =
               admin.() |> get("/api/trusted-roots") |> json_response(200)

      assert %{"removed_by_mozilla" => false, "status" => "enabled"} =
               Enum.find(roots, &(&1["fingerprint"] == ctx.a.fingerprint_sha256))

      assert %{"status" => "disabled"} =
               admin.()
               |> post(
                 "/api/trusted-roots/status",
                 body(%{fingerprint: ctx.a.fingerprint_sha256, status: "disabled", note: "test"})
               )
               |> json_response(201)

      refute ctx.a.der in TrustStore.anchor_ders(nil)

      assert %{"count" => 3} =
               admin.() |> get("/api/trusted-roots?status=in_use") |> json_response(200)

      assert %{"roots" => [%{"fingerprint" => off}]} =
               admin.() |> get("/api/trusted-roots?status=disabled") |> json_response(200)

      assert off == ctx.a.fingerprint_sha256

      assert %{"status" => "disabled"} =
               admin.()
               |> post(
                 "/api/trusted-roots/status",
                 body(%{fingerprint: ctx.b.fingerprint_sha256, status: "removed"})
               )
               |> json_response(201)

      assert admin.()
             |> post(
               "/api/trusted-roots/status",
               body(%{fingerprint: ctx.b.fingerprint_sha256, status: "hidden"})
             )
             |> json_response(400)

      assert %{"id" => id, "fingerprint" => fp} =
               admin.()
               |> post("/api/trusted-roots/blocked", body(%{certificate: ctx.c.cert_pem}))
               |> json_response(201)

      assert fp == ctx.c.fingerprint_sha256
      assert MapSet.member?(TrustStore.distrusted(ctx.tenant.id), fp)

      assert %{"count" => 1} =
               admin.() |> get("/api/trusted-roots/blocked") |> json_response(200)

      admin.() |> delete("/api/trusted-roots/blocked/#{id}") |> json_response(200)
      refute MapSet.member?(TrustStore.distrusted(nil), fp)
    end

    test "a tenant admin's key is refused", ctx do
      conn = key_conn(build_conn(), member(ctx.tenant, "tenant_admin"), :tenant_admin)
      assert conn |> get("/api/trusted-roots") |> json_response(403)
    end

    test "the dropped-root policy saves, and is refused when unknown", _ctx do
      admin = fn -> key_conn(build_conn(), super_admin(), :super_admin) end

      assert %{"dropped_policy" => "disable"} =
               admin.()
               |> patch("/api/trusted-roots/options", body(%{dropped_policy: "disable"}))
               |> json_response(200)

      assert admin.()
             |> patch("/api/trusted-roots/options", body(%{dropped_policy: "ignore"}))
             |> json_response(400)
    end

    test "a schedule needs its licence", _ctx do
      admin = fn -> key_conn(build_conn(), super_admin(), :super_admin) end

      assert %{"check_interval" => "weekly"} =
               admin.()
               |> patch("/api/trusted-roots/options", body(%{check_interval: "weekly"}))
               |> json_response(200)

      Licensing.put_test_override(
        :features,
        Map.merge(Map.new(Licensing.configured_features()), %{
          super_admin_bypass: true,
          multi_user: true,
          scheduled_trust_updates: false
        })
      )

      assert admin.()
             |> patch("/api/trusted-roots/options", body(%{check_interval: "daily"}))
             |> json_response(400)
    end
  end

  describe "an update" do
    setup ctx do
      csv = removed_csv([ctx.a, ctx.d])

      start_supervised!(
        {Bandit,
         plug: {AlterneraProxy.ResponderPlug, &Plug.Conn.send_resp(&1, 200, csv)},
         port: 0,
         ip: :loopback,
         startup_log: false},
        id: :removed_list_server
      )
      |> ThousandIsland.listener_info()
      |> then(fn {:ok, {_ip, port}} ->
        Application.put_env(
          :alternera_proxy,
          :trusted_roots_removed_url,
          "http://127.0.0.1:#{port}/removed.csv"
        )
      end)

      on_exit(fn -> Application.delete_env(:alternera_proxy, :trusted_roots_removed_url) end)

      %{sha: :sha256 |> :crypto.hash(csv) |> Base.encode16(case: :lower)}
    end

    test "is checked, refused for another list, and applied for the one reviewed", ctx do
      admin = fn -> key_conn(build_conn(), super_admin(), :super_admin) end

      assert %{"removed" => removed, "restored" => [], "sha256" => sha, "current" => false} =
               admin.()
               |> post("/api/trusted-roots/check-update", body(%{}))
               |> json_response(201)

      assert sha == ctx.sha

      assert Enum.map(removed, &{&1["fingerprint"], &1["trusted"]}) == [
               {ctx.a.fingerprint_sha256, true},
               {ctx.d.fingerprint_sha256, false}
             ]

      assert admin.()
             |> post(
               "/api/trusted-roots/apply-update",
               body(%{sha256: String.duplicate("0", 64)})
             )
             |> json_response(400)

      assert {:ok, []} = TrustStore.list_roots()

      actor = with_api_key(super_admin(), :super_admin)

      assert {:ok, %{removed: [_, _], disabled: [], total: 2}} =
               run(:apply_trusted_roots_update, %{sha256: sha}, actor, ctx.tenant)

      assert {:ok, %{roots: roots, removed_still_trusted: 1}} =
               run(:list_trusted_roots, %{}, actor, ctx.tenant)

      assert %{removed_by_mozilla: true, mozilla_removed_in: "NSS 3.132, Firefox 160"} =
               Enum.find(roots, &(&1.fingerprint == ctx.a.fingerprint_sha256))

      # The list adds no root, and under the flag policy takes none away.
      assert length(TrustStore.anchor_ders(nil)) == 3

      assert %{"current" => true} =
               admin.()
               |> post("/api/trusted-roots/check-update", body(%{}))
               |> json_response(201)
    end
  end

  describe "the review of removed roots" do
    test "turns off or keeps the roots named, on the JSON:API and as a tool", ctx do
      {:ok, _} =
        TrustStore.apply_removed_list(removed_list([ctx.a, ctx.b, ctx.c]))

      admin = fn -> key_conn(build_conn(), super_admin(), :super_admin) end

      assert %{"decision" => "disable", "changed" => [_]} =
               admin.()
               |> post(
                 "/api/trusted-roots/review",
                 body(%{fingerprints: [ctx.a.fingerprint_sha256], decision: "disable"})
               )
               |> json_response(201)

      refute ctx.a.der in TrustStore.anchor_ders(nil)

      assert admin.()
             |> post(
               "/api/trusted-roots/review",
               body(%{fingerprints: [ctx.d.fingerprint_sha256], decision: "keep"})
             )
             |> json_response(400)

      actor = with_api_key(super_admin(), :super_admin)

      assert {:ok, %{changed: [_]}} =
               run(
                 :review_removed_roots,
                 %{fingerprints: [ctx.b.fingerprint_sha256], decision: "keep"},
                 actor,
                 ctx.tenant
               )

      assert {:ok, %{removed_still_trusted: 1, roots: roots}} =
               run(:list_trusted_roots, %{}, actor, ctx.tenant)

      assert %{kept_trusted: true} =
               Enum.find(roots, &(&1.fingerprint == ctx.b.fingerprint_sha256))
    end
  end

  describe "a tenant's own trust on the JSON:API" do
    test "a tenant admin turns a root off and blocks a certificate; a reader reads", ctx do
      base = "/api/tenants/#{ctx.tenant.id}/trusted-roots"
      admin = fn -> key_conn(build_conn(), member(ctx.tenant, "tenant_admin"), :tenant_admin) end

      assert %{"trusted" => false} =
               admin.()
               |> post(
                 "#{base}/trust",
                 body(%{fingerprint: ctx.a.fingerprint_sha256, trusted: false})
               )
               |> json_response(201)

      refute ctx.a.der in TrustStore.anchor_ders(ctx.tenant.id)
      assert ctx.a.der in TrustStore.anchor_ders(nil)

      assert %{"id" => id} =
               admin.()
               |> post("#{base}/blocked", body(%{certificate: ctx.c.fingerprint_sha256}))
               |> json_response(201)

      reader = key_conn(build_conn(), member(ctx.tenant, "log_viewer"), :log_viewer)
      assert %{"roots" => roots, "blocked" => [_]} = reader |> get(base) |> json_response(200)

      assert %{"trusted" => false, "off_reason" => "turned_off_for_this_tenant"} =
               Enum.find(roots, &(&1["fingerprint"] == ctx.a.fingerprint_sha256))

      assert %{"off_reason" => "blocked_for_this_tenant"} =
               Enum.find(roots, &(&1["fingerprint"] == ctx.c.fingerprint_sha256))

      admin.() |> delete("#{base}/blocked/#{id}") |> json_response(200)
      refute MapSet.member?(TrustStore.distrusted(ctx.tenant.id), ctx.c.fingerprint_sha256)
    end

    test "a tenant admin turns removed roots off for the tenant alone", ctx do
      {:ok, _} = TrustStore.apply_removed_list(removed_list([ctx.a]))
      base = "/api/tenants/#{ctx.tenant.id}/trusted-roots"
      admin = fn -> key_conn(build_conn(), member(ctx.tenant, "tenant_admin"), :tenant_admin) end

      assert %{
               "dropped_policy" => "inherit",
               "installation_dropped_policy" => "flag",
               "removed_still_trusted" => 1
             } = admin.() |> get(base) |> json_response(200)

      assert %{"dropped_policy" => "disable"} =
               admin.()
               |> patch("#{base}/options", body(%{dropped_policy: "disable"}))
               |> json_response(200)

      refute ctx.a.der in TrustStore.anchor_ders(ctx.tenant.id)
      assert ctx.a.der in TrustStore.anchor_ders(nil)

      assert %{"dropped_policy" => "disable", "removed_still_trusted" => 0, "roots" => roots} =
               admin.() |> get(base) |> json_response(200)

      assert %{"removed_by_mozilla" => true, "trusted" => false} =
               Enum.find(roots, &(&1["fingerprint"] == ctx.a.fingerprint_sha256))

      assert admin.()
             |> patch("#{base}/options", body(%{dropped_policy: "flag"}))
             |> json_response(400)

      reader = key_conn(build_conn(), member(ctx.tenant, "log_viewer"), :log_viewer)

      assert reader
             |> patch("#{base}/options", body(%{dropped_policy: "inherit"}))
             |> json_response(403)
    end

    test "a log viewer cannot write", ctx do
      conn = key_conn(build_conn(), member(ctx.tenant, "log_viewer"), :log_viewer)

      assert conn
             |> post(
               "/api/tenants/#{ctx.tenant.id}/trusted-roots/trust",
               body(%{fingerprint: ctx.a.fingerprint_sha256, trusted: false})
             )
             |> json_response(403)
    end

    test "a root blocked for the tenant is not switched", ctx do
      base = "/api/tenants/#{ctx.tenant.id}/trusted-roots"
      admin = fn -> key_conn(build_conn(), member(ctx.tenant, "tenant_admin"), :tenant_admin) end

      admin.()
      |> post("#{base}/blocked", body(%{certificate: ctx.a.fingerprint_sha256}))
      |> json_response(201)

      assert %{"errors" => [%{"detail" => detail}]} =
               admin.()
               |> post(
                 "#{base}/trust",
                 body(%{fingerprint: ctx.a.fingerprint_sha256, trusted: true})
               )
               |> json_response(400)

      assert detail =~ "blocklist"
    end
  end

  describe "the MCP tools" do
    test "are registered and offered to the right roles", ctx do
      tools = AlterneraProxy.Mcp |> AshAi.Info.tools() |> Enum.map(& &1.name)

      for tool <- ~w(list_trusted_roots set_trusted_root_status set_trusted_roots_options
                     list_blocked_certificates block_certificate unblock_certificate
                     review_removed_roots
                     check_trusted_roots_update apply_trusted_roots_update get_tenant_trust
                     set_tenant_root_trusted set_tenant_trust_options block_certificate_for_tenant
                     unblock_certificate_for_tenant)a do
        assert tool in tools
      end

      admin = with_api_key(super_admin(), :super_admin)
      assert {:ok, %{count: 3}} = run(:list_trusted_roots, %{}, admin, ctx.tenant)

      tenant_admin = member_with_key(ctx.tenant, :tenant_admin)
      assert {:error, _forbidden} = run(:list_trusted_roots, %{}, tenant_admin, ctx.tenant)

      assert {:ok, %{trusted: false}} =
               run(
                 :set_tenant_root_trusted,
                 %{fingerprint: ctx.b.fingerprint_sha256, trusted: false},
                 tenant_admin,
                 ctx.tenant
               )

      reader = member_with_key(ctx.tenant, :log_viewer)
      assert {:ok, %{roots: roots}} = run(:get_tenant_trust, %{}, reader, ctx.tenant)
      assert %{trusted: false} = Enum.find(roots, &(&1.fingerprint == ctx.b.fingerprint_sha256))

      assert {:error, _forbidden} =
               run(
                 :block_certificate_for_tenant,
                 %{certificate: ctx.c.fingerprint_sha256},
                 reader,
                 ctx.tenant
               )
    end
  end
end
