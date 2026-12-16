defmodule AlterneraWeb.TenantShow.ClientAccessTest do
  @moduledoc """
  Which pipelines a client may run (`TenantShow.ClientAccess`): its own
  and its wrappers' access blocks, open pipelines counted, and the Clients
  tab's "Pipelines it can run" modal.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Pipelines.Pipeline
  alias AlterneraWeb.PipelinesLive.Editor.AccessFields
  alias AlterneraWeb.TenantShow.ClientAccess

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "client-access-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    ada =
      create_client(tenant, %{
        display_name: "Ada",
        groups: ["partners"],
        token_scopes: ["orders:read"]
      })

    bo = create_client(tenant, %{display_name: "Bo"})

    {:ok, conn: log_in_user(conn, user), user: user, tenant: tenant, ada: ada, bo: bo}
  end

  defp pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "P #{System.unique_integer([:positive])}",
          host_pattern: "shop.example.com",
          priority: 50,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  describe "load/3" do
    test "sorts the pipelines into let in, refused and open", %{
      tenant: tenant,
      user: user,
      ada: ada,
      bo: bo
    } do
      _open = pipeline(tenant, %{name: "open"})
      by_group = pipeline(tenant, %{name: "by group", access_groups: ["partners"]})

      by_name =
        pipeline(tenant, %{
          name: "by name",
          access_clients: [ada.id],
          access_scopes: ["orders:read", "orders:write"]
        })

      _disabled = pipeline(tenant, %{name: "disabled", enabled: false, access_groups: ["ops"]})
      refused = pipeline(tenant, %{name: "refused", access_groups: ["ops"]})
      # Only ever called, and a called pipeline's block is not checked.
      _private = pipeline(tenant, %{name: "private", private: true, access_groups: ["ops"]})
      _private_open = pipeline(tenant, %{name: "private open", private: true})

      assert {:ok, access} = ClientAccess.load(ada, tenant.id, user)
      assert access.open == 1
      assert Enum.map(access.allowed, & &1.id) == [by_group.id, by_name.id]
      assert [%{id: refused_id, by: ["its own block"]}] = access.refused
      assert refused_id == refused.id

      [group_row, name_row] = access.allowed
      assert group_row.via == ["group partners"]
      assert name_row.via == ["named"]
      assert name_row.scopes == ["orders:read", "orders:write"]
      assert name_row.missing_scopes == ["orders:write"]

      assert {:ok, %{allowed: []} = for_bo} = ClientAccess.load(bo, tenant.id, user)
      assert length(for_bo.refused) == 3
      assert access.active? and for_bo.active?
    end

    test "an inactive client is told it cannot sign in", %{ada: ada} do
      blocked = %{
        id: "p1",
        name: "by group",
        enabled: true,
        access_groups: ["partners"],
        access_clients: [],
        access_scopes: []
      }

      access = ClientAccess.evaluate(%{ada | active: false}, [blocked])
      refute access.active?
      assert [%{id: "p1"}] = access.allowed

      html = render_component(&ClientAccess.access_panel/1, id: "access", access: {:ok, access})
      assert html =~ ~s(id="access-inactive")

      html =
        render_component(&ClientAccess.access_panel/1,
          id: "access",
          access: {:ok, ClientAccess.evaluate(ada, [blocked])}
        )

      refute html =~ ~s(id="access-inactive")
    end

    test "a wrapper's block applies to the pipelines inside it", %{
      tenant: tenant,
      user: user,
      ada: ada,
      bo: bo
    } do
      _gate =
        pipeline(tenant, %{
          name: "gate",
          priority: 10,
          access_groups: ["partners"],
          implementation: [%{"id" => "next", "type" => "continue"}]
        })

      inner = pipeline(tenant, %{name: "inner"})

      assert {:ok, access} = ClientAccess.load(ada, tenant.id, user)
      assert %{via: ["group partners (gate)"]} = Enum.find(access.allowed, &(&1.id == inner.id))
      assert access.open == 0

      assert {:ok, access} = ClientAccess.load(bo, tenant.id, user)
      assert %{by: ["wrapper gate"]} = Enum.find(access.refused, &(&1.id == inner.id))
    end
  end

  describe "AccessFields.passing/2" do
    test "counts the active clients that pass every block's groups and clients", %{ada: ada} do
      roster = %{
        users: [
          %{id: ada.id, groups: ["partners"], active?: true},
          %{id: "b", groups: ["partners", "ops"], active?: true},
          %{id: "c", groups: ["ops"], active?: false}
        ]
      }

      block = fn groups, clients ->
        %{block: %{access_groups: groups, access_clients: clients, access_scopes: []}}
      end

      assert AccessFields.passing([], roster) == nil
      assert AccessFields.passing([block.([], [])], roster) == nil
      assert AccessFields.passing([block.(["partners"], [])], roster) == {2, 2}

      assert AccessFields.passing([block.(["partners"], []), block.(["ops"], [])], roster) ==
               {1, 2}

      assert AccessFields.passing([block.(["nobody"], [])], roster) == {0, 2}

      hidden = Map.put(roster, :complete?, false)
      assert AccessFields.passing([block.(["nobody"], [])], hidden) == :hidden
      assert AccessFields.passing([block.([], [])], hidden) == nil
    end

    test "a member who cannot see every client is warned of no empty group", %{tenant: tenant} do
      roster = %{users: [], groups: [], complete?: false}

      assert %{warnings: [], chosen: [%{warning: nil}]} =
               AccessFields.group_choice(["partners"], roster)

      assert %{warnings: [_warning], chosen: [%{warning: :empty}]} =
               AccessFields.group_choice(["partners"], %{roster | complete?: true})

      # An admin of another tenant: the read policy lets it see none of
      # this tenant's clients.
      other = create_tenant()

      outsider =
        create_user(%{
          email: "client-access-outsider-#{System.unique_integer([:positive])}@example.com",
          current_tenant_id: other.id,
          role: :tenant_admin
        })

      assert %{users: [], complete?: false} = AccessFields.roster(tenant.id, outsider)
    end
  end

  describe "AccessFields.roster/2" do
    test "says whether it holds every client of the tenant", %{tenant: tenant, user: user} do
      assert %{complete?: true, users: [_, _]} = AccessFields.roster(tenant.id, user)
      assert %{complete?: false} = AccessFields.roster(nil, user)
    end
  end

  test "the Clients tab opens what a client can run", %{conn: conn, tenant: tenant, ada: ada} do
    by_group = pipeline(tenant, %{name: "by group", access_groups: ["partners"]})

    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=clients")
    assert_eventually(fn -> assert has_element?(view, "#show-client-access-#{ada.id}") end)

    view |> element("#show-client-access-#{ada.id}") |> render_click()

    assert has_element?(view, "#client-access-allowed-#{by_group.id}", "group partners")

    assert has_element?(
             view,
             "#client-access-open",
             "Every enabled pipeline has an access block."
           )

    view |> element("#client-access-close") |> render_click()
    refute has_element?(view, "#client-access")
  end

  describe "APIs that check access" do
    alias Alternera.Pipelines.ApiDefinitions.Access, as: ApiAccess

    defp api(holders) do
      ApiAccess.entry(
        %{
          id: "api-1",
          name: "Shop",
          base_path: "/shop",
          scope_holders: holders,
          document: %{
            "paths" => %{
              "/health" => %{"get" => %{"security" => [%{"o" => ["health:read"]}]}},
              "/orders" => %{"get" => %{"security" => [%{"o" => ["orders:read"]}]}},
              "/admin" => %{"post" => %{"security" => [%{"o" => ["admin"]}]}},
              "/docs" => %{"get" => %{}}
            }
          }
        },
        ["shop.example.com"]
      )
    end

    test "lists what the client can call, and leaves covered pipelines to the API", %{
      tenant: tenant,
      ada: ada
    } do
      covered =
        pipeline(tenant, %{
          name: "covered",
          access_groups: ["ops"],
          conditions: [%{"type" => "path", "pattern" => "/shop/health", "operator" => "equals"}]
        })

      elsewhere = pipeline(tenant, %{name: "elsewhere", host_pattern: "other.example.com"})
      holders = %{"health:read" => %{"groups" => ["partners"], "clients" => []}}

      access = ClientAccess.evaluate(ada, [covered, elsewhere], [api(holders)])

      assert access.api_covered == 1
      assert access.open == 1
      assert [%{name: "Shop"} = shop] = access.apis
      assert [%{path: "/health", via: "health:read (group partners)"}] = shop.callable
      # Its token endpoint may grant orders:read.
      assert [%{path: "/orders", scopes: ["orders:read"]}] = shop.with_token
      assert [%{path: "/admin"}] = shop.refused
      assert shop.open == 1
    end
  end
end
