defmodule AlterneraProxyWeb.TenantShow.StatCardsTest do
  @moduledoc """
  The requests count in the header used to sit at 0 until the Storage tab had loaded
  its partition estimates; now the count is there on mount, from the same
  pg_class estimate the Storage tab shows.
  """

  # async: false — creating the tenant's partitions is DDL on the shared
  # http_exchanges parent, which must not race other tests' inserts.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Partition.{Manager, Naming}

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    # Test tenants get no partitions of their own; without them every
    # exchange lands in the default partition, which the card does not count.
    :ok = Manager.create_tenant_partition(tenant.id)
    {year, week} = :calendar.iso_week_number(Date.to_erl(Date.utc_today()))
    :ok = Manager.create_week_partition(tenant.id, year, week)

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_exchange(tenant) do
    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/api/test",
      status_code: 200,
      request_headers: %{"host" => "api.example.com"},
      response_text_body: ~s({"ok": true}),
      response_content_type: "application/json",
      response_time_us: 1000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # The sandbox never commits, so Postgres's live count stays 0 and the figure
  # falls back on pg_class.reltuples, which an ANALYZE here fills.
  defp analyze_exchange_partitions(tenant) do
    pattern =
      "#{Naming.table_prefix(:http_exchanges)}_tenant_#{Naming.short_tenant_id(tenant.id)}%"

    %{rows: rows} =
      AlterneraProxy.Repo.query!(
        "SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace " <>
          "WHERE c.relname LIKE $1 AND c.relkind = 'r' AND n.nspname = 'public'",
        [pattern]
      )

    Enum.each(rows, fn [relname] -> AlterneraProxy.Repo.query!("ANALYZE #{relname}") end)
  end

  test "the Requests card counts exchanges without visiting the Storage tab", %{
    conn: conn,
    tenant: tenant
  } do
    for _ <- 1..3, do: create_exchange(tenant)
    analyze_exchange_partitions(tenant)

    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    # The stats arrive by message from a Task, which render_async does not
    # track, so poll the card.
    assert render_until(view, "#stat-card-requests", ~r/>\s*3 requests\s*</) =~
             ~r/>\s*3 requests\s*</
  end

  defp render_until(view, selector, needle, attempts \\ 40) do
    html = view |> element(selector) |> render()

    cond do
      html =~ needle ->
        html

      attempts == 0 ->
        html

      true ->
        Process.sleep(50)
        render_until(view, selector, needle, attempts - 1)
    end
  end
end
