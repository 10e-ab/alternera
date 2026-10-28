defmodule AlterneraProxyWeb.TestsDismissedChangesTest do
  @moduledoc """
  The "Dismissed changes" section of an expanded mock row: read only when
  opened, one item per dismissal that still hides a change, and Restore
  moving the change back among the pending updates.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.DismissedChanges
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestUpdateCandidate

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "dismissed-#{System.unique_integer([:positive])}@test.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    mock = create_mock(tenant)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, mock: mock}
  end

  defp create_mock(tenant) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Dismissed mock #{System.unique_integer([:positive])}",
        type: :mock,
        enabled: true,
        update_available: false,
        status_code: 200,
        response_text_body: ~s({"name":"Alice"}),
        response_content_type: "application/json",
        response_headers: %{"content-type" => "application/json"},
        conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_exchange(tenant) do
    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/users/1",
      status_code: 503,
      request_headers: %{"host" => "api.example.com"},
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"name":"Alice"}),
      response_content_type: "application/json",
      response_time_us: 1000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_dismissed_candidate(tenant, mock) do
    exchange = create_exchange(tenant)

    candidate =
      TestUpdateCandidate
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        test_id: mock.id,
        exchange_id: exchange.id,
        similarity_score: 0.9,
        status_code_changed: true,
        headers_diff: %{},
        response_diff: nil,
        detected_at: DateTime.utc_now(),
        diff_summary: %{
          "fingerprint" => %{"mock" => DismissedChanges.mock_digest(mock), "status" => 503}
        }
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    TestUpdateCandidate.dismiss_update!(candidate, %{dismissed_reason: "User dismissed"},
      tenant: tenant.id,
      authorize?: false
    )
  end

  # The tree is the page's default view; the table is one switch away.
  defp open_expanded_row(conn, mock, mode \\ :tree)

  defp open_expanded_row(conn, mock, :tree) do
    {:ok, view, _html} = live(conn, "/tests")

    view
    |> element(~s([phx-click="toggle_tree_expand"][phx-value-test-id="#{mock.id}"]))
    |> render_click()

    view
  end

  defp open_expanded_row(conn, mock, :table) do
    {:ok, view, _html} = live(conn, "/tests")

    view
    |> element(~s([phx-click="switch_view"][phx-value-mode="table"]))
    |> render_click()

    view
    |> element(~s([data-row-id="#{mock.id}"] > .main-row-content))
    |> render_click()

    view
  end

  test "the section is not read until opened, then lists the dismissal with a Restore",
       %{conn: conn, tenant: tenant, mock: mock} do
    candidate = create_dismissed_candidate(tenant, mock)
    view = open_expanded_row(conn, mock)

    assert has_element?(view, "#dismissed-changes-toggle-#{mock.id}")
    refute has_element?(view, "#dismissed-change-#{candidate.id}")

    view |> element("#dismissed-changes-toggle-#{mock.id}") |> render_click()

    assert has_element?(view, "#dismissed-change-#{candidate.id}", "Changes: Status")
    assert has_element?(view, "#dismissed-change-#{candidate.id}", "User dismissed")
    assert has_element?(view, "#dismissed-changes-count-#{mock.id}", "(1)")
    assert has_element?(view, "#restore-dismissed-#{candidate.id}")

    # Closing it again drops the list.
    view |> element("#dismissed-changes-toggle-#{mock.id}") |> render_click()
    refute has_element?(view, "#dismissed-change-#{candidate.id}")
  end

  for mode <- [:tree, :table] do
    test "Restore moves the change back among the pending updates (#{mode} view)",
         %{conn: conn, tenant: tenant, mock: mock} do
      candidate = create_dismissed_candidate(tenant, mock)
      view = open_expanded_row(conn, mock, unquote(mode))

      view |> element("#dismissed-changes-toggle-#{mock.id}") |> render_click()
      assert has_element?(view, "#dismissed-change-#{candidate.id}")
      refute has_element?(view, review_button(candidate))

      view |> element("#restore-dismissed-#{candidate.id}") |> render_click()

      refute has_element?(view, "#dismissed-change-#{candidate.id}")
      assert has_element?(view, "#dismissed-changes-empty-#{mock.id}")
      assert has_element?(view, review_button(candidate))

      restored =
        Ash.get!(TestUpdateCandidate, candidate.id, authorize?: false, tenant: tenant.id)

      assert is_nil(restored.dismissed_at)
    end
  end

  defp review_button(candidate),
    do: ~s([phx-click="view_diff"][phx-value-candidate-id="#{candidate.id}"])

  test "a mock with nothing dismissed says so", %{conn: conn, mock: mock} do
    view = open_expanded_row(conn, mock)

    view |> element("#dismissed-changes-toggle-#{mock.id}") |> render_click()

    assert has_element?(view, "#dismissed-changes-empty-#{mock.id}")
    assert has_element?(view, "#dismissed-changes-count-#{mock.id}", "(0)")
  end
end
