defmodule AlterneraWeb.TestsLive.EditorCollabMaskingTest do
  @moduledoc """
  Two tests editors on one editing session, one of them Tess, a test admin
  shown the tenant's masked values masked: a masked value she does not
  touch stays real in the draft and the save, and a masked header she
  renames does not take its hidden value along. The rest of the
  collaborative editor is `AlterneraWeb.TestsLive.EditorCollabTest`.
  """

  # async: false — the LiveView process reads the application-wide settings
  # cache, not the per-test instance an async test gets, so the tenant's
  # mask lists have to be in the global one.
  use AlterneraWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraWeb.TestsEditorCollabHelpers

  alias Alternera.SettingsCache

  setup ctx do
    {:ok, ctx} = setup_tests_editor_collab(ctx)
    SettingsCache.update_tenant_settings_sync(ctx[:tenant].id, ctx[:tenant])
    {:ok, ctx}
  end

  test "a masked value the viewer does not touch stays real in the draft and the save", ctx do
    a = open(ctx.ada, ctx)
    t = open(ctx.tess, ctx)
    refute render(t) =~ secret()

    {t_key, id} = header_row(t, "X-Customer-Ref")
    assert has_element?(t, "#response-header-value-#{t_key}-masked")

    # Tess edits another field and the row's enabled switch, never the value.
    type_name(t, "Renamed by Tess")

    t
    |> element("#response-header-#{t_key} input[phx-click='toggle_response_header']")
    |> render_click()

    t
    |> element("#response-header-#{t_key} input[phx-click='toggle_response_header']")
    |> render_click()

    settle(ctx)
    assert row(ctx, id)["value"] == secret()

    # What Ada changes reaches Tess masked.
    {a_key, ^id} = header_row(a, "X-Customer-Ref")
    a |> element("#response-header-value-#{a_key}-reveal") |> render_click()
    set_header(a, a_key, "value", "cust-NEW-secret")
    settle(ctx)
    refute render(t) =~ "cust-NEW-secret"

    # The changes panel is masked for her too.
    refute t |> element("#test-editing-draft-changes") |> render() =~ "cust-NEW-secret"

    t |> form("#test-editor-form") |> render_submit()
    saved = stored(ctx)
    assert saved.name == "Renamed by Tess"
    assert saved.response_headers["X-Customer-Ref"] == "cust-NEW-secret"
  end

  test "a masked header the viewer renames does not take its hidden value along", ctx do
    t = open(ctx.tess, ctx)
    {key, id} = header_row(t, "X-Customer-Ref")

    set_header(t, key, "name", "X-Visible")
    settle(ctx)

    refute row(ctx, id)["value"] == secret()
    assert row(ctx, id)["name"] == "X-Visible"
  end
end
