defmodule ReactiveProxyWeb.SystemControllerTenantGateTest do
  @moduledoc """
  The `/api/system/*` tenant gate. The pipeline proves only that the caller
  holds some valid user API key, so this plug is the whole of the cross-tenant
  protection: a tenant-scoped key must not reach another tenant's settings,
  caches, counters or stats.

  The decoy case is the one that matters. `update_tenant` takes its tenant as
  `id` while every other gated action takes it as `tenant_id`, so a gate that
  checked `id || tenant_id` could be satisfied by an `id` the action never
  reads, while the action operated on the `tenant_id` beside it.
  """
  use ReactiveProxyWeb.ConnCase, async: false

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Accounts.ApiKey

  setup %{conn: conn} do
    mine = create_tenant(%{name: "Gate Mine #{System.unique_integer([:positive])}"})
    victim = create_tenant(%{name: "Gate Victim #{System.unique_integer([:positive])}"})
    user = create_user()
    # The key's role is capped by its user's role in the tenant on every call.
    create_membership(user, mine, :tenant_admin)

    api_key =
      ApiKey
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: mine.id,
        user_id: user.id,
        name: "Gate Key #{System.unique_integer([:positive])}",
        role: :tenant_admin,
        expires_at: DateTime.utc_now() |> DateTime.add(365, :day)
      })
      |> Ash.create!(authorize?: false, tenant: mine.id)

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{api_key.__metadata__.plaintext_api_key}")
      |> put_req_header("content-type", "application/json")

    %{conn: conn, mine: mine, victim: victim}
  end

  # Every POST action the gate covers that reads the tenant as `tenant_id`.
  @tenant_id_routes [
    "/api/system/invalidate-settings-cache",
    "/api/system/invalidate-routing-rules-cache",
    "/api/system/invalidate-tests-cache",
    "/api/system/invalidate-all-caches",
    "/api/system/reset-rate-limits",
    "/api/system/reset-connection-count"
  ]

  describe "a decoy identifier cannot satisfy the gate" do
    test "an own-tenant id beside a victim tenant_id is refused", %{
      conn: conn,
      mine: mine,
      victim: victim
    } do
      for path <- @tenant_id_routes do
        response = post(conn, path, %{"id" => mine.id, "tenant_id" => victim.id})

        assert response.status == 403,
               "#{path} accepted a decoy id with a foreign tenant_id (got #{response.status})"

        assert Jason.decode!(response.resp_body)["error"] == "Tenant access denied"
      end
    end

    test "a decoy id on the stats route is refused", %{conn: conn, mine: mine, victim: victim} do
      # Query params merge into conn.params, so the path tenant and a decoy
      # `id` arrive side by side here too.
      response =
        get(conn, "/api/system/tenant-connection-stats/#{victim.id}?id=#{mine.id}")

      assert response.status == 403
    end
  end

  describe "the plain cross-tenant case stays refused" do
    test "a foreign tenant_id alone is refused", %{conn: conn, victim: victim} do
      for path <- @tenant_id_routes do
        response = post(conn, path, %{"tenant_id" => victim.id})

        assert response.status == 403, "#{path} allowed a foreign tenant_id"
      end
    end

    test "a foreign id alone is refused on update_tenant", %{conn: conn, victim: victim} do
      response = patch(conn, "/api/system/tenants/#{victim.id}", %{"redaction_enabled" => false})

      # PATCH, not PUT: the route is patch-only, so a PUT falls through to the
      # catch-all AshJsonApiRouter and answers 403 for an unrelated reason —
      # which is a green assertion that never reaches this gate. The error body
      # pins the refusal to the gate rather than to whatever else can 403.
      assert response.status == 403
      assert Jason.decode!(response.resp_body)["error"] == "Tenant access denied"
    end
  end

  describe "the caller's own tenant still works" do
    test "own tenant_id passes the gate", %{conn: conn, mine: mine} do
      for path <- @tenant_id_routes do
        response = post(conn, path, %{"tenant_id" => mine.id})

        refute response.status == 403,
               "#{path} refused the key's own tenant"
      end
    end

    test "own tenant repeated in both identifiers passes", %{conn: conn, mine: mine} do
      response =
        post(conn, "/api/system/invalidate-settings-cache", %{
          "id" => mine.id,
          "tenant_id" => mine.id
        })

      refute response.status == 403
    end

    test "the same tenant in two letter cases is one tenant, not a decoy", %{
      conn: conn,
      mine: mine
    } do
      # The gate cast only the parameter the route declares, and `Ecto.UUID.cast/1`
      # downcases; comparing the raw strings made a client that attaches
      # `tenant_id` beside the path `id` in a different case look like it had
      # named two tenants, and refused it.
      upper = String.upcase(mine.id)

      decoy_upper =
        post(conn, "/api/system/invalidate-settings-cache", %{
          "id" => upper,
          "tenant_id" => mine.id
        })

      decoy_lower =
        post(conn, "/api/system/invalidate-settings-cache", %{
          "id" => mine.id,
          "tenant_id" => upper
        })

      refute decoy_upper.status == 403
      refute decoy_lower.status == 403
    end

    test "the action is handed the canonical id, not the case the client sent", %{
      conn: conn,
      mine: mine
    } do
      # The gate casts before judging and `Ecto.UUID.cast/1` downcases, but the
      # action reads the parameter rather than the gate's verdict. A tenant id
      # is an ETS key in there (`:routing_rules_cache`), written under the
      # canonical form — so an upper-cased id used to authorize and then
      # invalidate nothing, and answer 200 about it.
      response =
        post(conn, "/api/system/invalidate-routing-rules-cache", %{
          "tenant_id" => String.upcase(mine.id)
        })

      assert response.status == 200
      assert Jason.decode!(response.resp_body)["tenant_id"] == mine.id
    end
  end
end
