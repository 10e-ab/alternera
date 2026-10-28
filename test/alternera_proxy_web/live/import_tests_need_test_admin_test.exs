defmodule AlterneraProxyWeb.ImportTestsNeedTestAdminTest do
  @moduledoc """
  Importing a test is a test write, which needs the tenant admin or test
  admin role. For a `log_viewer` the import page leaves the file's tests
  out: the Include row shows Tests unticked and disabled, ticking it by hand
  is refused, and Apply writes no test. A test admin and a tenant admin are
  unaffected.
  """

  # async: false — the module-level Logger override below is process-global.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog

  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Testing.Test

  setup do
    # The test env runs at `level: :none`.
    Logger.put_module_level(AlterneraProxyWeb.TestWriteAccess, :warning)
    on_exit(fn -> Logger.delete_module_level(AlterneraProxyWeb.TestWriteAccess) end)

    {:ok, tenant: create_tenant()}
  end

  defp test_yaml do
    Exporter.to_yaml(%{
      "format_version" => 1,
      "resource_type" => "test",
      "name" => "Imported Mock",
      "type" => "mock",
      "response" => %{"status_code" => 200}
    })
  end

  defp preview(conn, user) do
    {:ok, view, _html} = live(log_in_user(conn, user), "/import")

    view
    |> file_input("#import-upload-form", :import_file, [
      %{name: "test.yaml", content: test_yaml(), type: "application/x-yaml"}
    ])
    |> render_upload("test.yaml")

    view |> element("#import-upload-form") |> render_submit()
    view
  end

  defp test_names(tenant) do
    {:ok, tests} =
      Test
      |> Ash.Query.for_read(:read, %{}, authorize?: false, tenant: tenant.id)
      |> Ash.read()

    Enum.map(tests, & &1.name)
  end

  describe "a log_viewer" do
    setup %{tenant: tenant} do
      {:ok, user: MaskingFixtures.member(tenant, "log_viewer")}
    end

    test "gets the file's tests unticked, disabled and marked", %{conn: conn, user: user} do
      view = preview(conn, user)

      assert has_element?(view, "#import-include-tests[disabled]")
      refute has_element?(view, "#import-include-tests[checked]")
      assert has_element?(view, "#import-tests-read-only-note", "(needs the test admin role)")
    end

    test "is refused when ticking Tests by hand", %{conn: conn, user: user} do
      view = preview(conn, user)

      log =
        capture_log(fn ->
          html = render_click(view, "toggle_include", %{"group" => "tests"})
          assert html =~ "You don&#39;t have permission to import tests"
        end)

      assert log =~ "ImportLive toggle_include refused"
      refute has_element?(view, "#import-include-tests[checked]")
    end

    test "applies the import without writing a test", %{conn: conn, user: user, tenant: tenant} do
      view = preview(conn, user)

      capture_log(fn -> render_click(view, "toggle_include", %{"group" => "tests"}) end)
      html = view |> element("button[phx-click='apply_import']") |> render_click()

      assert html =~ "Import Complete"
      assert test_names(tenant) == []
    end
  end

  for role <- ["test_admin", "tenant_admin"] do
    describe "a #{role}" do
      setup %{tenant: tenant} do
        {:ok, user: MaskingFixtures.member(tenant, unquote(role))}
      end

      test "imports the file's tests", %{conn: conn, user: user, tenant: tenant} do
        view = preview(conn, user)

        assert has_element?(view, "#import-include-tests[checked]")
        refute has_element?(view, "#import-include-tests[disabled]")
        refute has_element?(view, "#import-tests-read-only-note")

        html = view |> element("button[phx-click='apply_import']") |> render_click()

        assert html =~ "Import Complete"
        assert test_names(tenant) == ["Imported Mock"]
      end

      test "is refused at Apply once demoted, and no test is written", %{
        conn: conn,
        user: user,
        tenant: tenant
      } do
        view = preview(conn, user)
        assert has_element?(view, "#import-include-tests[checked]")

        MaskingFixtures.set_role_unannounced(user, tenant, "log_viewer")

        log =
          capture_log(fn ->
            html = view |> element("button[phx-click='apply_import']") |> render_click()
            assert html =~ "You don&#39;t have permission to import tests"
            refute html =~ "Import Complete"
          end)

        assert log =~ "ImportLive apply_import refused"
        assert has_element?(view, "#import-include-tests[disabled]")
        assert test_names(tenant) == []
      end
    end
  end
end
