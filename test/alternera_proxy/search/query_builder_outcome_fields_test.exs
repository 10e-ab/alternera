defmodule AlterneraProxy.Search.QueryBuilderOutcomeFieldsTest do
  @moduledoc """
  Advanced search can filter on how an exchange ended (feature 038) and on
  which way it travelled: `termination` (the picker's **Outcome**),
  `termination_phase`, `termination_reason` and `direction`.

  The monitor's filter panel has had a Termination and a Direction select
  since those columns were added, but the condition tree offered no field for
  either, so "proxy errors on the reverse door in the last hour" could not be
  expressed as one query. Three of the four columns are NULL on a completed
  exchange, and the negative operators must keep those rows — the assertions
  go through the database because that null handling is the whole point.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxy.Search.QueryBuilder

  setup do
    tenant = create_tenant()

    rows = [
      {"completed-forward", %{}},
      {"completed-reverse", %{direction: :reverse}},
      {"client-cancel",
       %{
         termination: :client_aborted,
         termination_phase: :response_body,
         termination_reason: :rst_stream_cancel
       }},
      {"upstream-timeout",
       %{
         termination: :upstream_aborted,
         termination_phase: :awaiting_response_head,
         termination_reason: :upstream_timeout
       }},
      {"refused-too-large",
       %{
         termination: :proxy_refused,
         termination_phase: :request_body,
         termination_reason: :request_too_large,
         direction: :reverse
       }},
      {"proxy-idle",
       %{
         termination: :proxy_error,
         termination_phase: :awaiting_response_head,
         termination_reason: :idle_timeout
       }}
    ]

    for {slug, extra} <- rows do
      HttpExchange
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: tenant.id,
            method: "GET",
            url: "https://example.com/#{slug}",
            status_code: 200,
            requested_at: DateTime.utc_now(),
            response_time_us: 1_000,
            client_ip: "127.0.0.1"
          },
          extra
        )
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    %{tenant: tenant}
  end

  @all ~w(client-cancel completed-forward completed-reverse proxy-idle refused-too-large upstream-timeout)

  defp matching(tenant, field, operator, value, not_flag \\ false) do
    query = %{
      "combinator" => "and",
      "conditions" => [
        %{
          "field" => field,
          "operator" => operator,
          "value" => value,
          "enabled" => true,
          "not" => not_flag
        }
      ]
    }

    {:ok, built} = QueryBuilder.build_query(HttpExchange, query)

    built
    |> TrafficQuery.all_history("test assertion: every seeded row")
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> Enum.map(&(&1.url |> String.split("/") |> List.last()))
    |> Enum.sort()
  end

  describe "the picker" do
    test "offers all four fields with a bounded value list" do
      fields = QueryBuilder.supported_fields()

      assert fields["termination"].label == "Outcome"
      assert "completed" in fields["termination"].values
      assert "proxy_error" in fields["termination"].values
      assert "awaiting_response_head" in fields["termination_phase"].values
      assert "upstream_timeout" in fields["termination_reason"].values
      assert fields["direction"].values == ["forward", "reverse"]
    end

    test "the fields pass validation" do
      for field <- ~w(termination termination_phase termination_reason direction) do
        assert {:ok, :valid} =
                 QueryBuilder.validate_query(%{
                   "combinator" => "and",
                   "conditions" => [%{"field" => field, "operator" => "eq", "value" => "x"}]
                 })
      end
    end
  end

  describe "termination (Outcome)" do
    test "eq an exact kind", %{tenant: tenant} do
      assert matching(tenant, "termination", "eq", "client_aborted") == ["client-cancel"]
      assert matching(tenant, "termination", "eq", "proxy_refused") == ["refused-too-large"]
    end

    test "eq completed is the NULL rows", %{tenant: tenant} do
      assert matching(tenant, "termination", "eq", "completed") ==
               ["completed-forward", "completed-reverse"]
    end

    test "not_eq a kind keeps the completed rows", %{tenant: tenant} do
      assert matching(tenant, "termination", "not_eq", "upstream_aborted") ==
               @all -- ["upstream-timeout"]
    end

    test "not_eq completed is every terminated row", %{tenant: tenant} do
      assert matching(tenant, "termination", "not_eq", "completed") ==
               ~w(client-cancel proxy-idle refused-too-large upstream-timeout)
    end

    test "in and not_in take several, completed among them", %{tenant: tenant} do
      assert matching(tenant, "termination", "in", ["proxy_refused", "proxy_error"]) ==
               ["proxy-idle", "refused-too-large"]

      assert matching(tenant, "termination", "in", "completed, client_aborted") ==
               ["client-cancel", "completed-forward", "completed-reverse"]

      assert matching(tenant, "termination", "not_in", ["completed", "client_aborted"]) ==
               ["proxy-idle", "refused-too-large", "upstream-timeout"]
    end

    test "the row's NOT toggle flips the operator", %{tenant: tenant} do
      assert matching(tenant, "termination", "eq", "client_aborted", true) ==
               @all -- ["client-cancel"]

      assert matching(tenant, "termination", "not_eq", "client_aborted", true) ==
               ["client-cancel"]
    end

    test "a blank or unknown value is a no-op, not an empty result", %{tenant: tenant} do
      assert matching(tenant, "termination", "eq", "") == @all
      assert matching(tenant, "termination", "eq", "no_such_kind") == @all
      assert matching(tenant, "termination", "in", []) == @all
    end
  end

  describe "termination_phase and termination_reason" do
    test "eq", %{tenant: tenant} do
      assert matching(tenant, "termination_phase", "eq", "awaiting_response_head") ==
               ["proxy-idle", "upstream-timeout"]

      assert matching(tenant, "termination_reason", "eq", "rst_stream_cancel") ==
               ["client-cancel"]
    end

    test "not_eq keeps the completed rows, which have no phase or reason", %{tenant: tenant} do
      assert matching(tenant, "termination_phase", "not_eq", "awaiting_response_head") ==
               @all -- ["proxy-idle", "upstream-timeout"]

      assert matching(tenant, "termination_reason", "not_in", "idle_timeout,upstream_timeout") ==
               @all -- ["proxy-idle", "upstream-timeout"]
    end

    test "a reason outside the vocabulary is ignored rather than interned", %{tenant: tenant} do
      assert matching(tenant, "termination_reason", "eq", "made_up_reason_xyz") == @all

      assert matching(tenant, "termination_reason", "in", "idle_timeout,made_up") == [
               "proxy-idle"
             ]
    end
  end

  describe "direction" do
    test "eq and not_eq", %{tenant: tenant} do
      assert matching(tenant, "direction", "eq", "reverse") ==
               ["completed-reverse", "refused-too-large"]

      assert matching(tenant, "direction", "not_eq", "reverse") ==
               ["client-cancel", "completed-forward", "proxy-idle", "upstream-timeout"]
    end
  end

  describe "combined" do
    test "proxy errors on the reverse door is one query", %{tenant: tenant} do
      query = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "direction", "operator" => "eq", "value" => "reverse"},
          %{"field" => "termination", "operator" => "not_eq", "value" => "completed"}
        ]
      }

      {:ok, built} = QueryBuilder.build_query(HttpExchange, query)

      urls =
        built
        |> TrafficQuery.all_history("test assertion: every seeded row")
        |> Ash.read!(authorize?: false, tenant: tenant.id)
        |> Enum.map(&(&1.url |> String.split("/") |> List.last()))

      assert urls == ["refused-too-large"]
    end
  end
end
