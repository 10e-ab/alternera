defmodule AlterneraWeb.TestsEditorResponseScriptTest do
  @moduledoc """
  The mock editor's response script (`Testing.MockScript`): *Convert to
  script* fills in a starter from the stored response, Save stores it, a
  script that does not parse is refused beside the field, and *Remove
  script* serves the stored response again.
  """

  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Testing.Test

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Test Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_test(tenant, attrs) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Mock #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          priority: 50,
          status_code: 200,
          response_text_body: ~s({"id": 7, "status": "open"}),
          response_content_type: "application/json",
          conditions: %{
            "0" => %{"type" => "method", "value" => "GET"},
            "1" => %{"type" => "path", "pattern" => "/api/test", "operator" => "matches"}
          }
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp reload(mock, tenant),
    do: Ash.get!(Test, mock.id, actor: Alternera.SystemActor.new(), tenant: tenant.id)

  defp submit(view, mock, extra) do
    view
    |> form("#p0-test-editor-form",
      test:
        Map.merge(
          %{
            "name" => mock.name,
            "type" => "mock",
            "enabled" => "true",
            "priority" => "50",
            "status_code" => "200",
            "response_delay_ms" => "0"
          },
          extra
        )
    )
    |> render_submit()
  end

  test "Convert to script fills in a starter from the stored response",
       %{conn: conn, tenant: tenant} do
    mock = create_test(tenant, %{})
    {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

    refute has_element?(view, "textarea#p0-test_response_script")
    refute has_element?(view, "#p0-test-response-script-remove")

    view |> element("#p0-test-response-script-convert") |> render_click()

    assert has_element?(view, "textarea#p0-test_response_script[phx-hook=LuaEditor]")
    # A find box over the code editor, as the Script step's.
    assert has_element?(view, "textarea#p0-test_response_script[data-find='true']")

    assert has_element?(
             view,
             "#p0-test_response_script_find[phx-hook='EditorFind'][data-mode='editor'][data-target-id='p0-test_response_script']"
           )

    assert has_element?(view, "#p0-test-response-script-remove")
    refute has_element?(view, "#p0-test-response-script-convert")

    script = view |> element("textarea#p0-test_response_script") |> render()
    # The code editor completes and documents a mock script's names.
    assert has_element?(view, ~s(textarea#p0-test_response_script[data-language="lua_mock"]))
    # Format, as the Script step's: StyLua in a worker.
    assert has_element?(view, "#p0-test-response-script-format")

    assert has_element?(
             view,
             ~s(textarea#p0-test_response_script[data-format-error="p0-test_response_script-format-error"])
           )

    assert has_element?(view, "#p0-test_response_script-format-error[hidden]")
    assert has_element?(view, "#p0-test_response_script-format-failed[hidden]")
    assert script =~ "return {"
    assert script =~ "status = 200"
    assert script =~ "obj("
    assert script =~ "&quot;open&quot;" or script =~ ~s("open")

    assert render(view) =~
             "Runs on every serve; what it returns is the response, and a field it leaves out keeps the stored one."
  end

  test "Convert comments out the status and headers, so the stored ones are sent",
       %{conn: conn, tenant: tenant} do
    mock =
      create_test(tenant, %{status_code: 201, response_headers: %{"x-trace" => "abc123"}})

    {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")
    view |> element("#p0-test-response-script-convert") |> render_click()

    script = view |> element("textarea#p0-test_response_script") |> render()
    assert script =~ "-- status = 201,"
    assert script =~ "-- headers = {},"
    refute script =~ "abc123"

    # The stored status and header are still sent.
    assert has_element?(view, "#p0-test-response-script-preview-status", "201")
    assert has_element?(view, "#p0-test-response-script-preview-result", "x-trace")
  end

  test "a text mock's starter writes the stored body as a Lua string",
       %{conn: conn, tenant: tenant} do
    mock =
      create_test(tenant, %{response_text_body: "hello", response_content_type: "text/plain"})

    {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")
    view |> element("#p0-test-response-script-convert") |> render_click()

    script = view |> element("textarea#p0-test_response_script") |> render()
    assert script =~ "return {"
    assert script =~ "hello"
    refute script =~ "json.encode"
  end

  test "the stored-response note shows only while the mock has a script",
       %{conn: conn, tenant: tenant} do
    mock = create_test(tenant, %{})
    {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

    refute has_element?(view, "#p0-test-response-script-note")

    view |> element("#p0-test-response-script-convert") |> render_click()

    assert has_element?(view, "#p0-test-response-script-note", "The response script answers")
    assert has_element?(view, "#p0-test-response-script-note", "The script decides what is sent.")
    assert has_element?(view, "#p0-test-response-script-note", "res.*")

    view |> element("#p0-test-response-script-remove") |> render_click()

    refute has_element?(view, "#p0-test-response-script-note")
  end

  test "Save stores the script", %{conn: conn, tenant: tenant} do
    mock = create_test(tenant, %{})
    {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

    view |> element("#p0-test-response-script-convert") |> render_click()
    submit(view, mock, %{"response_script" => ~s(return "scripted")})

    assert reload(mock, tenant).response_script == ~s(return "scripted")
  end

  test "a script that does not parse is refused beside the field",
       %{conn: conn, tenant: tenant} do
    mock = create_test(tenant, %{})
    {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

    view |> element("#p0-test-response-script-convert") |> render_click()
    submit(view, mock, %{"response_script" => "return ("})

    assert Process.alive?(view.pid)
    assert has_element?(view, "#p0-test_response_script_errors", "does not parse")
    assert reload(mock, tenant).response_script == nil
  end

  test "Remove script clears it and Save serves the stored response again",
       %{conn: conn, tenant: tenant} do
    mock = create_test(tenant, %{response_script: ~s(return "scripted")})
    {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

    assert view |> element("textarea#p0-test_response_script") |> render() =~ "scripted"

    view |> element("#p0-test-response-script-remove") |> render_click()

    refute has_element?(view, "textarea#p0-test_response_script")
    assert has_element?(view, "#p0-test-response-script-convert")

    submit(view, mock, %{})
    assert reload(mock, tenant).response_script == nil
  end

  describe "stored body while scripted" do
    test "the body block is hidden with a script and back after Remove",
         %{conn: conn, tenant: tenant} do
      mock = create_test(tenant, %{})
      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      assert has_element?(view, "#p0-test-response-body-block textarea#p0-test_response_body")
      # A find box over the plain textarea, its marks on the mirror beside it.
      assert has_element?(
               view,
               "#p0-test_response_body_find[data-mode='textarea'][data-target-id='p0-test_response_body']"
             )

      assert has_element?(view, "#p0-test_response_body-find-mirror[phx-update='ignore']")

      view |> element("#p0-test-response-script-convert") |> render_click()

      refute has_element?(view, "#p0-test-response-body-block")
      refute has_element?(view, "textarea#p0-test_response_body")
      # The rest of the stored response stays editable.
      assert has_element?(view, "#p0-test_status_code")
      assert has_element?(view, "#p0-test_response_delay")
      assert has_element?(view, "#p0-test_response_content_encoding")

      view |> element("#p0-test-response-script-remove") |> render_click()

      assert has_element?(view, "#p0-test-response-body-block textarea#p0-test_response_body")
    end

    test "saving with a script keeps the stored body", %{conn: conn, tenant: tenant} do
      mock = create_test(tenant, %{response_script: ~s(return "scripted")})
      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      refute has_element?(view, "textarea#p0-test_response_body")

      # The form as the browser posts it: no body field.
      view
      |> form("#p0-test-editor-form",
        test: %{"name" => mock.name, "response_script" => ~s(return "edited")}
      )
      |> render_submit()

      reloaded = reload(mock, tenant)
      assert reloaded.response_script == ~s(return "edited")
      assert reloaded.response_text_body == mock.response_text_body
    end
  end

  describe "preview" do
    defp edit_script(view, mock, script) do
      view
      |> form("#p0-test-editor-form",
        test: %{"name" => mock.name, "status_code" => "200", "response_script" => script}
      )
      |> render_change()
    end

    test "has no request inputs", %{conn: conn, tenant: tenant} do
      mock = create_test(tenant, %{response_script: ~s(return "x")})
      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      refute has_element?(view, "#p0-test-response-script-preview-form")
      # The body's find box is the only input: it searches, it asks nothing.
      refute has_element?(view, "#p0-test-response-script-preview input:not([id$='-find-input'])")
      assert has_element?(view, "#p0-test-response-script-preview-body-find-input")
      refute has_element?(view, "#p0-test-response-script-preview textarea")
      refute has_element?(view, "#p0-test-response-script-preview select")
    end

    test "runs on mount for a mock with a script", %{conn: conn, tenant: tenant} do
      mock = create_test(tenant, %{response_script: ~s(return "from-the-saved-script")})
      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      assert has_element?(view, "#p0-test-response-script-preview-status", "200")
      assert has_element?(view, "#p0-test-response-script-preview-body", "from-the-saved-script")
      assert has_element?(view, "#p0-test-response-script-preview-body-find[data-mode='text']")
    end

    test "runs after Convert", %{conn: conn, tenant: tenant} do
      mock = create_test(tenant, %{})
      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      refute has_element?(view, "#p0-test-response-script-preview")

      view |> element("#p0-test-response-script-convert") |> render_click()

      assert has_element?(view, "#p0-test-response-script-preview-status", "200")
      assert has_element?(view, "#p0-test-response-script-preview-result", "ok")
      assert has_element?(view, "#p0-test-response-script-preview-body", "open")
    end

    test "runs again when the script is edited", %{conn: conn, tenant: tenant} do
      mock = create_test(tenant, %{response_script: ~s(return "from-the-saved-script")})
      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      edit_script(
        view,
        mock,
        ~s|return { status = 201, body = json.encode(obj("p", req.path)) }|
      )

      assert has_element?(view, "#p0-test-response-script-preview-status", "201")
      assert has_element?(view, "#p0-test-response-script-preview-body", "/")
      assert has_element?(view, "#p0-test-response-script-preview-result", "ok")
      refute has_element?(view, "#p0-test-response-script-preview-body", "from-the-saved-script")
    end

    test "an editor opening on an unsaved draft previews the draft",
         %{conn: conn, tenant: tenant} do
      mock = create_test(tenant, %{response_script: ~s(return "from-the-saved-script")})
      {:ok, first, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")
      edit_script(first, mock, ~s|return { status = 202, body = "from-the-draft" }|)

      {:ok, second, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      assert has_element?(second, "#p0-test-response-script-preview-status", "202")
      assert has_element?(second, "#p0-test-response-script-preview-body", "from-the-draft")
    end

    test "a failing script shows the error callout", %{conn: conn, tenant: tenant} do
      mock = create_test(tenant, %{response_script: ~s|error("boom")|})
      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      assert has_element?(view, "#p0-test-response-script-preview-status", "500")

      assert has_element?(
               view,
               "#p0-test-response-script-preview-result",
               "Mock response script failed"
             )

      assert render(view) =~ "The script failed"
    end

    test "runs on the request prefilled from the mock's conditions",
         %{conn: conn, tenant: tenant} do
      mock =
        create_test(tenant, %{
          response_script: ~s|return req.headers["alternera-test-id"]|,
          conditions: %{
            "0" => %{"type" => "method", "value" => "POST"},
            "1" => %{"type" => "path", "pattern" => "/orders/1", "operator" => "equals"},
            "2" => %{
              "type" => "header",
              "field" => "ALTERNERA-TEST-ID",
              "operator" => "equals",
              "value" => "abc-123"
            }
          }
        })

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      assert has_element?(view, "#p0-test-response-script-preview-request", "POST")
      assert has_element?(view, "#p0-test-response-script-preview-request", "/orders/1")

      assert has_element?(
               view,
               "#p0-test-response-script-preview-request",
               "ALTERNERA-TEST-ID: abc-123"
             )

      assert has_element?(view, "#p0-test-response-script-preview-body", "abc-123")
    end

    test "a template path is filled with its parameters' names",
         %{conn: conn, tenant: tenant} do
      mock =
        create_test(tenant, %{
          response_script:
            ~s|return json.encode(obj("id", req.path_params.id, "path", req.path))|,
          conditions: %{
            "0" => %{"type" => "method", "value" => "GET"},
            "1" => %{"type" => "path", "pattern" => "/orders/{id}", "operator" => "template"}
          }
        })

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      assert has_element?(view, "#p0-test-response-script-preview-request", "/orders/id")
      assert has_element?(view, "#p0-test-response-script-preview-body", ~s("id": "id"))
      assert has_element?(view, "#p0-test-response-script-preview-body", ~s("path": "/orders/id"))
    end

    test "an equals_with_query path gives the path and its query",
         %{conn: conn, tenant: tenant} do
      mock =
        create_test(tenant, %{
          response_script: ~s|return "b=" .. req.query.b|,
          conditions: %{
            "0" => %{"type" => "method", "value" => "GET"},
            "1" => %{
              "type" => "path",
              "pattern" => "/get?b=2&a=1",
              "operator" => "equals_with_query"
            }
          }
        })

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      assert has_element?(view, "#p0-test-response-script-preview-request", "/get?b=2&a=1")
      assert has_element?(view, "#p0-test-response-script-preview-body", "b=2")
    end

    test "a request_body condition gives the body", %{conn: conn, tenant: tenant} do
      mock =
        create_test(tenant, %{
          response_script: ~s|return "len=" .. #req.body|,
          conditions: %{
            "0" => %{"type" => "method", "value" => "POST"},
            "1" => %{"type" => "path", "pattern" => "/echo", "operator" => "equals"},
            "2" => %{"type" => "request_body", "operator" => "contains", "value" => "needle"}
          }
        })

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      assert has_element?(view, "#p0-test-response-script-preview-body", "len=6")
      assert has_element?(view, "#p0-test-response-script-preview-request", "body 6 bytes")
    end

    test "a negated condition names nothing", %{conn: conn, tenant: tenant} do
      mock =
        create_test(tenant, %{
          response_script: ~s|return req.path|,
          conditions: %{
            "0" => %{"type" => "method", "value" => "GET"},
            "1" => %{
              "type" => "path",
              "pattern" => "/never",
              "operator" => "equals",
              "negate" => true
            }
          }
        })

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      refute has_element?(view, "#p0-test-response-script-preview-request", "/never")
    end

    test "a request without a body condition has an empty body",
         %{conn: conn, tenant: tenant} do
      mock = create_test(tenant, %{response_script: ~s|return tostring(req.body == "")|})
      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      assert has_element?(view, "#p0-test-response-script-preview-body", "true")
      refute has_element?(view, "#p0-test-response-script-preview-request", "body")
    end

    test "running the preview leaves the test alone", %{conn: conn, tenant: tenant} do
      mock = create_test(tenant, %{response_script: ~s(return "saved")})
      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      view |> element("#p0-test-response-script-preview-run") |> render_click()
      assert has_element?(view, "#p0-test-response-script-preview-body", "saved")

      assert has_element?(view, "#wb-test-editor-save[disabled]")
      reloaded = reload(mock, tenant)
      assert reloaded.response_script == ~s(return "saved")
      assert reloaded.updated_at == mock.updated_at

      view |> element("#p0-test-response-script-remove") |> render_click()
      refute has_element?(view, "#p0-test-response-script-preview")
    end
  end

  test "a spy has no response script", %{conn: conn, tenant: tenant} do
    spy = create_test(tenant, %{type: :spy})
    {:ok, view, _html} = live_test_editor(conn, "/tests/#{spy.id}/edit")

    refute has_element?(view, "#p0-test-response-script")
  end
end
