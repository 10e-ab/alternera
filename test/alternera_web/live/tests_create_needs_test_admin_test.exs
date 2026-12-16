defmodule AlterneraWeb.TestsCreateNeedsTestAdminTest do
  @moduledoc """
  Creating a test needs the tenant admin or test admin role. On the Tests
  page a `log_viewer` gets no create controls, is turned away from
  `/tests/new`, and has every create event refused when it is pushed by
  hand. A test admin and a tenant admin create a test through the editor.

  The refusals asserted here come from the page's own checks
  (`AlterneraWeb.TestWriteAccess`), so the tests hold whether or not the
  resource policy refuses the create as well.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import ExUnit.CaptureLog
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.RefusalLogHelpers

  alias Alternera.MaskingFixtures
  alias Alternera.Testing.Test

  @notify_timeout 5_000
  @denied "You don't have permission to create tests"

  @create_controls [
    "#new-test-menu-button",
    "#new-test-menu-mock",
    "#new-test-menu-spy",
    "#new-test-button",
    "#tests-empty-state-new-test",
    "[phx-click='new_test']"
  ]

  setup do
    # The test env runs at `level: :none`. A module-scoped level lets the
    # refusals through without unmuting anything else.
    raise_module_level(AlterneraWeb.TestWriteAccess, :warning)

    {:ok, tenant: create_tenant(%{name: "T#{System.unique_integer([:positive])}"})}
  end

  defp sign_in(conn, tenant, role), do: log_in_user(conn, MaskingFixtures.member(tenant, role))

  defp tests(tenant) do
    {:ok, tests} =
      Test
      |> Ash.Query.for_read(:read, %{}, authorize?: false, tenant: tenant.id)
      |> Ash.read()

    tests
  end

  defp assert_refused(view, message) do
    assert_push_event(view, "notification", %{type: "error", message: msg}, @notify_timeout)
    assert msg == message
  end

  defp mock_params(name) do
    %{
      "name" => name,
      "type" => "mock",
      "enabled" => "true",
      "priority" => "100",
      "status_code" => "200",
      "response_text_body" => ~s({"ok": true})
    }
  end

  describe "a log_viewer" do
    setup %{conn: conn, tenant: tenant} do
      {:ok, conn: sign_in(conn, tenant, "log_viewer")}
    end

    test "gets no create controls, in either view", %{conn: conn} do
      for path <- ["/tests", "/tests?tests_view=table"] do
        {:ok, view, _html} = live(conn, path)

        for selector <- @create_controls do
          refute has_element?(view, selector), "#{selector} is offered at #{path}"
        end

        # Reading is untouched.
        assert has_element?(view, "#tests-tabs")
      end
    end

    test "is turned away from /tests/new with a message", %{conn: conn, tenant: tenant} do
      log =
        capture_log(fn ->
          for type <- ["mock", "spy"] do
            assert {:error, {:live_redirect, %{to: "/tests", flash: %{"error" => @denied}}}} =
                     live(conn, "/tests/new?type=#{type}")
          end
        end)

      assert_refusal_logged(log, "TestsLive /tests/new", tenant.id)
      assert tests(tenant) == []
    end

    test "is turned away from an editor seeded from an exchange", %{conn: conn, tenant: tenant} do
      exchange = Alternera.ListFixtures.create_http_exchange(tenant)

      log =
        capture_log(fn ->
          assert {:error, {:live_redirect, %{to: "/tests", flash: %{"error" => @denied}}}} =
                   live(conn, "/tests/new?type=mock&from_exchange=#{exchange.id}")
        end)

      assert_refusal_logged(log, "TestsLive /tests/new", tenant.id)
      assert tests(tenant) == []
    end

    test "is refused when the New Mock event is pushed by hand", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/tests")

      log =
        capture_log(fn ->
          view
          |> with_target("#tests-list-tab-mocks_spies")
          |> render_click("new_test", %{"type" => "mock"})

          assert_refused(view, @denied)
        end)

      assert_refusal_logged(log, "TestsLive new_test", tenant.id)
      assert_patch_or_stay(view)
      assert tests(tenant) == []
    end

    test "is refused when save_test is pushed by hand", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/tests")

      log =
        capture_log(fn ->
          render_hook(view, "save_test", %{"test" => mock_params("Pushed by hand")})
          assert_refused(view, @denied)
        end)

      assert_refusal_logged(log, "TestsLive save_test", tenant.id)
      assert tests(tenant) == []
    end
  end

  for role <- ["test_admin", "tenant_admin"] do
    describe "a #{role}" do
      setup %{conn: conn, tenant: tenant} do
        {:ok, conn: sign_in(conn, tenant, unquote(role))}
      end

      test "gets the create controls", %{conn: conn} do
        {:ok, view, _html} = live(conn, "/tests?tests_view=table")

        assert has_element?(view, "#new-test-menu-button")
        assert has_element?(view, "#new-test-menu-mock", "New Mock")
        assert has_element?(view, "#new-test-menu-spy", "New Spy")
        assert has_element?(view, "#tests-empty-state-new-test")
      end

      test "opens the editor from New Mock and creates the test", %{conn: conn, tenant: tenant} do
        {:ok, view, _html} = live(conn, "/tests")

        view |> element("#new-test-menu-mock") |> render_click()
        {path, _flash} = assert_redirect(view, @notify_timeout)
        assert path =~ "/tests/new?"
        assert path =~ "type=mock"

        {:ok, editor, _html} = live(conn, path)
        assert has_element?(editor, "#test-editor-form")

        editor
        |> form("#test-editor-form", test: mock_params("Made by a #{unquote(role)}"))
        |> render_submit()

        # Save keeps the editor open (feature 055): a new test opens again
        # at its own edit route.
        saved_to = assert_patch(editor, @notify_timeout)
        assert saved_to =~ ~r{/tests/[0-9a-f-]+/edit}
        assert [%{type: :mock, name: name}] = tests(tenant)
        assert name == "Made by a #{unquote(role)}"
      end

      test "creates a mock from a recorded exchange", %{conn: conn, tenant: tenant} do
        exchange =
          Alternera.ListFixtures.create_http_exchange(tenant, %{
            url: "https://seeded.example.test/orders/7",
            response_storage_type: :inline_text,
            response_text_body: ~s({"order": 7}),
            response_content_type: "application/json"
          })

        {:ok, editor, _html} = live(conn, "/tests/new?type=mock&from_exchange=#{exchange.id}")
        assert has_element?(editor, "#test-editor-form")

        editor |> form("#test-editor-form", test: %{}) |> render_submit()

        # Save keeps the editor open (feature 055): a new test opens again
        # at its own edit route.
        saved_to = assert_patch(editor, @notify_timeout)
        assert saved_to =~ ~r{/tests/[0-9a-f-]+/edit}
        assert [%{type: :mock} = mock] = tests(tenant)
        assert mock.created_from_request_id == exchange.id
      end

      test "is refused at Save once demoted, and no test is written", %{
        conn: conn,
        tenant: tenant
      } do
        user = MaskingFixtures.member(tenant, unquote(role))
        {:ok, editor, _html} = live(log_in_user(conn, user), "/tests/new?type=mock")

        MaskingFixtures.set_role_unannounced(user, tenant, "log_viewer")

        log =
          capture_log(fn ->
            editor
            |> form("#test-editor-form", test: mock_params("After the demotion"))
            |> render_submit()
          end)

        assert has_element?(editor, "#test-editor-form-error", @denied)
        assert_refusal_logged(log, "TestsLive.Editor save", tenant.id)
        assert tests(tenant) == []
      end
    end
  end

  describe "a test_admin whose membership is disabled" do
    setup %{conn: conn, tenant: tenant} do
      user = MaskingFixtures.member(tenant, "test_admin")

      Alternera.Accounts.UserTenantMembership
      |> Ash.read!(authorize?: false, tenant: tenant.id)
      |> Enum.find(&(&1.user_id == user.id))
      |> Ash.Changeset.for_update(:update, %{disabled: true})
      |> Ash.update!(authorize?: false, tenant: tenant.id)

      {:ok, conn: log_in_user(conn, user)}
    end

    test "is turned away from /tests/new like a log_viewer", %{conn: conn, tenant: tenant} do
      log =
        capture_log(fn ->
          assert {:error, {:live_redirect, %{to: "/tests", flash: %{"error" => @denied}}}} =
                   live(conn, "/tests/new?type=mock")
        end)

      # A disabled membership leaves the page no tenant at all (G15), so the
      # refusal names none.
      assert_refusal_logged(log, "TestsLive /tests/new", nil)
      assert tests(tenant) == []
    end
  end

  # The refused click leaves the page where it was.
  defp assert_patch_or_stay(view) do
    refute_redirected(view, "/tests/new")
    assert has_element?(view, "#tests-tabs")
  end
end
