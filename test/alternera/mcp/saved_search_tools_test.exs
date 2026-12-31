defmodule Alternera.Mcp.SavedSearchToolsTest do
  @moduledoc """
  The MCP saved-search tools: the field vocabulary, create/update/delete with
  the strict query validator, ownership and sharing through `SavedSearch`'s
  own policies, and `run_saved_search` returning the rows in the shape of the
  type's own search tool.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Licensing
  alias Alternera.ListFixtures
  alias Alternera.Mcp.ObservabilityTools
  alias Alternera.Mcp.ProxyTools
  alias Alternera.Mcp.SavedSearchTools
  alias Alternera.Search.QueryEncoder
  alias Alternera.Search.QueryValidator
  alias Alternera.Search.SavedSearch

  setup do
    tenant = create_tenant()

    {:ok,
     tenant: tenant,
     owner: member_with_key(tenant, :tenant_admin),
     other: member_with_key(tenant, :tenant_admin)}
  end

  defp run(action, args, actor, tenant) do
    SavedSearchTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  defp message(error), do: Exception.message(error)

  defp url_tree(term) do
    %{
      "combinator" => "and",
      "conditions" => [%{"field" => "url", "operator" => "contains", "value" => term}]
    }
  end

  defp create!(actor, tenant, overrides \\ %{}) do
    args =
      Map.merge(
        %{
          name: "Search #{System.unique_integer([:positive])}",
          search_type: "http",
          query: url_tree("needle")
        },
        overrides
      )

    {:ok, saved} = run(:create_saved_search, args, actor, tenant)
    saved
  end

  defp enable_multi_tenant! do
    Licensing.put_test_override(:pro, true)
    Licensing.put_test_override(:features, %{multi_tenant: true})
  end

  describe "describe_search_fields" do
    test "without a type lists the search types", %{owner: owner, tenant: tenant} do
      assert {:ok, %{search_types: types}} = run(:describe_search_fields, %{}, owner, tenant)

      assert Enum.map(types, & &1.search_type) ==
               ~w(http websocket_sessions websocket_messages inbound_connections outbound_connections ssl_errors pipeline_executions)
    end

    test "lists a type's fields with operators, values and value shapes", %{
      owner: owner,
      tenant: tenant
    } do
      assert {:ok, %{fields: fields, default_field: "url", tree: %{example: _}}} =
               run(:describe_search_fields, %{search_type: "http"}, owner, tenant)

      status = Enum.find(fields, &(&1.name == "status_code"))
      assert status.type == "integer"
      assert "gte" in status.operators
      assert status.operator_value_shapes["in"] =~ "comma"

      method = Enum.find(fields, &(&1.name == "method"))
      assert "GET" in method.values

      headers = Enum.find(fields, &(&1.name == "headers"))
      assert headers.value_shape == "a string"
      assert headers.operator_value_shapes["eq"] =~ "key"
    end

    test "an unknown type is refused", %{owner: owner, tenant: tenant} do
      assert {:error, error} = run(:describe_search_fields, %{search_type: "nope"}, owner, tenant)
      assert message(error) =~ "Unknown search_type"
    end
  end

  describe "create_saved_search" do
    test "stores what the Search page would store", %{owner: owner, tenant: tenant} do
      query = %{
        "combinator" => "or",
        "conditions" => [
          %{"field" => "url", "operator" => "contains", "value" => "/api"},
          %{"field" => "status_code", "operator" => "in", "value" => [200, "404"]}
        ],
        "groups" => [
          %{
            "combinator" => "and",
            "not" => true,
            "conditions" => [
              %{
                "field" => "headers",
                "operator" => "eq",
                "value" => %{"key" => "x-a", "value" => "b"}
              }
            ]
          }
        ]
      }

      assert {:ok, result} =
               run(
                 :create_saved_search,
                 %{name: "Errors", description: "5xx", search_type: "http", query: query},
                 owner,
                 tenant
               )

      stored = Ash.get!(SavedSearch, result.id, authorize?: false, tenant: tenant.id)

      assert stored.search_mode == "advanced"
      assert stored.simple_query == nil
      assert stored.search_type == "http"
      assert stored.shared == false
      assert stored.user_id == owner.id
      assert stored.tenant_id == tenant.id
      assert stored.name == "Errors"

      qs = stored.query_structure
      assert Map.keys(qs) |> Enum.sort() == ~w(combinator conditions enabled groups not)
      assert qs["combinator"] == "or"
      assert qs["not"] == false
      assert qs["enabled"] == true

      [url, status] = qs["conditions"]
      assert url["enabled"] == true
      assert is_binary(url["id"]) and url["id"] != ""
      assert status["id"] != url["id"]
      assert status["value"] == "200,404"

      [group] = qs["groups"]
      assert group["not"] == true
      assert group["enabled"] == true
      assert group["groups"] == []
      assert [%{"value" => %{"key" => "x-a", "value" => "b"}}] = group["conditions"]

      assert result.query == qs
      assert result.owned_by_me
    end

    test "the returned link carries the stored tree", %{owner: owner, tenant: tenant} do
      saved =
        create!(owner, tenant, %{search_type: "ssl_errors", query: %{"combinator" => "and"}})

      assert "/search?" <> query_string = saved.search_url
      params = URI.decode_query(query_string)
      assert params["search_tab"] == "advanced"
      assert params["search_type"] == "ssl_errors"
      assert {:ok, decoded} = QueryEncoder.decode(params["advanced_query"])
      assert decoded == saved.query

      http = create!(owner, tenant)
      refute http.search_url =~ "search_type"
    end

    test "returns every problem with its path and stores nothing", %{owner: owner, tenant: tenant} do
      query = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "status_code", "operator" => "contains", "value" => "5"},
          %{"field" => "no_such_field", "operator" => "eq", "value" => "x"},
          %{"field" => "method", "operator" => "eq", "value" => "FETCH"},
          %{"field" => "exchange_id", "operator" => "eq", "value" => "x"},
          %{"field" => "status_code", "operator" => "eq", "value" => "abc"}
        ],
        "groups" => [
          %{
            "combinator" => "xor",
            "conditions" => [%{"field" => "url", "operator" => "contains", "value" => "a"}],
            "groups" => [
              %{"combinator" => "and", "bogus" => 1, "conditions" => [%{"field" => "url"}]}
            ]
          },
          %{"conditions" => []}
        ]
      }

      assert {:error, error} =
               run(
                 :create_saved_search,
                 %{name: "Bad", search_type: "http", query: query},
                 owner,
                 tenant
               )

      text = message(error)
      assert text =~ ~s(conditions.0: operator "contains" is not valid for status_code)
      assert text =~ ~s(conditions.1: unknown field "no_such_field")
      assert text =~ ~s(conditions.2: value for method eq: "FETCH" is not one of GET)
      # a retired alias the page still loads is not accepted for new searches
      assert text =~ ~s(conditions.3: unknown field "exchange_id")
      assert text =~ ~s(conditions.4: value for status_code eq: got "abc")
      assert text =~ ~s(groups.0: combinator must be "and" or "or")
      assert text =~ ~s(groups.0.groups.0: unknown key "bogus")
      assert text =~ "groups.0.groups.0.conditions.0: operator is required"
      assert text =~ "groups.1: combinator is required"

      assert {:ok, %{count: 0}} = run(:list_saved_searches, %{}, owner, tenant)
    end

    test "a query that is not shaped like a tree is refused", %{owner: owner, tenant: tenant} do
      query = %{"combinator" => "and", "conditions" => "url", "groups" => [1]}

      assert {:error, error} =
               run(
                 :create_saved_search,
                 %{name: "Bad", search_type: "http", query: query},
                 owner,
                 tenant
               )

      assert message(error) =~ "conditions must be a list"
      assert message(error) =~ "groups.0: must be an object"
    end

    test "groups nest at most max_depth levels", %{owner: owner, tenant: tenant} do
      nest = fn levels ->
        Enum.reduce(1..levels//1, %{"combinator" => "and"}, fn _, inner ->
          %{"combinator" => "and", "groups" => [inner]}
        end)
      end

      max = QueryValidator.max_depth()

      assert {:ok, _} =
               run(
                 :create_saved_search,
                 %{name: "Deep", search_type: "http", query: nest.(max)},
                 owner,
                 tenant
               )

      assert {:error, error} =
               run(
                 :create_saved_search,
                 %{name: "Too deep", search_type: "http", query: nest.(max + 1)},
                 owner,
                 tenant
               )

      assert message(error) =~ "groups nest more than #{max} levels deep"
    end

    test "the abbreviated URL keys are not accepted", %{owner: owner, tenant: tenant} do
      query = %{"comb" => "and", "cond" => [], "g" => []}

      assert {:error, error} =
               run(
                 :create_saved_search,
                 %{name: "Bad", search_type: "http", query: query},
                 owner,
                 tenant
               )

      assert message(error) =~ "unknown keys"
      assert message(error) =~ "combinator is required"
    end

    test "a query is checked against its own type", %{owner: owner, tenant: tenant} do
      assert {:error, error} =
               run(
                 :create_saved_search,
                 %{name: "Bad", search_type: "ssl_errors", query: url_tree("x")},
                 owner,
                 tenant
               )

      assert message(error) =~ ~s(unknown field "url")
    end

    test "names are 1-255 characters", %{owner: owner, tenant: tenant} do
      assert {:error, error} =
               run(
                 :create_saved_search,
                 %{name: String.duplicate("a", 256), search_type: "http", query: url_tree("x")},
                 owner,
                 tenant
               )

      assert message(error) =~ "name"
    end

    test "a log viewer may create a search of their own", %{tenant: tenant} do
      viewer = member_with_key(tenant, :log_viewer)
      saved = create!(viewer, tenant)
      assert saved.owned_by_me
    end

    test "an unknown search type is refused", %{owner: owner, tenant: tenant} do
      assert {:error, error} =
               run(
                 :create_saved_search,
                 %{name: "x", search_type: "nope", query: %{"combinator" => "and"}},
                 owner,
                 tenant
               )

      assert message(error) =~ "Unknown search_type"
    end

    test "sharing without the multi_tenant feature is refused, not dropped", %{
      owner: owner,
      tenant: tenant
    } do
      Licensing.put_test_override(:pro, false)
      Licensing.put_test_override(:features, %{multi_tenant: false})

      assert {:error, error} =
               run(
                 :create_saved_search,
                 %{name: "x", search_type: "http", query: url_tree("x"), shared: true},
                 owner,
                 tenant
               )

      assert message(error) =~ "multi_tenant"
      assert {:ok, %{count: 0}} = run(:list_saved_searches, %{}, owner, tenant)
    end

    test "shares with the feature", %{owner: owner, tenant: tenant} do
      enable_multi_tenant!()
      saved = create!(owner, tenant, %{shared: true})
      assert saved.shared
    end
  end

  describe "list_saved_searches and get_saved_search" do
    test "shows own and shared searches, not another user's private ones", %{
      owner: owner,
      other: other,
      tenant: tenant
    } do
      enable_multi_tenant!()
      mine = create!(owner, tenant, %{name: "mine"})
      shared = create!(other, tenant, %{name: "theirs shared", shared: true})

      private =
        create!(other, tenant, %{
          name: "theirs private",
          search_type: "ssl_errors",
          query: %{"combinator" => "and"}
        })

      assert {:ok, %{saved_searches: searches, count: 2}} =
               run(:list_saved_searches, %{}, owner, tenant)

      assert MapSet.new(searches, & &1.id) == MapSet.new([mine.id, shared.id])
      refute private.id in Enum.map(searches, & &1.id)

      assert Enum.find(searches, &(&1.id == mine.id)).owned_by_me
      refute Enum.find(searches, &(&1.id == shared.id)).owned_by_me
      assert Enum.find(searches, &(&1.id == mine.id)).condition_count == 1
      refute Map.has_key?(hd(searches), :query)

      assert {:ok, %{saved_searches: [%{id: id}]}} =
               run(:list_saved_searches, %{search_type: "ssl_errors"}, other, tenant)

      assert id == private.id
    end

    test "get returns the query and refuses another user's private search", %{
      owner: owner,
      other: other,
      tenant: tenant
    } do
      mine = create!(owner, tenant)

      assert {:ok, %{query: query, search_url: "/search?" <> _}} =
               run(:get_saved_search, %{id: mine.id}, owner, tenant)

      assert query == mine.query

      assert {:error, error} = run(:get_saved_search, %{id: mine.id}, other, tenant)
      assert message(error) =~ "not found"

      assert {:error, error} = run(:get_saved_search, %{id: "nonsense"}, owner, tenant)
      assert message(error) =~ "not a valid id"
    end

    test "leave out the Resources page's searches", %{owner: owner, tenant: tenant} do
      mine = create!(owner, tenant, %{name: "traffic"})

      {:ok, resource_search} =
        SavedSearch.create(
          %{
            name: "currencies",
            search_type: "resource:finance.currency",
            search_mode: "simple",
            simple_query: "sek",
            query_structure: %{"search_in" => ["code"]},
            tenant_id: tenant.id,
            user_id: owner.id
          },
          actor: owner,
          tenant: tenant.id
        )

      assert {:ok, %{saved_searches: [%{id: id}], count: 1}} =
               run(:list_saved_searches, %{}, owner, tenant)

      assert id == mine.id

      assert {:error, error} = run(:get_saved_search, %{id: resource_search.id}, owner, tenant)
      assert message(error) =~ "resource records"
    end

    test "another tenant's search is not found", %{owner: owner, tenant: tenant} do
      mine = create!(owner, tenant)
      other_tenant = create_tenant()
      outsider = member_with_key(other_tenant, :tenant_admin)

      assert {:error, error} = run(:get_saved_search, %{id: mine.id}, outsider, other_tenant)
      assert message(error) =~ "not found"
    end
  end

  describe "update_saved_search" do
    test "the owner changes the name and the query", %{owner: owner, tenant: tenant} do
      saved = create!(owner, tenant)

      assert {:ok, updated} =
               run(
                 :update_saved_search,
                 %{id: saved.id, name: "Renamed", query: url_tree("other")},
                 owner,
                 tenant
               )

      assert updated.name == "Renamed"
      assert [%{"value" => "other"}] = updated.query["conditions"]
      assert updated.search_type == "http"
    end

    test "only the passed arguments change, and an empty update is refused", %{
      owner: owner,
      tenant: tenant
    } do
      saved = create!(owner, tenant, %{description: "keep"})

      assert {:ok, updated} =
               run(:update_saved_search, %{id: saved.id, name: "Only name"}, owner, tenant)

      assert updated.description == "keep"
      assert updated.query == saved.query

      assert {:error, error} = run(:update_saved_search, %{id: saved.id}, owner, tenant)
      assert message(error) =~ "Nothing to update"
    end

    test "a new query is validated, and so is the stored one against a new type", %{
      owner: owner,
      tenant: tenant
    } do
      saved = create!(owner, tenant)

      assert {:error, error} =
               run(:update_saved_search, %{id: saved.id, query: url_tree(1)}, owner, tenant)

      assert message(error) =~ "conditions.0"

      assert {:error, error} =
               run(
                 :update_saved_search,
                 %{id: saved.id, search_type: "ssl_errors"},
                 owner,
                 tenant
               )

      assert message(error) =~ ~s(unknown field "url")

      assert {:ok, %{search_type: "websocket_messages"}} =
               run(
                 :update_saved_search,
                 %{id: saved.id, search_type: "websocket_messages"},
                 owner,
                 tenant
               )
    end

    test "someone else cannot change a shared search", %{
      owner: owner,
      other: other,
      tenant: tenant
    } do
      enable_multi_tenant!()
      saved = create!(owner, tenant, %{shared: true})

      assert {:error, error} =
               run(:update_saved_search, %{id: saved.id, name: "Mine now"}, other, tenant)

      assert message(error) =~ "only its creator"

      assert {:error, error} = run(:delete_saved_search, %{id: saved.id}, other, tenant)
      assert message(error) =~ "only its creator"

      assert {:ok, %{name: name}} = run(:get_saved_search, %{id: saved.id}, owner, tenant)
      assert name == saved.name
    end
  end

  describe "delete_saved_search" do
    test "the owner deletes it", %{owner: owner, tenant: tenant} do
      saved = create!(owner, tenant)

      assert {:ok, %{deleted: true, id: id}} =
               run(:delete_saved_search, %{id: saved.id}, owner, tenant)

      assert id == saved.id

      assert {:error, error} = run(:get_saved_search, %{id: saved.id}, owner, tenant)
      assert message(error) =~ "not found"
    end
  end

  describe "run_saved_search" do
    test "needs a time bound", %{owner: owner, tenant: tenant} do
      saved = create!(owner, tenant)

      assert {:error, error} = run(:run_saved_search, %{id: saved.id}, owner, tenant)
      assert message(error) =~ "date_from"
      assert message(error) =~ "hours"
    end

    test "returns only the matching rows, in the search tool's shape", %{
      owner: owner,
      tenant: tenant
    } do
      ListFixtures.create_http_exchange(tenant, %{url: "https://a.example.test/needle"})
      ListFixtures.create_http_exchange(tenant, %{url: "https://a.example.test/other"})
      saved = create!(owner, tenant)

      assert {:ok, %{logs: [log], count: 1, saved_search: %{id: id}}} =
               run(:run_saved_search, %{id: saved.id, hours: 1}, owner, tenant)

      assert id == saved.id
      assert log.url =~ "needle"

      assert {:ok, %{logs: tool_logs}} =
               run_tool(
                 ProxyTools,
                 :search_http_proxy_logs,
                 %{hours: 1, url_contains: "needle", detail: true},
                 owner,
                 tenant
               )

      assert tool_logs == [log]
    end

    test "honours negation, nested groups and disabled conditions", %{
      owner: owner,
      tenant: tenant
    } do
      ListFixtures.create_http_exchange(tenant, %{
        url: "https://a.example.test/one",
        status_code: 200
      })

      ListFixtures.create_http_exchange(tenant, %{
        url: "https://a.example.test/two",
        status_code: 500
      })

      ListFixtures.create_http_exchange(tenant, %{
        url: "https://a.example.test/three",
        status_code: 404
      })

      query = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "url", "operator" => "contains", "value" => "a.example.test"}
        ],
        "groups" => [
          %{
            "combinator" => "or",
            "not" => true,
            "conditions" => [
              %{"field" => "status_code", "operator" => "gte", "value" => 500},
              %{"field" => "status_code", "operator" => "eq", "value" => 404}
            ]
          },
          %{
            "combinator" => "and",
            "enabled" => false,
            "conditions" => [
              %{"field" => "url", "operator" => "contains", "value" => "never-matches"}
            ]
          }
        ]
      }

      saved = create!(owner, tenant, %{query: query})

      assert {:ok, %{logs: [log]}} =
               run(:run_saved_search, %{id: saved.id, hours: 1}, owner, tenant)

      assert log.url =~ "/one"
    end

    test "date_from past the rows returns none, the limit caps", %{owner: owner, tenant: tenant} do
      for n <- 1..3,
          do:
            ListFixtures.create_http_exchange(tenant, %{url: "https://a.example.test/needle#{n}"})

      saved = create!(owner, tenant)

      assert {:ok, %{count: 2}} =
               run(:run_saved_search, %{id: saved.id, hours: 1, limit: 2}, owner, tenant)

      future = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.to_iso8601()

      assert {:ok, %{count: 0}} =
               run(:run_saved_search, %{id: saved.id, date_from: future}, owner, tenant)
    end

    test "a stored tree that does not build is an error, never an unfiltered read", %{
      owner: owner,
      tenant: tenant
    } do
      ListFixtures.create_http_exchange(tenant)

      broken =
        SavedSearch
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Broken",
            search_type: "http",
            search_mode: "advanced",
            tenant_id: tenant.id,
            user_id: owner.id,
            query_structure: %{
              "combinator" => "and",
              "conditions" => [%{"field" => "status_code", "operator" => "eq", "value" => "abc"}]
            }
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      assert {:error, error} = run(:run_saved_search, %{id: broken.id, hours: 1}, owner, tenant)
      assert message(error) =~ "could not be built"

      abbreviated =
        SavedSearch
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Old",
            search_type: "http",
            search_mode: "advanced",
            tenant_id: tenant.id,
            user_id: owner.id,
            query_structure: %{"comb" => "and", "cond" => [], "g" => []}
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      assert {:error, error} =
               run(:run_saved_search, %{id: abbreviated.id, hours: 1}, owner, tenant)

      assert message(error) =~ "unrecognised format"
    end

    test "every search type returns its tool's envelope", %{owner: owner, tenant: tenant} do
      session = ListFixtures.create_ws_session(tenant)
      ListFixtures.create_ws_message(tenant, session)
      ListFixtures.create_certificate_error(tenant)
      ListFixtures.create_inbound_connection(tenant)
      ListFixtures.create_outbound_connection(tenant)
      ListFixtures.create_http_exchange(tenant)

      for {type, key, tool_module, tool, tool_key} <- [
            {"http", :logs, ProxyTools, :search_http_proxy_logs, :logs},
            {"websocket_sessions", :sessions, ObservabilityTools, :search_websocket_sessions,
             :sessions},
            {"websocket_messages", :messages, ObservabilityTools, :search_websocket_messages,
             :messages},
            {"inbound_connections", :connections, ObservabilityTools, :search_inbound_connections,
             :connections},
            {"outbound_connections", :connections, ObservabilityTools,
             :search_outbound_connections, :connections},
            {"ssl_errors", :certificate_errors, ObservabilityTools, :search_certificate_errors,
             :certificate_errors}
          ] do
        saved = create!(owner, tenant, %{search_type: type, query: %{"combinator" => "and"}})

        assert {:ok, result} = run(:run_saved_search, %{id: saved.id, hours: 1}, owner, tenant),
               type

        # A saved search answers whole rows, the traffic search when asked.
        args = if type == "http", do: %{hours: 1, detail: true}, else: %{hours: 1}
        assert {:ok, expected} = run_tool(tool_module, tool, args, owner, tenant), type

        assert [_ | _] = rows = Map.fetch!(result, key), type
        assert rows == Map.fetch!(expected, tool_key), type
        assert result.count == length(rows), type
      end
    end

    test "another member runs a shared search with their own masking scope", %{
      owner: owner,
      other: other,
      tenant: tenant
    } do
      enable_multi_tenant!()
      ListFixtures.create_http_exchange(tenant, %{url: "https://a.example.test/needle"})
      saved = create!(owner, tenant, %{shared: true})

      assert {:ok, %{count: 1}} = run(:run_saved_search, %{id: saved.id, hours: 1}, other, tenant)
    end
  end

  defp run_tool(module, action, args, actor, tenant) do
    module
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end
end
