defmodule Alternera.Mcp.ResourceSearchToolsTest do
  @moduledoc """
  The Resources page's searches over MCP: the field vocabulary, and saved
  searches created, listed, read, run, changed and deleted through
  `SavedSearch`'s own policies, stored as the page stores them so that each
  side opens and runs what the other saved.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Licensing
  alias Alternera.Mcp.ResourceSearchTools
  alias Alternera.Mcp.ResourceTools
  alias Alternera.Mcp.SavedSearchTools
  alias Alternera.Resources.Registry
  alias Alternera.Search.QueryEncoder
  alias Alternera.Search.SavedSearch
  alias AlterneraWeb.Plugs.McpNormalizeInput
  alias AlterneraWeb.ResourcesLive.Grid
  alias AlterneraWeb.ResourcesLive.Search

  setup do
    tenant = create_tenant()
    admin = member_with_key(tenant, :tenant_admin)

    for {code, name, decimals} <- [
          {"SEK", "Krona", 2},
          {"EUR", "Euro", 2},
          {"JPY", "Yen", 0},
          {"NOK", "Krone", 2}
        ] do
      {:ok, _} =
        ResourceTools
        |> Ash.ActionInput.for_action(
          :create_resource_record,
          %{
            resource: "finance.currency",
            fields: %{"code" => code, "name" => name, "decimals" => decimals}
          },
          actor: admin,
          tenant: tenant.id
        )
        |> Ash.run_action()
    end

    %{
      tenant: tenant,
      admin: admin,
      owner: member_with_key(tenant, :log_viewer),
      other: member_with_key(tenant, :tenant_admin)
    }
  end

  defp run(action, args, actor, tenant, module \\ ResourceSearchTools) do
    module
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  defp error_text({:error, error}) when is_binary(error), do: error
  defp error_text({:error, error}), do: Exception.message(error)

  @krona_or_yen %{
    "combinator" => "or",
    "conditions" => [
      %{"field" => "name", "operator" => "starts_with", "value" => "kr"},
      %{"field" => "decimals", "operator" => "eq", "value" => 0}
    ]
  }

  defp create!(actor, tenant, overrides \\ %{}) do
    args =
      Map.merge(
        %{
          resource: "finance.currency",
          name: "Search #{System.unique_integer([:positive])}",
          query: @krona_or_yen
        },
        overrides
      )

    {:ok, saved} = run(:create_resource_saved_search, args, actor, tenant)
    saved
  end

  defp enable_multi_tenant! do
    Licensing.put_test_override(:pro, true)
    Licensing.put_test_override(:features, %{multi_tenant: true, resources: true})
  end

  defp entry, do: Registry.get("finance.currency")

  defp codes(%{records: records}), do: Enum.map(records, & &1.code)

  describe "describe_resource_search_fields" do
    test "lists the fields, operators and the tree", %{owner: owner, tenant: t} do
      assert {:ok, described} =
               run(:describe_resource_search_fields, %{resource: "finance.currency"}, owner, t)

      assert described.default_field == "code"
      assert described.default_search_in == ~w(code name)
      assert %{"combinator" => "or"} = described.tree.example

      code = Enum.find(described.fields, &(&1.name == "code"))
      assert "starts_with" in code.operators
      assert code.type == "string"

      decimals = Enum.find(described.fields, &(&1.name == "decimals"))
      assert decimals.operators == ~w(eq not_eq gt gte lt lte)
      assert decimals.value == "a whole number"
    end

    test "an unknown resource is refused", %{owner: owner, tenant: t} do
      result = run(:describe_resource_search_fields, %{resource: "finance.nope"}, owner, t)
      assert error_text(result) =~ "unknown_resource"
    end
  end

  describe "create, list, get and run" do
    test "a reference sorts under the name MCP shows it by", %{owner: owner, tenant: t} do
      assert {:ok, %{id: id, sort: "-quote_currency_code"}} =
               run(
                 :create_resource_saved_search,
                 %{
                   resource: "finance.exchange_rate",
                   name: "Rates by quote",
                   search: "x",
                   sort: "-quote_currency_code"
                 },
                 owner,
                 t
               )

      # Stored as the page's column: the attribute that holds it.
      stored = Ash.get!(SavedSearch, id, authorize?: false, tenant: t.id)
      assert stored.query_structure["sort"] == ["quote_currency_id", "desc"]
    end

    test "an advanced search round trip", %{owner: owner, tenant: t} do
      saved =
        create!(owner, t, %{name: "Kronor and yen", description: "Two", sort: "-code"})

      assert %{
               resource: "finance.currency",
               mode: "advanced",
               owned_by_me: true,
               shared: false,
               condition_count: 2,
               sort: "-code"
             } = saved

      # Stored as the page stores it.
      stored = Ash.get!(SavedSearch, saved.id, authorize?: false, tenant: t.id)
      assert stored.search_type == "resource:finance.currency"
      assert stored.search_mode == "advanced"
      assert stored.simple_query == nil
      assert stored.table_layout_id == nil

      assert %{
               "query" => %{"combinator" => "or", "conditions" => [first, second]},
               "search_in" => ["code", "name"],
               "sort" => ["code", "desc"],
               "view" => "table",
               "group_by" => group_by
             } = stored.query_structure

      assert group_by == Grid.default_group_by(entry())
      assert %{"value" => "kr", "enabled" => true, "id" => id} = first
      assert is_binary(id)
      # The builder's text: a number is written as the page writes it.
      assert second["value"] == "0"

      assert {:ok, %{saved_searches: [listed], count: 1}} =
               run(:list_resource_saved_searches, %{}, owner, t)

      assert listed.id == saved.id

      assert {:ok, %{count: 1}} =
               run(:list_resource_saved_searches, %{resource: "finance.currency"}, owner, t)

      assert {:ok, %{count: 0}} =
               run(:list_resource_saved_searches, %{resource: "finance.vat_code"}, owner, t)

      assert {:ok, got} = run(:get_resource_saved_search, %{id: saved.id}, owner, t)
      assert got.query == stored.query_structure["query"]

      # The link is the one the page builds for the saved search.
      "/resources/finance.currency?" <> query = got.url
      assert URI.decode_query(query) == Search.params(entry(), stored)

      assert {:ok, ran} = run(:run_resource_saved_search, %{id: saved.id}, owner, t)
      assert codes(ran) == ~w(SEK NOK JPY)
      assert ran.count == 3
      assert ran.saved_search.name == "Kronor and yen"

      assert {:ok, page} =
               run(:run_resource_saved_search, %{id: saved.id, limit: 1, offset: 1}, owner, t)

      assert codes(page) == ["NOK"]
      assert page.count == 3
    end

    test "a simple search", %{owner: owner, tenant: t} do
      saved =
        create!(owner, t, %{query: nil, search: "kron", search_in: ["name"]})

      assert %{mode: "simple", search: "kron", search_in: ["name"], query: nil} = saved

      stored = Ash.get!(SavedSearch, saved.id, authorize?: false, tenant: t.id)
      "/resources/finance.currency?" <> query = saved.url
      assert URI.decode_query(query) == Search.params(entry(), stored)

      assert {:ok, ran} = run(:run_resource_saved_search, %{id: saved.id}, owner, t)
      assert codes(ran) == ~w(NOK SEK)
    end

    test "a search saved on the page runs here", %{owner: owner, tenant: t} do
      state =
        Grid.parse(entry(), %{
          "mode" => "advanced",
          "adv" => QueryEncoder.encode(@krona_or_yen),
          "sort" => "name"
        })

      {:ok, saved} =
        Search.create(
          entry(),
          state,
          %{"name" => "From the page"},
          %{user: owner, tenant_id: t.id},
          nil
        )

      assert {:ok, ran} = run(:run_resource_saved_search, %{id: saved.id}, owner, t)
      assert codes(ran) == ~w(SEK NOK JPY)
    end

    test "a search the resource cannot run is refused, naming each condition", %{
      owner: owner,
      tenant: t
    } do
      result =
        run(
          :create_resource_saved_search,
          %{
            resource: "finance.currency",
            name: "Bad",
            query: %{
              "combinator" => "and",
              "conditions" => [
                %{"field" => "colour", "operator" => "eq", "value" => "red"},
                %{"field" => "decimals", "operator" => "starts_with", "value" => "1"}
              ]
            }
          },
          owner,
          t
        )

      text = error_text(result)
      assert text =~ "invalid: "
      assert text =~ "colour"
      assert text =~ "starts_with"

      assert error_text(
               run(
                 :create_resource_saved_search,
                 %{resource: "finance.currency", name: "Bad", search: "x", search_in: ["nope"]},
                 owner,
                 t
               )
             ) =~ "search_in names nope"

      assert error_text(
               run(
                 :create_resource_saved_search,
                 %{resource: "finance.currency", name: "Bad", search: "x", sort: "-nope"},
                 owner,
                 t
               )
             ) =~ "sort names"

      assert error_text(
               run(
                 :create_resource_saved_search,
                 %{resource: "finance.currency", name: "Bad"},
                 owner,
                 t
               )
             ) =~ "give an advanced `query` or a simple `search`"

      assert {:ok, %{count: 0}} = run(:list_resource_saved_searches, %{}, owner, t)
    end
  end

  describe "the tree a search keeps" do
    test "a negated condition is kept as a group with not, as the page shows it", %{
      owner: owner,
      tenant: t
    } do
      saved =
        create!(owner, t, %{
          query: %{
            "combinator" => "and",
            "conditions" => [
              %{"field" => "decimals", "operator" => "eq", "value" => 2},
              %{"field" => "code", "operator" => "eq", "value" => "SEK", "not" => true}
            ]
          }
        })

      assert %{
               "conditions" => [%{"field" => "decimals"} = kept],
               "groups" => [
                 %{
                   "combinator" => "and",
                   "not" => true,
                   "conditions" => [%{"field" => "code", "value" => "SEK"} = negated]
                 }
               ]
             } = saved.query

      refute Map.has_key?(kept, "not")
      refute Map.has_key?(negated, "not")

      assert {:ok, ran} = run(:run_resource_saved_search, %{id: saved.id}, owner, t)
      assert codes(ran) == ~w(EUR NOK)
    end

    test "a missing operator is stored as the one it runs as", %{owner: owner, tenant: t} do
      saved =
        create!(owner, t, %{
          query: %{"combinator" => "and", "conditions" => [%{"field" => "name", "value" => "kr"}]}
        })

      assert [%{"operator" => "contains"}] = saved.query["conditions"]
    end

    test "list values with a comma, and values that are maps, are refused", %{
      owner: owner,
      tenant: t
    } do
      save = fn value ->
        run(
          :create_resource_saved_search,
          %{
            resource: "finance.currency",
            name: "Bad",
            query: %{
              "combinator" => "and",
              "conditions" => [%{"field" => "code", "operator" => "eq", "value" => value}]
            }
          },
          owner,
          t
        )
      end

      assert error_text(save.(["SEK", "A,B"])) =~
               ~s(invalid: "code": the list item "A,B" holds a comma)

      assert error_text(save.(%{"x" => 1})) =~ ~s(invalid: "code": the value is not text)
      assert error_text(save.([%{"x" => 1}])) =~ "a list holds only text"
      assert {:ok, %{count: 0}} = run(:list_resource_saved_searches, %{}, owner, t)
    end

    test "a blank search is no search", %{owner: owner, tenant: t} do
      result =
        run(
          :create_resource_saved_search,
          %{resource: "finance.currency", name: "Blank", search: "   "},
          owner,
          t
        )

      assert error_text(result) =~ "give an advanced `query` or a simple `search`"
    end

    test "a stored search that no longer compiles is refused when run", %{
      owner: owner,
      tenant: t
    } do
      {:ok, saved} =
        SavedSearch.create(
          %{
            name: "Stale",
            search_type: "resource:finance.currency",
            search_mode: "advanced",
            query_structure: %{
              "query" => %{
                "combinator" => "and",
                "conditions" => [%{"field" => "gone", "operator" => "eq", "value" => "x"}]
              }
            },
            tenant_id: t.id,
            user_id: owner.id
          },
          actor: owner,
          tenant: t.id
        )

      assert error_text(run(:run_resource_saved_search, %{id: saved.id}, owner, t)) =~
               ~s(invalid: "gone" is not a field)
    end
  end

  describe "a search of a resource no longer hosted" do
    test "is not read, changed or run, but can be deleted", %{owner: owner, tenant: t} do
      {:ok, saved} =
        SavedSearch.create(
          %{
            name: "Removed package",
            search_type: "resource:finance.gone",
            search_mode: "simple",
            simple_query: "x",
            query_structure: %{"search_in" => ["code"]},
            tenant_id: t.id,
            user_id: owner.id
          },
          actor: owner,
          tenant: t.id
        )

      for {action, args} <- [
            get_resource_saved_search: %{},
            update_resource_saved_search: %{name: "x"},
            run_resource_saved_search: %{}
          ] do
        assert error_text(run(action, Map.put(args, :id, saved.id), owner, t)) =~
                 "unknown_resource"
      end

      assert {:ok, %{deleted: true}} =
               run(:delete_resource_saved_search, %{id: saved.id}, owner, t)
    end
  end

  describe "update and delete" do
    test "the owner changes the search and its mode", %{owner: owner, tenant: t} do
      saved = create!(owner, t)

      assert {:ok, updated} =
               run(
                 :update_resource_saved_search,
                 %{id: saved.id, name: "Renamed", search: "euro"},
                 owner,
                 t
               )

      assert %{name: "Renamed", mode: "simple", search: "euro", query: nil} = updated
      assert {:ok, ran} = run(:run_resource_saved_search, %{id: saved.id}, owner, t)
      assert codes(ran) == ["EUR"]

      assert {:ok, %{sort: nil}} =
               run(:update_resource_saved_search, %{id: saved.id, sort: ""}, owner, t)

      assert error_text(run(:update_resource_saved_search, %{id: saved.id}, owner, t)) =~
               "nothing to update"

      assert {:ok, %{deleted: true}} =
               run(:delete_resource_saved_search, %{id: saved.id}, owner, t)

      assert error_text(run(:get_resource_saved_search, %{id: saved.id}, owner, t)) =~
               "not_found"
    end

    test "another member cannot change or delete a shared search", %{
      owner: owner,
      other: other,
      tenant: t
    } do
      enable_multi_tenant!()
      saved = create!(owner, t, %{shared: true})

      # Shared: they read and run it.
      assert {:ok, %{owned_by_me: false}} =
               run(:get_resource_saved_search, %{id: saved.id}, other, t)

      assert {:ok, %{count: 3}} = run(:run_resource_saved_search, %{id: saved.id}, other, t)

      assert error_text(
               run(:update_resource_saved_search, %{id: saved.id, name: "Mine"}, other, t)
             ) =~ "only its creator"

      assert error_text(run(:delete_resource_saved_search, %{id: saved.id}, other, t)) =~
               "only its creator"
    end

    test "a private search is not found for another member", %{
      owner: owner,
      other: other,
      tenant: t
    } do
      saved = create!(owner, t)

      assert error_text(run(:get_resource_saved_search, %{id: saved.id}, other, t)) =~
               "not_found"

      assert error_text(run(:delete_resource_saved_search, %{id: saved.id}, other, t)) =~
               "not_found"

      assert {:ok, %{count: 0}} = run(:list_resource_saved_searches, %{}, other, t)
    end

    test "sharing without multi_tenant is refused", %{owner: owner, tenant: t} do
      Licensing.put_test_override(
        :features,
        Map.put(Map.new(Licensing.configured_features()), :multi_tenant, false)
      )

      result =
        run(
          :create_resource_saved_search,
          %{resource: "finance.currency", name: "Shared", query: @krona_or_yen, shared: true},
          owner,
          t
        )

      assert error_text(result) =~ "multi_tenant"

      saved = create!(owner, t)

      assert error_text(
               run(:update_resource_saved_search, %{id: saved.id, shared: true}, owner, t)
             ) =~ "multi_tenant"
    end
  end

  describe "apart from the traffic searches" do
    test "each set of tools leaves the other's searches out", %{owner: owner, tenant: t} do
      resource_search = create!(owner, t)

      {:ok, traffic} =
        run(
          :create_saved_search,
          %{
            name: "traffic",
            search_type: "http",
            query: %{
              "combinator" => "and",
              "conditions" => [%{"field" => "url", "operator" => "contains", "value" => "/api"}]
            }
          },
          owner,
          t,
          SavedSearchTools
        )

      assert {:ok, %{saved_searches: [%{id: id}]}} =
               run(:list_resource_saved_searches, %{}, owner, t)

      assert id == resource_search.id

      traffic_id = traffic.id

      assert {:ok, %{saved_searches: [%{id: ^traffic_id}]}} =
               run(:list_saved_searches, %{}, owner, t, SavedSearchTools)

      for action <- [:get_resource_saved_search, :run_resource_saved_search] do
        assert error_text(run(action, %{id: traffic.id}, owner, t)) =~ "searches traffic"
      end

      for {action, args} <- [
            get_saved_search: %{},
            update_saved_search: %{name: "x"},
            delete_saved_search: %{},
            run_saved_search: %{hours: 1}
          ] do
        assert error_text(
                 run(action, Map.put(args, :id, resource_search.id), owner, t, SavedSearchTools)
               ) =~ "resource records"
      end
    end
  end

  describe "the licence" do
    test "without :resources the tools are refused and hidden", %{owner: owner, tenant: t} do
      saved = create!(owner, t)

      Licensing.put_test_override(
        :features,
        Map.put(Map.new(Licensing.configured_features()), :resources, false)
      )

      assert {:error, %Ash.Error.Forbidden{}} =
               run(:run_resource_saved_search, %{id: saved.id}, owner, t)

      # A delete still goes through.
      assert {:ok, %{deleted: true}} =
               run(:delete_resource_saved_search, %{id: saved.id}, owner, t)

      tools = [:list_tests | ResourceSearchTools.tools()]
      assert McpNormalizeInput.available_tools(tools) == [:list_tests]
    end
  end
end
