defmodule AlterneraWeb.TestsEditorNewTestTest do
  @moduledoc """
  Creating a test from scratch in the editor, at `/tests/new`.

  `build_new_test/1` in `TestsLive` seeds the editor with a plain map, and the
  editor's save handler reads `test.request_headers`, `test.query_params` and
  `test.labels` straight off it. The seed named none of the three, and map dot
  access on a missing key raises — so **every** save of a brand-new test took
  the LiveView down with a `KeyError` before it reached the database.

  Nothing covered this path, and it matters more now: creating a mock or spy
  from a recorded exchange navigates here rather than writing the test
  directly, so this screen is the only way any of them get made.
  """

  use AlterneraWeb.ConnCase, async: true

  import AlterneraWeb.WorkbenchHelpers
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Testing.Test

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "New Test Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "new_test_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    %{conn: log_in_user(conn, user), tenant: tenant}
  end

  defp read_tests(tenant) do
    {:ok, tests} =
      Test
      |> Ash.Query.for_read(:read, %{}, authorize?: false, tenant: tenant.id)
      |> Ash.read()

    tests
  end

  defp only_test(tenant) do
    assert [test_record] = read_tests(tenant)
    test_record
  end

  describe "a brand-new mock" do
    test "saves instead of crashing the editor", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live_test_editor(conn, ~p"/tests/new?type=mock")

      view
      |> form("#p0-test-editor-form",
        test: %{
          "name" => "Hand-made mock",
          "type" => "mock",
          "enabled" => "true",
          "priority" => "100",
          "status_code" => "201",
          "response_text_body" => ~s({"ok": true})
        }
      )
      |> render_submit()

      assert Process.alive?(view.pid)

      mock = only_test(tenant)
      assert mock.type == :mock
      assert mock.name == "Hand-made mock"
      assert mock.status_code == 201
    end
  end

  describe "a brand-new spy" do
    test "saves instead of crashing the editor", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live_test_editor(conn, ~p"/tests/new?type=spy")

      view
      |> form("#p0-test-editor-form",
        test: %{
          "name" => "Hand-made spy",
          "type" => "spy",
          "enabled" => "true",
          "priority" => "100"
        }
      )
      |> render_submit()

      assert Process.alive?(view.pid)
      assert only_test(tenant).type == :spy
    end
  end

  describe "a brand-new probe" do
    test "is refused with the probes feature off: back to /tests with a flash", %{
      conn: conn,
      tenant: tenant
    } do
      set_feature_flag(:probes_enabled, false)

      assert {:error, {:live_redirect, %{to: "/tests" <> _, flash: %{"error" => error}}}} =
               live(conn, ~p"/tests/new?type=probe")

      assert error =~ "Probes are not enabled"
      assert read_tests(tenant) == []
    end

    test "keeps the target, method and timeout the form supplied", %{conn: conn, tenant: tenant} do
      set_feature_flag(:probes_enabled, true)

      # `perform_save/6` filters the params through an `accepted_fields`
      # allow-list written for mocks and spies, which named none of the
      # probe-only fields. The resource refuses a probe with no `target_url`,
      # so dropping them did not merely lose the schedule — it made creating a
      # probe in the editor impossible.
      {:ok, view, _html} = live_test_editor(conn, ~p"/tests/new?type=probe")

      view
      |> form("#p0-test-editor-form",
        test: %{
          "name" => "Ping probe",
          "type" => "probe",
          "enabled" => "true",
          "target_url" => "https://api.example.com/ping",
          "target_method" => "GET",
          "timeout_ms" => "15000"
        }
      )
      |> render_submit()

      assert Process.alive?(view.pid)

      probe = only_test(tenant)
      assert probe.type == :probe
      assert probe.target_url == "https://api.example.com/ping"
      assert probe.target_method == "GET"
      assert probe.timeout_ms == 15_000
    end
  end
end
