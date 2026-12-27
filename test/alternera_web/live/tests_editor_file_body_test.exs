defmodule AlterneraWeb.TestsEditorFileBodyTest do
  @moduledoc """
  A mock response body over the inline threshold is stored on disk, which
  leaves `response_text_body` nil. The editor rendered that into its textarea
  and showed a blank box — an 800 KB mock looked identical to a bodyless one,
  with nothing pointing at the file that actually gets served.
  """

  use AlterneraWeb.ConnCase, async: true

  import AlterneraWeb.WorkbenchHelpers
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.BodyStorage
  alias Alternera.Testing.Test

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

    {:ok, _view, html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

    assert html =~ "Stored as file"
    assert html =~ Path.basename(mock.response_body_file_path)
    # The stored size, so the operator can sanity-check completeness against
    # what the upstream actually returned.
    assert html =~ AlterneraWeb.CoreComponents.format_bytes(byte_size(body))
    assert html =~ "Preview only"
    # The head of the real body, not an empty textarea.
    assert html =~ "&quot;id&quot;:1,&quot;name&quot;:&quot;row-1&quot;"
  end

  test "an inline body still renders in the editable textarea", %{conn: conn, tenant: tenant} do
    mock = create_mock(tenant, %{response_text_body: ~s({"ok":true})})
    assert mock.response_storage_type == :inline_text

    {:ok, _view, html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

    refute html =~ "Stored as file"
    assert html =~ "id=\"p0-test_response_body\""
    assert html =~ "&quot;ok&quot;:true"
  end

  test "a mock whose stored file has gone missing says so", %{conn: conn, tenant: tenant} do
    mock = create_mock(tenant, %{response_text_body: big_json_body()})
    File.rm!(mock.response_body_file_path)

    {:ok, _view, html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

    assert html =~ "Stored as file"
    assert html =~ "missing or unreadable"
    assert html =~ "would serve an empty body"
  end

  test "saving without touching the body keeps the file", %{conn: conn, tenant: tenant} do
    body = big_json_body()
    mock = create_mock(tenant, %{response_text_body: body})
    path = mock.response_body_file_path

    {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

    # The "Replace body" textarea is always in the DOM and submits "" when
    # untouched — that must not wipe the stored file.
    view
    |> form("#p0-test-editor-form", test: %{"name" => "renamed", "response_text_body" => ""})
    |> render_submit()

    reloaded = Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)

    assert reloaded.name == "renamed"
    assert reloaded.response_storage_type == :file
    assert reloaded.response_body_file_path == path
    assert File.read!(path) == body
  end

  test "typing a replacement body overwrites the file-backed one", %{conn: conn, tenant: tenant} do
    mock = create_mock(tenant, %{response_text_body: big_json_body()})

    {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

    view
    |> form("#p0-test-editor-form", test: %{"response_text_body" => ~s({"replaced":true})})
    |> render_submit()

    reloaded = Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)

    assert reloaded.response_storage_type == :inline_text
    assert reloaded.response_text_body == ~s({"replaced":true})
  end

  describe "downloading the stored body" do
    test "serves the whole file as an attachment", %{conn: conn, tenant: tenant} do
      body = big_json_body()

      mock =
        create_mock(tenant, %{response_text_body: body, response_content_type: "application/json"})

      {:ok, _view, html} = live_test_editor(conn, "/tests/#{mock.id}/edit")
      assert html =~ ~s(href="/tests/#{mock.id}/response-body")

      conn = get(conn, "/tests/#{mock.id}/response-body")

      assert conn.status == 200
      assert conn.resp_body == body
      [disposition] = Plug.Conn.get_resp_header(conn, "content-disposition")
      assert disposition =~ "attachment"
      # `.bin` on disk, but the declared content type picks the extension.
      assert disposition =~ ".json"
      assert [ct] = Plug.Conn.get_resp_header(conn, "content-type")
      assert ct =~ "application/json"
    end

    test "an inline body has nothing to download", %{conn: conn, tenant: tenant} do
      mock = create_mock(tenant, %{response_text_body: ~s({"ok":true})})

      {:ok, _view, html} = live_test_editor(conn, "/tests/#{mock.id}/edit")
      refute html =~ "/response-body"

      conn = get(conn, "/tests/#{mock.id}/response-body")
      assert conn.status == 404
    end

    test "a missing file is a 404, not a crash", %{conn: conn, tenant: tenant} do
      mock = create_mock(tenant, %{response_text_body: big_json_body()})
      File.rm!(mock.response_body_file_path)

      conn = get(conn, "/tests/#{mock.id}/response-body")
      assert conn.status == 404
    end

    test "a binary body is downloadable even though it cannot be previewed", %{
      conn: conn,
      tenant: tenant
    } do
      body = :binary.copy(<<0, 255, 42, 159, 7>>, 20_000)
      refute String.valid?(body)
      assert byte_size(body) > BodyStorage.inline_threshold()

      mock = create_mock(tenant, %{response_binary_body: body})
      # A large inline binary spills to disk exactly like a large text body.
      assert mock.response_storage_type == :file
      assert is_nil(mock.response_binary_body)
      assert File.read!(mock.response_body_file_path) == body

      {:ok, _view, html} = live_test_editor(conn, "/tests/#{mock.id}/edit")
      assert html =~ "Binary content"
      assert html =~ ~s(href="/tests/#{mock.id}/response-body")

      conn = get(conn, "/tests/#{mock.id}/response-body")
      assert conn.status == 200
      assert conn.resp_body == body
    end

    test "a content type with control characters is not put on the wire", %{
      conn: conn,
      tenant: tenant
    } do
      mock =
        create_mock(tenant, %{
          response_text_body: big_json_body(),
          response_content_type: "text/plain\r\nX-Injected: 1"
        })

      conn = get(conn, "/tests/#{mock.id}/response-body")

      assert conn.status == 200
      assert [ct] = Plug.Conn.get_resp_header(conn, "content-type")
      assert ct =~ "application/octet-stream"
      assert [] == Plug.Conn.get_resp_header(conn, "x-injected")
    end

    test "a script or page type is served as octet-stream, sandboxed", %{
      conn: conn,
      tenant: tenant
    } do
      payload = "alert(document.domain);" <> String.duplicate("//pad\n", 20_000)

      for stored <- ["text/javascript", "text/html; charset=utf-8", "image/svg+xml"] do
        mock = create_mock(tenant, %{response_text_body: payload, response_content_type: stored})
        assert mock.response_storage_type == :file

        resp = get(conn, "/tests/#{mock.id}/response-body")

        assert resp.status == 200
        assert [ct] = Plug.Conn.get_resp_header(resp, "content-type")
        assert ct =~ "application/octet-stream", "#{stored} was served as #{ct}"

        assert ["default-src 'none'; sandbox"] ==
                 Plug.Conn.get_resp_header(resp, "content-security-policy")

        assert ["same-origin"] == Plug.Conn.get_resp_header(resp, "cross-origin-resource-policy")
      end
    end

    test "another tenant's mock is not reachable", %{conn: conn} do
      other = create_tenant(%{name: "Other #{System.unique_integer([:positive])}"})
      mock = create_mock(other, %{response_text_body: big_json_body()})

      conn = get(conn, "/tests/#{mock.id}/response-body")
      assert conn.status == 404
    end
  end

  describe "uploading a replacement body file" do
    test "replaces a file-backed body with the uploaded bytes", %{conn: conn, tenant: tenant} do
      mock = create_mock(tenant, %{response_text_body: big_json_body()})
      old_path = mock.response_body_file_path
      new_body = ~s({"uploaded":true,"rows":[) <> String.duplicate("1,", 40_000) <> "0]}"

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      upload =
        file_input(view, "#p0-test-editor-form", :response_body_file, [
          %{name: "replacement.json", content: new_body, type: "application/json"}
        ])

      assert render_upload(upload, "replacement.json") =~ "replaces the body on save"

      view
      |> form("#p0-test-editor-form", test: %{"response_text_body" => ""})
      |> render_submit()

      reloaded = Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)

      assert reloaded.response_storage_type == :file
      assert reloaded.response_body_file_path != old_path
      # The superseded file is reclaimed, not left behind for nothing to sweep.
      refute File.exists?(old_path)
      # Copied into the tenant's own mock directory, not left in LiveView's tmp dir.
      assert Path.dirname(reloaded.response_body_file_path) == Path.dirname(old_path)
      assert BodyStorage.within_storage_root?(reloaded.response_body_file_path)
      assert File.read!(reloaded.response_body_file_path) == new_body
      assert reloaded.response_body_size == byte_size(new_body)
      assert reloaded.response_content_type == "application/json"
      assert is_nil(reloaded.response_text_body)
    end

    test "an upload beats a typed replacement", %{conn: conn, tenant: tenant} do
      mock = create_mock(tenant, %{response_text_body: big_json_body()})

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      upload =
        file_input(view, "#p0-test-editor-form", :response_body_file, [
          %{name: "small.bin", content: "from-upload", type: "application/octet-stream"}
        ])

      render_upload(upload, "small.bin")

      view
      |> form("#p0-test-editor-form", test: %{"response_text_body" => "typed"})
      |> render_submit()

      reloaded = Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)

      # Even a tiny upload stays file-backed: the operator chose a file.
      assert reloaded.response_storage_type == :file
      assert File.read!(reloaded.response_body_file_path) == "from-upload"
      assert is_nil(reloaded.response_text_body)
      # octet-stream is the browser's guess for an unknown extension, not a
      # declared type — the mock's content type is left alone.
      assert reloaded.response_content_type == mock.response_content_type
    end

    test "turns an inline body into a file-backed one", %{conn: conn, tenant: tenant} do
      mock = create_mock(tenant, %{response_text_body: ~s({"ok":true})})
      assert mock.response_storage_type == :inline_text

      {:ok, view, html} = live_test_editor(conn, "/tests/#{mock.id}/edit")
      assert html =~ "Upload file as body"

      upload =
        file_input(view, "#p0-test-editor-form", :response_body_file, [
          %{name: "body.xml", content: "<ok/>", type: "application/xml"}
        ])

      render_upload(upload, "body.xml")

      view
      |> form("#p0-test-editor-form", test: %{"response_text_body" => ~s({"ok":true})})
      |> render_submit()

      reloaded = Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)

      assert reloaded.response_storage_type == :file
      assert File.read!(reloaded.response_body_file_path) == "<ok/>"
      assert reloaded.response_content_type == "application/xml"
      assert is_nil(reloaded.response_text_body)
    end

    test "an upload never overrides a declared content type", %{conn: conn, tenant: tenant} do
      mock =
        create_mock(tenant, %{
          response_text_body: ~s({"ok":true}),
          response_content_type: "application/vnd.api+json; charset=utf-8"
        })

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      upload =
        file_input(view, "#p0-test-editor-form", :response_body_file, [
          %{name: "payload.json", content: ~s({"v":2}), type: "application/json"}
        ])

      render_upload(upload, "payload.json")

      view
      |> form("#p0-test-editor-form", test: %{"response_text_body" => ~s({"ok":true})})
      |> render_submit()

      reloaded = Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)
      assert reloaded.response_storage_type == :file
      # The browser's extension-based guess must not clobber what the mock declares.
      assert reloaded.response_content_type == "application/vnd.api+json; charset=utf-8"
    end

    test "a failed save keeps the uploaded body for the retry", %{conn: conn, tenant: tenant} do
      mock = create_mock(tenant, %{response_text_body: ~s({"ok":true})})

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      upload =
        file_input(view, "#p0-test-editor-form", :response_body_file, [
          %{name: "body.json", content: ~s({"uploaded":true}), type: "application/json"}
        ])

      render_upload(upload, "body.json")

      # A 1xx status is refused by the write, which runs inside the upload's
      # consume callback (`Validations.StatusCode`).
      html =
        view
        |> form("#p0-test-editor-form", test: %{"status_code" => "101"})
        |> render_submit()

      assert html =~ "The test was not saved."
      assert html =~ "must be a final status, 200..599"
      # The entry is postponed, not consumed: still listed, still ready.
      assert html =~ "replaces the body on save"

      unchanged = Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)
      assert unchanged.response_storage_type == :inline_text
      # The half-made copy was removed — nothing parked outside a saved row.
      assert [] ==
               Path.wildcard(
                 Path.join([BodyStorage.storage_root(), tenant.id, "mock_response_*"])
               )

      # Retry with the cause fixed and NO new file picked.
      view
      |> form("#p0-test-editor-form", test: %{"status_code" => "200"})
      |> render_submit()

      reloaded = Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)
      assert reloaded.response_storage_type == :file
      assert File.read!(reloaded.response_body_file_path) == ~s({"uploaded":true})
    end

    test "removing the file after a failed save leaves nothing behind", %{
      conn: conn,
      tenant: tenant
    } do
      mock = create_mock(tenant, %{response_text_body: ~s({"ok":true})})

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      upload =
        file_input(view, "#p0-test-editor-form", :response_body_file, [
          %{name: "body.json", content: ~s({"uploaded":true}), type: "application/json"}
        ])

      render_upload(upload, "body.json")

      view
      |> form("#p0-test-editor-form", test: %{"status_code" => "99999999999"})
      |> render_submit()

      view
      |> element("button[phx-click=cancel_body_upload]")
      |> render_click()

      refute render(view) =~ "body.json"

      view
      |> form("#p0-test-editor-form", test: %{"status_code" => "200"})
      |> render_submit()

      reloaded = Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)
      assert reloaded.response_storage_type == :inline_text

      assert [] ==
               Path.wildcard(
                 Path.join([BodyStorage.storage_root(), tenant.id, "mock_response_*"])
               )
    end

    test "a rejected (too many files) pick does not block unrelated saves", %{
      conn: conn,
      tenant: tenant
    } do
      body = big_json_body()
      mock = create_mock(tenant, %{response_text_body: body})

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      # Two files against max_entries: 1 — the client refuses the pick, but
      # the entries stay registered server-side and never upload.
      upload =
        file_input(view, "#p0-test-editor-form", :response_body_file, [
          %{name: "one.json", content: "{}", type: "application/json"},
          %{name: "two.json", content: "{}", type: "application/json"}
        ])

      # Under auto_upload the preflight answers ok and parks the refusal on
      # the upload config; the client then cancels locally and never uploads.
      assert {:ok, _} = preflight_upload(upload)
      assert render(view) =~ "Only one file at a time"

      view
      |> form("#p0-test-editor-form", test: %{"name" => "renamed", "response_text_body" => ""})
      |> render_submit()

      reloaded = Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)
      assert reloaded.name == "renamed"
      assert reloaded.response_body_file_path == mock.response_body_file_path
      assert File.read!(reloaded.response_body_file_path) == body
    end

    test "a cancelled upload leaves the body alone", %{conn: conn, tenant: tenant} do
      body = big_json_body()
      mock = create_mock(tenant, %{response_text_body: body})

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      upload =
        file_input(view, "#p0-test-editor-form", :response_body_file, [
          %{name: "nope.json", content: "{}", type: "application/json"}
        ])

      render_upload(upload, "nope.json")

      view
      |> element("button[phx-click=cancel_body_upload]")
      |> render_click()

      refute render(view) =~ "nope.json"

      view
      |> form("#p0-test-editor-form", test: %{"response_text_body" => ""})
      |> render_submit()

      reloaded = Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)
      assert reloaded.response_body_file_path == mock.response_body_file_path
      assert File.read!(reloaded.response_body_file_path) == body
    end
  end
end
