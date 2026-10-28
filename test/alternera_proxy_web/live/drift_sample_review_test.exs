defmodule AlterneraProxyWeb.DriftSampleReviewTest do
  @moduledoc """
  The review modal for a body-drift finding: the representative sample is
  shown as a real diff, the identity mismatch is named, and the one override
  writes the sampled response into the mock.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestUpdateCandidate

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "drift-#{System.unique_integer([:positive])}@test.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_exchange(tenant) do
    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/users/456",
      status_code: 201,
      request_headers: %{"host" => "api.example.com"},
      response_headers: %{"content-type" => "application/json", "x-request-id" => "sample-1"},
      response_text_body: ~s({"name":"Sib","vat_id":"SE1"}),
      response_content_type: "application/json",
      response_time_us: 1000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_mock(tenant) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Drift mock #{System.unique_integer([:positive])}",
        type: :mock,
        enabled: true,
        update_available: true,
        status_code: 200,
        response_text_body: ~s({"name":"Alice"}),
        response_content_type: "application/json",
        response_headers: %{"content-type" => "application/json", "x-request-id" => "mock-1"},
        conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_finding(tenant, test, exchange, summary_overrides) do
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
      diff_summary:
        %{
          "comparison" => "body_drift",
          "representative_reason" => "template_only",
          "sampled" => 3,
          "window_hours" => 24,
          "recorded_paths" => 1,
          "paths_added" => %{"$.vat_id" => 3},
          "paths_removed" => %{},
          "map_guarded" => []
        }
        |> Map.merge(summary_overrides)
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp open_review(conn, tenant, summary_overrides \\ %{}) do
    mock = create_mock(tenant)
    exchange = create_exchange(tenant)
    finding = create_finding(tenant, mock, exchange, summary_overrides)

    {:ok, view, _html} = live(conn, "/tests")

    html =
      view
      |> element(~s([phx-click="review_updates"]))
      |> render_click()

    {view, html, mock, exchange, finding}
  end

  test "the modal shows the sample diff and names the identity mismatch",
       %{conn: conn, tenant: tenant} do
    {_view, html, _mock, _exchange, _finding} = open_review(conn, tenant)

    assert html =~ "Endpoint Drift"
    assert html =~ "Representative response"
    # The caveat: this response answered a different request.
    assert html =~ "endpoint template"
    assert html =~ "repoints the mock at a different request&#39;s response"
    # A real diff of the bodies, not just the path list.
    assert html =~ "vat_id"
    assert html =~ "Update mock from this response"
  end

  test "the modal says why the sample counts as this mock's endpoint",
       %{conn: conn, tenant: tenant} do
    {view, _html, _mock, _exchange, _finding} =
      open_review(conn, tenant, %{
        "representative_endpoint" => "http://localhost:8091/v1/forecast",
        "representative_via" => "host_path",
        "representative_reason" => "conditions"
      })

    assert has_element?(view, "#drift-match-explanation", "Same endpoint:")
    assert has_element?(view, "#drift-match-explanation", "http://localhost:8091/v1/forecast")
    assert has_element?(view, "#drift-match-explanation", "matches this mock's host and path")
    assert has_element?(view, "#drift-match-explanation", "differs in: match conditions")
    # A drift finding carries no pairing of its own.
    refute has_element?(view, "#candidate-match-explanation")
  end

  test "an unknown via is left out of the endpoint line",
       %{conn: conn, tenant: tenant} do
    {view, _html, _mock, _exchange, _finding} =
      open_review(conn, tenant, %{
        "representative_endpoint" => "https://api.example.com/users/456",
        "representative_via" => "something_new"
      })

    assert has_element?(view, "#drift-match-explanation", "https://api.example.com/users/456")
    assert has_element?(view, "#drift-match-explanation", "differs in: URL")
    refute has_element?(view, "#drift-match-explanation", "this mock's")
  end

  test "a finding recorded without the endpoint shows no endpoint line",
       %{conn: conn, tenant: tenant} do
    {view, _html, _mock, _exchange, finding} = open_review(conn, tenant)

    assert has_element?(view, "#drift-review-#{finding.id}")
    refute has_element?(view, "#drift-match-explanation")
  end

  test "path counts are shown against the whole window when every sample carried the parent",
       %{conn: conn, tenant: tenant} do
    {_view, html, _mock, _exchange, _finding} = open_review(conn, tenant)

    assert html =~ "in 3 of 3 responses"
    refute html =~ "carrying its parent"
  end

  test "path counts name the narrower denominator when some samples carried no parent",
       %{conn: conn, tenant: tenant} do
    {_view, html, _mock, _exchange, _finding} =
      open_review(conn, tenant, %{
        "sampled" => 9,
        "paths_removed" => %{"$.value[].legacy" => 5},
        "paths_observed" => %{"$.value[].legacy" => 5, "$.vat_id" => 9}
      })

    assert html =~ "missing in 5 of 5 responses carrying its parent"
    assert html =~ "in 3 of 9 responses"
  end

  test "the override writes the sampled response into the mock",
       %{conn: conn, tenant: tenant} do
    {view, _html, mock, exchange, finding} = open_review(conn, tenant)

    view
    |> element(~s([phx-click="apply_drift_sample"]))
    |> render_click()

    updated = Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)

    assert updated.response_text_body == exchange.response_text_body
    assert updated.status_code == 201
    assert updated.response_content_type == "application/json"
    assert updated.last_updated_from_exchange_id == exchange.id

    # Response headers describe the sampled request, not this mock — they are
    # deliberately left alone.
    assert updated.response_headers["x-request-id"] == "mock-1"

    # A drift finding has no per-section state to go quiet, so the override
    # settles it directly.
    settled = Ash.get!(TestUpdateCandidate, finding.id, authorize?: false, tenant: tenant.id)
    assert settled.applied_at != nil
  end

  test "the override clears the update badge, not just the finding",
       %{conn: conn, tenant: tenant} do
    {view, _html, mock, _exchange, _finding} = open_review(conn, tenant)

    view
    |> element(~s([phx-click="apply_drift_sample"]))
    |> render_click()

    # `update_available` drives the row's Update chip and the "Review N
    # updates" badge. Settling the candidate alone left both in place, so the
    # badge kept offering a review that then answered "No updates to review".
    updated = Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)
    refute updated.update_available

    html = render(view)
    assert html =~ "this update was applied"
    refute html =~ "Review 1 update"
  end
end
