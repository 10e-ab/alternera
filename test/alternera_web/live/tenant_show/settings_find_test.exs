defmodule AlterneraWeb.TenantShow.SettingsFindTest do
  @moduledoc """
  Find a setting on the tenant page: results stand in the page's place while
  something is typed, a pick opens the setting's page and brings its field
  into view, and what was typed in an open form is still there. All, Not
  default and Unsaved choose which of a page's settings show.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Accounts.Tenant

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp page(conn, tenant, tab) do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=#{tab}")
    view
  end

  defp find(view, query),
    do: view |> form("#settings-find-form", %{"q" => query}) |> render_change()

  defp change(view, params),
    do: view |> form("#tenant-settings-form", %{"form" => params}) |> render_change()

  test "the box is on every page and names the tenant", %{conn: conn, tenant: tenant} do
    for tab <- ~w(overview settings clients variables storage) do
      assert conn
             |> page(tenant, tab)
             |> has_element?("#settings-find label", "Find a setting in #{tenant.name}")
    end
  end

  test "results take the page's place and an empty box brings it back",
       %{conn: conn, tenant: tenant} do
    view = page(conn, tenant, "settings")
    find(view, "read timeout")

    assert has_element?(view, "#setting-result-pool_tuning-read_timeout_ms", "Read timeout (ms)")
    assert has_element?(view, "#settings-find-count", ~r/1 of \d+ settings/)
    assert has_element?(view, "#tenant-page-content.hidden #tenant-settings-form")

    find(view, "")
    refute has_element?(view, "#settings-results")
    refute has_element?(view, "#tenant-page-content.hidden")
  end

  test "says when nothing matches", %{conn: conn, tenant: tenant} do
    view = page(conn, tenant, "settings")
    find(view, "zzz-nothing")
    assert has_element?(view, "#settings-results-empty", "zzz-nothing")
  end

  test "a pick opens its page at the field", %{conn: conn, tenant: tenant} do
    view = page(conn, tenant, "settings")
    find(view, "read timeout")
    view |> element("#setting-result-pool_tuning-read_timeout_ms") |> render_click()

    assert_patch(view)
    assert has_element?(view, "[data-setting=read_timeout_ms]")
    refute has_element?(view, "#settings-results")
    assert_push_event(view, "settings:reveal", %{field: "read_timeout_ms"})
    assert_push_event(view, "settings:find_clear", %{})
  end

  test "Enter opens the first result", %{conn: conn, tenant: tenant} do
    view = page(conn, tenant, "settings")
    view |> form("#settings-find-form", %{"q" => "read timeout"}) |> render_submit()

    assert_patch(view)
    assert_push_event(view, "settings:reveal", %{field: "read_timeout_ms"})
  end

  test "typed values survive a search, and their result says so", %{conn: conn, tenant: tenant} do
    view = page(conn, tenant, "performance")
    change(view, %{"read_timeout_ms" => "61000"})
    find(view, "read timeout")

    row = "#setting-result-pool_tuning-read_timeout_ms"
    assert has_element?(view, row, "edited, not saved")
    view |> element(row) |> render_click()

    assert has_element?(view, "#tenant-settings-read-timeout-ms[value='61000']")
    assert has_element?(view, "#tenant-settings-unsaved", "1 unsaved change")
    assert_push_event(view, "settings:reveal", %{field: "read_timeout_ms"})
  end

  test "a pick on another page asks before unsaved changes are lost",
       %{conn: conn, tenant: tenant} do
    view = page(conn, tenant, "performance")
    change(view, %{"read_timeout_ms" => "61000"})
    find(view, "masked headers")
    view |> element("#setting-result-masking-mask_headers") |> render_click()

    refute has_element?(view, "#settings-results")
    assert has_element?(view, "#tenant-settings-leave-question", "open Privacy?")

    view |> element("#tenant-settings-keep-editing") |> render_click()
    assert has_element?(view, "#tenant-settings-read-timeout-ms[value='61000']")

    find(view, "masked headers")
    view |> element("#setting-result-masking-mask_headers") |> render_click()
    view |> element("#tenant-settings-discard-leave") |> render_click()
    assert_patch(view)
    assert has_element?(view, "[data-setting=mask_headers]")
    assert_push_event(view, "settings:reveal", %{field: "mask_headers"})
  end

  test "edits gone with their page, by Back, are not called unsaved",
       %{conn: conn, tenant: tenant} do
    for tab <- ~w(assistant key_exchange privacy) do
      view = page(conn, tenant, "performance")
      change(view, %{"read_timeout_ms" => "61000"})
      render_patch(view, ~p"/tenants/#{tenant.id}?tenants_tab=#{tab}")

      # Key exchange reads the recorded connections in a task, which the click
      # below cancels with its page. A task killed inside a query takes the
      # test's one sandbox connection with it, and the next mount cannot read
      # its session.
      render_async(view, 10_000)
      find(view, "read timeout")

      row = "#setting-result-pool_tuning-read_timeout_ms"
      assert has_element?(view, row)
      refute has_element?(view, row, "edited, not saved")
      view |> element(row) |> render_click()
      assert_patch(view)
    end
  end

  test "the navigation leaves a search for the page picked", %{conn: conn, tenant: tenant} do
    view = page(conn, tenant, "performance")
    find(view, "timeout")
    render_click(view, "switch_tab", %{"tab" => "privacy"})
    assert has_element?(view, "[data-setting=mask_headers]")
    refute has_element?(view, "#settings-results")
  end

  test "an id that is not a setting is refused", %{conn: conn, tenant: tenant} do
    view = page(conn, tenant, "settings")
    render_click(view, "open_setting", %{"id" => "nope"})
    assert has_element?(view, "[data-setting=retry_policy]")
  end

  describe "All, Not default, Unsaved" do
    test "are on the pages of fields only", %{conn: conn, tenant: tenant} do
      assert conn
             |> page(tenant, "display")
             |> has_element?("#settings-show-all[aria-pressed=true]")

      refute conn |> page(tenant, "clients") |> has_element?("#settings-show")
    end

    test "count, mark and keep every field in the form", %{conn: conn, tenant: tenant} do
      Tenant.update!(tenant, %{read_timeout_ms: 45_000}, authorize?: false)
      view = page(conn, tenant, "performance")

      row = "[data-setting=read_timeout_ms][data-not-default]"
      assert has_element?(view, row, "not default")
      refute has_element?(view, "[data-setting=http1_idle_timeout_ms][data-not-default]")
      assert has_element?(view, "#settings-show-not_default", "Not default (1)")

      view |> element("#settings-show-not_default") |> render_click()
      assert has_element?(view, "#tenant-settings-form[data-show=not_default]")
      assert has_element?(view, "[data-setting=http1_idle_timeout_ms]")
      refute has_element?(view, "#settings-show-empty")

      change(view, %{"http1_idle_timeout_ms" => "20000"})
      assert has_element?(view, "#settings-show-unsaved", "Unsaved (1)")
      assert has_element?(view, "[data-setting=http1_idle_timeout_ms]", "edited")

      # Another page starts with all of them.
      view |> element("#tenant-settings-discard") |> render_click()
      render_click(view, "switch_tab", %{"tab" => "display"})
      assert has_element?(view, "#settings-show-all[aria-pressed=true]")
    end

    test "the marks and the count follow a save", %{conn: conn, tenant: tenant} do
      view = page(conn, tenant, "performance")
      row = "[data-setting=read_timeout_ms][data-not-default]"

      for {value, count} <- [{"45000", 1}, {"", 0}] do
        change(view, %{"read_timeout_ms" => value})
        view |> form("#tenant-settings-form") |> render_submit()

        assert has_element?(view, "#settings-show-not_default", "Not default (#{count})")
        assert has_element?(view, row, "not default") == (count == 1)
      end
    end

    test "say when there is nothing to show", %{conn: conn, tenant: tenant} do
      view = page(conn, tenant, "performance")

      view |> element("#settings-show-not_default") |> render_click()
      assert has_element?(view, "#settings-show-empty", "at its default")

      view |> element("#settings-show-unsaved") |> render_click()
      assert has_element?(view, "#settings-show-empty", "unsaved")

      view |> element("#settings-show-empty button") |> render_click()
      refute has_element?(view, "#settings-show-empty")
    end
  end
end
