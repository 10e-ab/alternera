defmodule ReactiveProxy.Testing.StalenessDispositionTest do
  @moduledoc """
  Feature 038 (FR-010) on the staleness machinery: a non-delivered exchange is
  never a reference response. The similarity pool excludes it at the query,
  `ResponseComparability.deliverable?/1` is the shared gate, and the candidate
  sweeper retires a finding whose source exchange turns out to be one. A NULL
  disposition is a pre-feature row and stays adoptable.
  """
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Testing.CandidateSweeper
  alias ReactiveProxy.Testing.ResponseComparability, as: Comparability
  alias ReactiveProxy.Testing.SimilarityMatcher
  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestUpdateCandidate

  @url "https://api.example.com/users/123"

  setup do
    {:ok, tenant: create_tenant()}
  end

  defp create_exchange(tenant, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      method: "GET",
      url: @url,
      status_code: 200,
      request_headers: %{"host" => "api.example.com"},
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"name":"Alice","version":1}),
      response_content_type: "application/json",
      response_time_us: 50_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    }

    ReactiveProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_mock_test(tenant, attrs \\ %{}) do
    defaults = %{
      name: "Mock #{System.unique_integer([:positive])}",
      type: :mock,
      enabled: true,
      priority: 100,
      status_code: 200,
      tenant_id: tenant.id,
      conditions: %{
        "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}
      },
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"name":"Alice","version":1}),
      response_content_type: "application/json"
    }

    Test
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_candidate(tenant, test, exchange) do
    candidate =
      TestUpdateCandidate
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          test_id: test.id,
          exchange_id: exchange.id,
          similarity_score: 0.95,
          diff_summary: %{"fields_changed" => 1, "content_type" => "json"},
          response_diff: "- \"version\": 1\n+ \"version\": 2",
          headers_diff: %{},
          status_code_changed: false,
          detected_at: DateTime.utc_now()
        },
        tenant: tenant.id
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, _} =
      Test.update(test, %{update_available: true},
        tenant: tenant.id,
        actor: ReactiveProxy.SystemActor.new()
      )

    candidate
  end

  defp similarity_test(url) do
    %{
      id: Ecto.UUID.generate(),
      url: nil,
      method: nil,
      query_params: %{},
      request_headers: %{},
      status_code: 200,
      updated_at: DateTime.add(DateTime.utc_now(), -1, :hour),
      conditions: %{
        "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
        "1" => %{"type" => "url", "operator" => "equals_without_query", "pattern" => url}
      }
    }
  end

  defp pool_ids(test, tenant) do
    result =
      SimilarityMatcher.find_similar_exchanges(test,
        tenant_id: tenant.id,
        newer_than: test.updated_at,
        limit: 50
      )

    exchanges =
      case result do
        {:ok, list} when is_list(list) -> list
        list when is_list(list) -> list
      end

    exchanges
    |> Enum.map(fn
      %{exchange: exchange} -> exchange.id
      %{id: id} -> id
    end)
    |> Enum.sort()
  end

  describe "ResponseComparability.deliverable?/1" do
    test "nil and :delivered pass, the abort kinds do not" do
      assert Comparability.deliverable?(nil)
      assert Comparability.deliverable?(:delivered)
      refute Comparability.deliverable?(:client_aborted)
      refute Comparability.deliverable?(:upstream_aborted)
      refute Comparability.deliverable?(:proxy_error)
    end
  end

  describe "SimilarityMatcher pool" do
    test "excludes non-delivered exchanges and keeps pre-feature ones", %{tenant: tenant} do
      legacy = create_exchange(tenant, %{})
      delivered = create_exchange(tenant, %{disposition: :delivered})

      _aborted =
        create_exchange(tenant, %{
          disposition: :client_aborted,
          abort_phase: :response_body,
          abort_reason: :inbound_send_failed,
          response_text_body: ~s({"name":"Al)
        })

      assert pool_ids(similarity_test(@url), tenant) == Enum.sort([legacy.id, delivered.id])
    end
  end

  describe "CandidateSweeper" do
    test "retires a candidate whose source exchange was not delivered", %{tenant: tenant} do
      mock = create_mock_test(tenant)

      exchange =
        create_exchange(tenant, %{
          disposition: :upstream_aborted,
          abort_phase: :response_body,
          abort_reason: :upstream_closed,
          response_text_body: ~s({"name":"Alice","ver)
        })

      candidate = create_candidate(tenant, mock, exchange)

      assert {:ok, 1} = CandidateSweeper.sweep_test(mock, tenant.id)

      swept = Ash.get!(TestUpdateCandidate, candidate.id, authorize?: false, tenant: tenant.id)
      assert swept.dismissed_reason == CandidateSweeper.not_delivered_reason()
      refute Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id).update_available
    end
  end
end
