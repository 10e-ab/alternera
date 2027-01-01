defmodule AlterneraWeb.PageMountQueryCountTest do
  @moduledoc """
  What every authenticated LiveView mount costs in auth and role reads,
  pinned per render on the three busiest pages.

  * **Tokens**: the dead render's token is checked once, by the `:browser`
    pipeline's `Plugs.LoadSessionUser`. AshAuthentication's live-session hook
    used to check it a second time in the same request;
    `AlterneraWeb.LiveSessionAuth` runs that check on the connected
    mount only, where it is the only one.
  * **Memberships**: one read per render, the one `LiveUserAuth` resolves the
    tenant from. The page's role checks (`MaskingAccess`, `TestWriteAccess`,
    `PipelineWriteAccess`, `TenantRole`) answer from it through
    `:mount_memberships` instead of reading the row once each — five reads
    per render on the monitor before. The monitor's connected second is
    `MaskingReveal.refresh/2` as the HTTP tab starts reading its first page, a
    deliberate re-check that every list load makes; its dead render reads no
    page and makes no re-check. The tenant page's connected second is its
    member list (`fetch_tenant_users/2`), page data.
  * **Saved searches** are only shown in the Load dialog, so the search
    page's dead render does not read them.

  The counter listens to the global Ecto query telemetry event and counts
  only the queries of this test's own processes: the test process (the
  dead render runs in it) and those that name it in `$callers` (the
  LiveView and what it starts), so it runs async.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  @repo_query [:alternera, :repo, :query]
  @counted ~w(tokens users user_tenant_memberships saved_searches)

  # {path, membership reads on the dead render, on the connected mount}.
  # `:tenant` stands for the signed-in user's tenant id.
  @pages [
    {"/search", 1, 1},
    {"/tests", 1, 1},
    {"/monitor", 1, 2},
    {"/settings", 1, 1},
    {"/import", 1, 1},
    {"/pipelines", 1, 1},
    {"/tenants/:tenant", 1, 2}
  ]

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "mount-queries-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id,
        timezone: "UTC"
      })

    # Signed in first, so the counter sees only the page's own queries.
    conn = log_in_user(conn, user)

    handler_id = attach_counter()
    on_exit(fn -> :telemetry.detach(handler_id) end)

    {:ok, conn: conn, tenant: tenant}
  end

  for {path, dead_memberships, connected_memberships} <- @pages do
    test "#{path} reads the token once per render and the memberships once per check",
         %{conn: conn, tenant: tenant} do
      conn = get(conn, String.replace(unquote(path), ":tenant", tenant.id))
      assert html_response(conn, 200)

      dead = drain()

      assert dead["tokens"] == 2,
             "the dead render's token is checked by `Plugs.LoadSessionUser` alone " <>
               "(two queries); got #{dead["tokens"]}"

      assert dead["users"] == 1
      assert dead["user_tenant_memberships"] == unquote(dead_memberships)

      {:ok, view, _html} = live(conn)

      # What the mount sends itself (the tenant page's member list) and
      # starts is done before the count, however busy the machine is.
      render_async(view, 5_000)

      connected = drain()

      assert connected["tokens"] == 2

      # The tenant page's member list reads users of its own.
      unless unquote(path) == "/tenants/:tenant", do: assert(connected["users"] == 1)
      assert connected["user_tenant_memberships"] == unquote(connected_memberships)

      if unquote(path) == "/search" do
        assert dead["saved_searches"] == 0
        assert connected["saved_searches"] == 1
      end
    end
  end

  defp attach_counter do
    test_pid = self()
    handler_id = "mount-query-counter-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      @repo_query,
      fn _event, _measurements, metadata, _config ->
        if metadata[:source] in @counted and own_process?(test_pid),
          do: send(test_pid, {:mount_query, metadata.source})
      end,
      nil
    )

    handler_id
  end

  # The handler runs in the process that made the query: this test's own,
  # or one started on its behalf, which names it in `$callers`.
  defp own_process?(test_pid),
    do: self() == test_pid or test_pid in Process.get(:"$callers", [])

  defp drain(counts \\ Map.new(@counted, &{&1, 0})) do
    receive do
      {:mount_query, source} -> drain(Map.update!(counts, source, &(&1 + 1)))
    after
      100 -> counts
    end
  end
end
