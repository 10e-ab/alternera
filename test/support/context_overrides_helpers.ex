defmodule AlterneraWeb.ContextOverridesHelpers do
  @moduledoc """
  The setup and helpers of the Context page's overrides tests
  (`AlterneraWeb.TenantShow.ContextOverridesSectionTest` and
  `AlterneraWeb.TenantShow.ContextOverridesPartsTest`). The tests live in
  two files so that ExUnit runs them side by side: each test mounts the
  tenant page and builds the context report, and one module's tests run
  one after another.
  """

  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Assistant.ContextOverrides
  alias Alternera.Licensing

  @endpoint AlterneraWeb.Endpoint

  def features(overrides),
    do:
      Licensing.put_test_override(
        :features,
        Map.merge(Map.new(Licensing.configured_features()), overrides)
      )

  def setup_context_overrides(%{conn: conn}) do
    features(%{multi_user: true, multi_tenant: true, assistant: true})
    tenant = create_tenant()
    # Setting the current tenant makes the user its tenant admin.
    owner = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, owner), owner: owner, tenant: tenant}
  end

  # The page on its default tab, then patched to Context: the section is
  # built (`ContextReport.build/3`, about 100 ms) and drawn once, in the
  # connected view, where a mount at the Context URL builds it for the
  # disconnected render too. `open_by_url/2` is that mount, kept for one test.
  def open(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}")
    render_patch(view, "/tenants/#{tenant.id}?tenants_tab=assistant_context")
    view
  end

  def open_by_url(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=assistant_context")
    view
  end

  # The row as stored: the test's settings cache is its own instance, which
  # the view's writes do not drop, so the table is read.
  def stored(tenant, part) do
    {:ok, rows} = ContextOverrides.list(tenant.id)
    Enum.find(rows, &(&1.part == part))
  end
end
