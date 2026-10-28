defmodule AlterneraProxy.Testing.DriftSampleUpdateTest do
  @moduledoc """
  A body-drift finding is evidence over a window of sampled responses, and
  those samples are by construction requests whose identity did NOT match the
  mock (`SimilarityMatcher`'s drift pool is template-only siblings plus
  relevance-gate failures). So the review modal shows the representative
  sample as a real diff, and offers ONE explicit override to take it — never
  an Accept, and never without naming the mismatch.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestUpdateCandidate
  alias AlterneraProxyWeb.Tests.TestsListTab

  setup do
    # The modal passes the signed-in user; exchange policies filter the row out
    # for a nil actor, which would make every assertion here pass vacuously.
    {:ok, tenant: create_tenant(), actor: SystemActor.new()}
  end

  defp create_exchange(tenant, attrs \\ %{}) do
    defaults = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/users/456",
      status_code: 200,
      request_headers: %{"host" => "api.example.com"},
      response_headers: %{"content-type" => "application/json", "x-request-id" => "sample-1"},
      response_text_body: ~s({"name":"Sib","vat_id":"SE1"}),
      response_content_type: "application/json",
      response_time_us: 1000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    }

    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_mock(tenant, attrs \\ %{}) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Mock #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          status_code: 200,
          response_text_body: ~s({"name":"Alice"}),
          response_content_type: "application/json",
          response_headers: %{"content-type" => "application/json", "x-request-id" => "mock-1"},
          conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_finding(tenant, test, exchange, reason \\ "template_only") do
    TestUpdateCandidate
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      test_id: test.id,
      exchange_id: exchange.id,
      similarity_score: 1.0,
      status_code_changed: false,
      headers_diff: %{},
      response_diff: nil,
      detected_at: DateTime.utc_now(),
      diff_summary: %{
        "comparison" => "body_drift",
        "representative_reason" => reason,
        "sampled" => 3,
        "window_hours" => 24,
        "recorded_paths" => 1,
        "paths_added" => %{"$.vat_id" => 3},
        "paths_removed" => %{},
        "map_guarded" => []
      }
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  describe "drift_sample_view/5" do
    test "returns the sample diffed against the mock, with the mismatch reason",
         %{tenant: tenant, actor: actor} do
      mock = create_mock(tenant)
      exchange = create_exchange(tenant)
      finding = create_finding(tenant, mock, exchange)

      view = TestsListTab.drift_sample_view(finding, mock, actor, tenant.id, nil)

      refute view.gone?
      assert view.reason == "template_only"
      assert view.exchange_id == exchange.id
      assert view.status_code == 200
      assert view.body_available?
      # A real body diff, not the empty view build_diff_view/5 hands the modal.
      assert view.response_diff =~ "vat_id"
    end

    test "is nil for a regular candidate — those keep the Accept flow",
         %{tenant: tenant, actor: actor} do
      mock = create_mock(tenant)
      exchange = create_exchange(tenant)

      candidate =
        TestUpdateCandidate
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          test_id: mock.id,
          exchange_id: exchange.id,
          similarity_score: 0.9,
          status_code_changed: false,
          headers_diff: %{},
          detected_at: DateTime.utc_now(),
          diff_summary: %{}
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      assert TestsListTab.drift_sample_view(candidate, mock, actor, tenant.id, nil) == nil
    end

    test "reports an aged-out exchange instead of raising", %{tenant: tenant, actor: actor} do
      mock = create_mock(tenant)
      exchange = create_exchange(tenant)
      finding = create_finding(tenant, mock, exchange)

      Ash.destroy!(exchange, authorize?: false, tenant: tenant.id)

      view = TestsListTab.drift_sample_view(finding, mock, actor, tenant.id, nil)

      assert view.gone?
      refute view.body_available?
      assert view.reason == "template_only"
    end

    test "reads a file-backed response body", %{tenant: tenant, actor: actor} do
      mock = create_mock(tenant)

      body = ~s({"name":"Sib","vat_id":"SE1","pad":") <> String.duplicate("x", 70_000) <> ~s("})
      exchange = create_exchange(tenant, %{response_text_body: body})
      finding = create_finding(tenant, mock, exchange)

      view = TestsListTab.drift_sample_view(finding, mock, actor, tenant.id, nil)

      assert view.body_available?
    end
  end

  describe "drift_reason_label/1" do
    test "names every drift-pool reason in plain English" do
      assert TestsListTab.drift_reason_label("template_only") =~ "endpoint template"
      assert TestsListTab.drift_reason_label("conditions") =~ "match conditions"
      assert TestsListTab.drift_reason_label("query_values") =~ "query parameter"
      assert TestsListTab.drift_reason_label("body") =~ "request body"
      assert TestsListTab.drift_reason_label("unknown_body") =~ "could not be read"
    end

    test "an unrecorded reason still says the identity did not match" do
      assert TestsListTab.drift_reason_label(nil) =~ "did not match this mock's identity"
      assert TestsListTab.drift_reason_label("something_new") =~ "did not match"
    end
  end
end
