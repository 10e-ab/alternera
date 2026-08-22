defmodule ReactiveProxyWeb.TestsEditorFileBodyTest do
  @moduledoc """
  A mock response body over the inline threshold is stored on disk, which
  leaves `response_text_body` nil. The editor rendered that into its textarea
  and showed a blank box — an 800 KB mock looked identical to a bodyless one,
  with nothing pointing at the file that actually gets served.
  """

  use ReactiveProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.BodyStorage
  alias ReactiveProxy.Testing.Test

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_mock(tenant, attrs) do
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
          conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp big_json_body do
    rows = Enum.map_join(1..8_000, ",", fn i -> ~s({"id":#{i},"name":"row-#{i}"}) end)
    ~s({"value":[) <> rows <> "]}"
  end

  test "a file-backed body is shown as a file, with a preview", %{conn: conn, tenant: tenant} do
    body = big_json_body()
    assert byte_size(body) > BodyStorage.inline_threshold()

    mock = create_mock(tenant, %{response_text_body: body})
    assert mock.response_storage_type == :file

    {:ok, _view, html} = live(conn, "/tests/#{mock.id}/edit")

    assert html =~ "Stored as file"
    assert html =~ Path.basename(mock.response_body_file_path)
    # The stored size, so the operator can sanity-check completeness against
    # what the upstream actually returned.
    assert html =~ ReactiveProxyWeb.CoreComponents.format_bytes(byte_size(body))
    assert html =~ "Preview only"
    # The head of the real body, not an empty textarea.
    assert html =~ "&quot;id&quot;:1,&quot;name&quot;:&quot;row-1&quot;"
  end

  test "an inline body still renders in the editable textarea", %{conn: conn, tenant: tenant} do
    mock = create_mock(tenant, %{response_text_body: ~s({"ok":true})})
    assert mock.response_storage_type == :inline_text

    {:ok, _view, html} = live(conn, "/tests/#{mock.id}/edit")

    refute html =~ "Stored as file"
    assert html =~ "id=\"test_response_body\""
    assert html =~ "&quot;ok&quot;:true"
  end

  test "a mock whose stored file has gone missing says so", %{conn: conn, tenant: tenant} do
    mock = create_mock(tenant, %{response_text_body: big_json_body()})
    File.rm!(mock.response_body_file_path)

    {:ok, _view, html} = live(conn, "/tests/#{mock.id}/edit")

    assert html =~ "Stored as file"
    assert html =~ "missing or unreadable"
    assert html =~ "would serve an empty body"
  end

  test "saving without touching the body keeps the file", %{conn: conn, tenant: tenant} do
    body = big_json_body()
    mock = create_mock(tenant, %{response_text_body: body})
    path = mock.response_body_file_path

    {:ok, view, _html} = live(conn, "/tests/#{mock.id}/edit")

    # The "Replace body" textarea is always in the DOM and submits "" when
    # untouched — that must not wipe the stored file.
    view
    |> form("#test-editor-form", test: %{"name" => "renamed", "response_text_body" => ""})
    |> render_submit()

    reloaded = Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)

    assert reloaded.name == "renamed"
    assert reloaded.response_storage_type == :file
    assert reloaded.response_body_file_path == path
    assert File.read!(path) == body
  end

  test "typing a replacement body overwrites the file-backed one", %{conn: conn, tenant: tenant} do
    mock = create_mock(tenant, %{response_text_body: big_json_body()})

    {:ok, view, _html} = live(conn, "/tests/#{mock.id}/edit")

    view
    |> form("#test-editor-form", test: %{"response_text_body" => ~s({"replaced":true})})
    |> render_submit()

    reloaded = Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)

    assert reloaded.response_storage_type == :inline_text
    assert reloaded.response_text_body == ~s({"replaced":true})
  end
end
