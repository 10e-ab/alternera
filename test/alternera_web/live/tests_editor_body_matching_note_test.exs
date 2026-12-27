defmodule AlterneraWeb.TestsEditorBodyMatchingNoteTest do
  @moduledoc """
  The note under the match conditions of a test with a body condition: that
  the condition is inactive while the tenant has body matching off, what it
  costs while it is on, and the refusal of a test with body conditions only.
  """

  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import ExUnit.CaptureLog

  alias Alternera.Testing.ConditionEvaluator
  alias Alternera.Testing.Test
  alias AlterneraWeb.TestsLive.Editor

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Body Note Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  @method %{"type" => "method", "value" => "POST", "enabled" => true}
  @body %{
    "type" => "request_body",
    "operator" => "contains",
    "value" => "order",
    "enabled" => true
  }

  defp create_mock(tenant, conditions) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Mock #{System.unique_integer([:positive])}",
        type: :mock,
        enabled: true,
        priority: 50,
        status_code: 200,
        response_text_body: ~s({"ok": true}),
        conditions: conditions
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  test "with body matching off, says the condition is inactive and links to the setting", %{
    conn: conn,
    tenant: tenant
  } do
    mock = create_mock(tenant, %{"0" => @method, "1" => @body})

    {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

    note = view |> element("#p0-body-matching-off-note") |> render()

    assert note =~
             "Body matching is off for this tenant, so this condition never matches and the test never matches"

    assert has_element?(
             view,
             "#p0-body-matching-off-note a#p0-body-matching-settings-link[href='/tenants/#{tenant.id}?tenants_tab=settings']"
           )

    refute has_element?(view, "#p0-body-matching-cost-note")
    refute has_element?(view, "#p0-body-matching-needs-other-condition")
  end

  describe "the note itself" do
    # Rendered directly: the mounted editor reads the tenant's setting from
    # the application-wide settings cache, which an async test does not
    # write to (it has an instance of its own that the LiveView process does
    # not see). The mounted case is in TestsEditorBodyMatchingOnTest.
    defp note(assigns) do
      render_component(
        &Editor.body_matching_note/1,
        Map.merge(
          %{enabled: true, max_bytes: 65_536, tenant_id: Ecto.UUID.generate()},
          assigns
        )
      )
    end

    test "with body matching on, says what it costs and shows the cap" do
      html = note(%{conditions: %{"0" => @method, "1" => @body}, max_bytes: 131_072})

      assert html =~ ~s(id="body-matching-cost-note")
      assert html =~ "holds the request body in memory"
      assert html =~ "131,072 bytes"
      assert html =~ "A body larger than the cap is not matched"
      refute html =~ ~s(id="body-matching-off-note")
      refute html =~ ~s(id="body-matching-needs-other-condition")
    end

    test "with body conditions only, says another condition is needed" do
      html = note(%{conditions: %{"1" => @body}})

      assert html =~ ~s(id="body-matching-needs-other-condition")
      assert html =~ "needs at least one other condition"
    end

    test "takes a list of conditions and ignores disabled ones" do
      assert note(%{conditions: [@method, Map.put(@body, "enabled", false)]}) |> String.trim() ==
               ""
    end
  end

  test "one note for several body conditions", %{conn: conn, tenant: tenant} do
    json = %{
      "type" => "request_body_json",
      "value" => "$.id",
      "expected_value" => "1",
      "enabled" => true
    }

    mock = create_mock(tenant, %{"0" => @method, "1" => @body, "2" => json})

    {:ok, _view, html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

    assert html |> String.split(~s(id="p0-body-matching-off-note")) |> length() == 2
  end

  test "without a body condition neither note renders", %{conn: conn, tenant: tenant} do
    mock = create_mock(tenant, %{"0" => @method})

    {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

    refute has_element?(view, "#p0-body-matching-off-note")
    refute has_element?(view, "#p0-body-matching-cost-note")
  end

  test "a disabled body condition renders no note", %{conn: conn, tenant: tenant} do
    mock = create_mock(tenant, %{"0" => @method, "1" => Map.put(@body, "enabled", false)})

    {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

    refute has_element?(view, "#p0-body-matching-off-note")
    refute has_element?(view, "#p0-body-matching-cost-note")
  end

  test "the picker marks the three body types", %{conn: conn} do
    {:ok, view, _html} = live_test_editor(conn, "/tests/new?type=mock")

    for type <- ConditionEvaluator.body_condition_types() do
      option = view |> element("#p0-add-condition-picker option[value='#{type}']") |> render()
      assert option =~ "holds the body in memory"
    end

    option = view |> element("#p0-add-condition-picker option[value='path']") |> render()
    refute option =~ "holds the body in memory"
  end

  test "saving a test with body conditions only shows the validation message", %{
    conn: conn,
    tenant: tenant
  } do
    mock = create_mock(tenant, %{"0" => @method, "1" => @body})

    {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

    view
    |> element("input[phx-click='toggle_condition'][phx-value-key='0']")
    |> render_click()

    assert has_element?(
             view,
             "#p0-body-matching-off-note #p0-body-matching-needs-other-condition"
           )

    # The refusal is logged as an error; keep it out of the test output.
    capture_log(fn ->
      view |> form("#p0-test-editor-form") |> render_submit()
    end)

    assert has_element?(view, "#p0-test-editor-form-error")

    message = view |> element("#p0-conditions-errors") |> render()
    assert message =~ "a body condition needs at least one other condition"

    stored = Ash.get!(Test, mock.id, tenant: tenant.id, authorize?: false)
    assert get_in(stored.conditions, ["0", "enabled"]) == true
  end
end
