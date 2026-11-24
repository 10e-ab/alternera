defmodule AlterneraProxyWeb.TestsEditorMaskedFileBodyTest do
  @moduledoc """
  A mock body stored on disk leaves the server two ways: the head-of-file
  preview the editor shows, and the download of the whole file. Both pass
  the tenant's body patterns for a viewer who may not see the recorded
  values (`AlterneraProxy.MaskingAccess`); a viewer who may is shown the
  preview masked until they reveal it, and downloads the stored file.
  """

  # async: false — the LiveView process reads the application-wide settings
  # cache, not the per-test instance an async test gets, so the tenant's
  # mask lists have to be in the global one.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.Test

  @mask AlterneraProxy.Settings.default_mask_value()
  @card "4111-5555-6666"

  setup %{conn: conn} do
    tenant = create_tenant(%{mask_body_patterns: [~s("card":\\s*"[^"]*")]})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    rows = Enum.map_join(1..8_000, ",", fn i -> ~s({"id":#{i},"name":"row-#{i}"}) end)
    body = ~s({"card": "#{@card}", "value":[) <> rows <> "]}"
    assert byte_size(body) > BodyStorage.inline_threshold()

    mock =
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "File mock #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          status_code: 200,
          response_text_body: body,
          response_content_type: "application/json",
          conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    assert mock.response_storage_type == :file

    {:ok,
     conn: conn,
     tenant: tenant,
     mock: mock,
     body: body,
     admin: MaskingFixtures.member(tenant, "tenant_admin"),
     editor: MaskingFixtures.member(tenant, "test_admin")}
  end

  test "a test admin is shown the preview masked, with nothing to reveal", ctx do
    {:ok, view, html} = live(log_in_user(ctx.conn, ctx.editor), "/tests/#{ctx.mock.id}/edit")

    refute html =~ @card
    assert view |> element("#test_response_body_preview") |> render() =~ @mask
    assert has_element?(view, "#test_response_body_preview_masking")

    assert has_element?(
             view,
             "#test_response_body_preview_find[data-mode='text'][data-target-id='test_response_body_preview']"
           )

    refute has_element?(view, "#test_response_body_preview_masking-reveal")

    html =
      view
      |> with_target("[id^='test-editor-component-']")
      |> render_click("reveal_masked_value", %{"row" => "body:response_body_file"})

    refute html =~ @card
  end

  test "a test admin downloads the body masked", ctx do
    conn = get(log_in_user(ctx.conn, ctx.editor), "/tests/#{ctx.mock.id}/response-body")

    assert conn.status == 200
    refute conn.resp_body =~ @card
    assert conn.resp_body =~ @mask
    assert conn.resp_body =~ ~s({"id":8000,"name":"row-8000"})
    assert File.read!(ctx.mock.response_body_file_path) == ctx.body
  end

  test "a tenant admin reveals the preview and downloads the stored file", ctx do
    conn = log_in_user(ctx.conn, ctx.admin)
    {:ok, view, html} = live(conn, "/tests/#{ctx.mock.id}/edit")

    refute html =~ @card
    html = view |> element("#test_response_body_preview_masking-reveal") |> render_click()
    assert html =~ @card

    conn = get(conn, "/tests/#{ctx.mock.id}/response-body")
    assert conn.status == 200
    assert conn.resp_body == ctx.body
  end
end
