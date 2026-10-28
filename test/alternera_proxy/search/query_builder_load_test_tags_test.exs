defmodule AlterneraProxy.Search.QueryBuilderLoadTestTagsTest do
  @moduledoc """
  The load-test correlation tag fields: `load_test_run_id`,
  `load_test_protocol`, `load_test_size` and `load_test_scenario`, and for
  a pipeline run `load_test_door`, `load_test_pipeline_profile` and
  `load_test_pipeline_mode`.

  The load-test runner stamps every request with `x-load-test-*` headers
  (`load_test/support/common.exs`). These fields are what turns those headers
  into something the Search page's field picker offers by name, instead of a
  hand-typed `headers eq` condition.

  The assertions go through the database because the whole mechanism is one
  jsonb `EXISTS` fragment — a unit test of the query struct would prove
  nothing about the SQL.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxy.Search.QueryBuilder

  @run_a "01a0bcef-0c79-7e7e-b01e-76f20741749a"
  @run_b "01a0bcef-0c79-7e7e-b01e-000000000000"

  setup do
    tenant = create_tenant()

    rows = [
      {"a-http-small-light",
       %{
         "x-load-test-run-id" => @run_a,
         "x-load-test-protocol" => "http",
         "x-load-test-size" => "small",
         "x-load-test-scenario" => "Light load"
       }},
      {"a-https-large-peak",
       %{
         "x-load-test-run-id" => @run_a,
         "x-load-test-protocol" => "https",
         "x-load-test-size" => "large",
         "x-load-test-scenario" => "Peak load"
       }},
      {"b-http2-medium-heavy",
       %{
         "x-load-test-run-id" => @run_b,
         "x-load-test-protocol" => "http2",
         "x-load-test-size" => "medium",
         "x-load-test-scenario" => "Heavy load"
       }},
      # Recorded before the payload -> size rename, and with the header name
      # in the casing a client happened to send it.
      {"legacy-payload-key",
       %{
         "X-Load-Test-Run-Id" => @run_b,
         "x-load-test-payload" => "large"
       }},
      # Ordinary traffic that was never part of a load test.
      {"untagged", %{"accept" => "*/*"}}
    ]

    for {slug, headers} <- rows, do: insert_exchange(tenant, slug, headers)

    %{tenant: tenant}
  end

  defp insert_exchange(tenant, slug, headers) do
    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://example.com/#{slug}",
      status_code: 200,
      requested_at: DateTime.utc_now(),
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      request_headers: headers,
      response_headers: %{"content-type" => "text/plain"}
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp matching(tenant, field, operator, value) do
    query = %{
      "combinator" => "and",
      "conditions" => [
        %{"field" => field, "operator" => operator, "value" => value, "enabled" => true}
      ]
    }

    {:ok, built} = QueryBuilder.build_query(HttpExchange, query)

    built
    |> TrafficQuery.all_history("test assertion: every seeded row")
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> Enum.map(&(&1.url |> String.split("/") |> List.last()))
    |> Enum.sort()
  end

  describe "load_test_run_id" do
    test "eq finds exactly the run's exchanges, whatever the header casing", %{tenant: tenant} do
      assert matching(tenant, "load_test_run_id", "eq", @run_a) ==
               ["a-http-small-light", "a-https-large-peak"]

      assert matching(tenant, "load_test_run_id", "eq", @run_b) ==
               ["b-http2-medium-heavy", "legacy-payload-key"]
    end

    test "not_eq excludes the run but keeps untagged traffic", %{tenant: tenant} do
      assert matching(tenant, "load_test_run_id", "not_eq", @run_a) ==
               ["b-http2-medium-heavy", "legacy-payload-key", "untagged"]
    end

    test "contains matches a partial id", %{tenant: tenant} do
      assert matching(tenant, "load_test_run_id", "contains", "76f20741749a") ==
               ["a-http-small-light", "a-https-large-peak"]
    end

    test "a value that matches nothing returns nothing, not everything", %{tenant: tenant} do
      assert matching(tenant, "load_test_run_id", "eq", "no-such-run") == []
    end

    test "a blank value is a no-op rather than an empty result", %{tenant: tenant} do
      assert length(matching(tenant, "load_test_run_id", "eq", "")) == 5
      assert length(matching(tenant, "load_test_run_id", "eq", "   ")) == 5
    end
  end

  describe "load_test_protocol and load_test_scenario" do
    test "eq on protocol", %{tenant: tenant} do
      assert matching(tenant, "load_test_protocol", "eq", "https") == ["a-https-large-peak"]
    end

    test "in across several protocols", %{tenant: tenant} do
      assert matching(tenant, "load_test_protocol", "in", ["http", "http2"]) ==
               ["a-http-small-light", "b-http2-medium-heavy"]
    end

    test "in accepts a comma-separated string, as the other list fields do", %{tenant: tenant} do
      # The multi-select sends a real list; this is the saved-search and
      # hand-built-URL shape, written the way one would for `method`.
      assert matching(tenant, "load_test_protocol", "in", "http,http2") ==
               ["a-http-small-light", "b-http2-medium-heavy"]

      assert matching(tenant, "load_test_protocol", "in", " http , http2 ") ==
               ["a-http-small-light", "b-http2-medium-heavy"]

      assert matching(tenant, "load_test_size", "not_in", "small,medium") ==
               ["a-https-large-peak", "legacy-payload-key", "untagged"]
    end

    test "eq does NOT split on commas", %{tenant: tenant} do
      # Widening an equality into an OR would answer a different question.
      # `parse_list_value/1` is reached from the list operators only, here as
      # in `apply_enum_field/5`.
      assert matching(tenant, "load_test_protocol", "eq", "http,http2") == []
    end

    test "not_in excludes those protocols and keeps everything untagged", %{tenant: tenant} do
      assert matching(tenant, "load_test_protocol", "not_in", ["http", "http2"]) ==
               ["a-https-large-peak", "legacy-payload-key", "untagged"]
    end

    test "scenario matches the runner's scenario name", %{tenant: tenant} do
      assert matching(tenant, "load_test_scenario", "eq", "Peak load") == ["a-https-large-peak"]

      assert matching(tenant, "load_test_scenario", "contains", "load") == [
               "a-http-small-light",
               "a-https-large-peak",
               "b-http2-medium-heavy"
             ]
    end
  end

  describe "load_test_size" do
    test "matches the current header key", %{tenant: tenant} do
      assert matching(tenant, "load_test_size", "eq", "small") == ["a-http-small-light"]
      assert matching(tenant, "load_test_size", "eq", "medium") == ["b-http2-medium-heavy"]
    end

    test "large matches both the current and the pre-rename payload key", %{tenant: tenant} do
      assert matching(tenant, "load_test_size", "eq", "large") ==
               ["a-https-large-peak", "legacy-payload-key"]
    end

    test "in across sizes", %{tenant: tenant} do
      assert matching(tenant, "load_test_size", "in", ["small", "medium"]) ==
               ["a-http-small-light", "b-http2-medium-heavy"]
    end
  end

  # Spec 047: a pipeline run also stamps its door, profile and mode.
  describe "load_test_door, load_test_pipeline_profile and load_test_pipeline_mode" do
    setup %{tenant: tenant} do
      for {slug, door, profile, mode} <- [
            {"p-json-reverse-compiled", "reverse", "transform:full", "compiled"},
            {"p-hold-forward-interpreted", "forward", "script:stream", "interpreted"}
          ] do
        insert_exchange(tenant, slug, %{
          "x-load-test-run-id" => @run_a,
          "x-load-test-door" => door,
          "x-load-test-pipeline-profile" => profile,
          "x-load-test-pipeline-mode" => mode
        })
      end

      :ok
    end

    test "each axis matches its own header; untagged runs never match", %{tenant: tenant} do
      assert matching(tenant, "load_test_door", "eq", "reverse") == ["p-json-reverse-compiled"]

      assert matching(tenant, "load_test_pipeline_profile", "eq", "script:stream") ==
               ["p-hold-forward-interpreted"]

      assert matching(tenant, "load_test_pipeline_mode", "in", ["compiled", "interpreted"]) ==
               ["p-hold-forward-interpreted", "p-json-reverse-compiled"]
    end
  end

  describe "field registration" do
    test "every tag field is offered by the picker and accepted by validation" do
      fields = QueryBuilder.supported_fields()

      for field <- Map.keys(QueryBuilder.load_test_tag_headers()) do
        assert Map.has_key?(fields, field), "#{field} missing from supported_fields/0"

        assert {:ok, :valid} =
                 QueryBuilder.validate_query(%{
                   "combinator" => "and",
                   "conditions" => [
                     %{"field" => field, "operator" => "eq", "value" => "x"}
                   ]
                 })
      end
    end

    test "the enum fields offer the Observatory's own vocabularies" do
      fields = QueryBuilder.supported_fields()

      assert fields["load_test_protocol"].values == AlterneraProxy.Observatory.protocols()
      assert fields["load_test_size"].values == AlterneraProxy.Observatory.payload_sizes()
    end

    test "a contains condition on an enum tag field still filters correctly", %{tenant: tenant} do
      # The picker only offers eq/in here, but the URL is a plain parameter.
      assert matching(tenant, "load_test_protocol", "contains", "http2") == [
               "b-http2-medium-heavy"
             ]

      assert matching(tenant, "load_test_size", "contains", "larg") == [
               "a-https-large-peak",
               "legacy-payload-key"
             ]
    end
  end
end
