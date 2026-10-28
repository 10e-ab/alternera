defmodule AlterneraProxyWeb.SearchPipelineTimeSortTest do
  @moduledoc """
  The Pipelines column sorts by the pipelines' time, the number its badge
  shows (`pipeline_time_us`, a calculation over the exchange's metadata) the
  way every other column sorts: over what a finished scan holds, in memory,
  and with one whole-set query once the count shows a paused scan's set to
  be small enough. The fixture makes the oldest row the slowest, so a scan
  paused before it and the whole set put different rows first.
  """
  # async: false — overrides the global :search_initial_chunk_size app env
  # so the scan spans chunks; a concurrent search test would see it.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  @rows 32
  @marker "pipeline-time-sort.example.test"
  @header ~s([data-table-id="http-exchanges-stream"])

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-pipeline-time-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    # Oldest first, pipeline time falling with recency: the slowest row
    # (r-1) is the oldest and the newest (r-32) the fastest.
    for i <- 1..@rows do
      exchange(tenant, "https://#{@marker}/r-#{i}", (@rows + 1 - i) * 100)
      Process.sleep(2)
    end

    {:ok, user: user}
  end

  test "a finished scan sorts by pipeline time in memory, from the rows it holds", %{
    conn: conn,
    user: user
  } do
    {:ok, view, _html} =
      live(
        log_in_user(conn, user),
        "/search?url=#{@marker}&time_range=60&timeline_collapsed=true"
      )

    wait_until(view, & &1.scan_complete)
    assert has_element?(view, ~s(#{@header} [data-col-id="pipelines"][role="button"]))

    render_click(view, "sort", %{"field" => "pipeline_time_us", "direction" => "desc"})
    assert url_order(view) == Enum.map(1..20, &"r-#{&1}")
    refute assigns(view).whole_set_sort_active
  end

  test "a paused scan is sorted over the whole set once the count lands", %{
    conn: conn,
    user: user
  } do
    previous = Application.get_env(:alternera_proxy, :search_initial_chunk_size)
    Application.put_env(:alternera_proxy, :search_initial_chunk_size, 10)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :search_initial_chunk_size, previous),
        else: Application.delete_env(:alternera_proxy, :search_initial_chunk_size)
    end)

    {:ok, view, _html} =
      live(
        log_in_user(conn, user),
        "/search?url=#{@marker}&time_range=60&search_sort=pipeline_time_us&search_dir=desc"
      )

    # The scan pauses one row short of r-1, the slowest; the whole-set query
    # puts it first.
    wait_until(view, &(&1.whole_set_sort_active and not &1.search_loading))
    await_first(view, "r-1")
    refute assigns(view).scan_exhausted
    assert url_order(view) == Enum.map(1..20, &"r-#{&1}")
  end

  defp exchange(tenant, url, execution_us) do
    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: url,
      status_code: 200,
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now(),
      responded_at: DateTime.utc_now(),
      applied_pipeline_ids: [Ecto.UUID.generate()],
      pipeline_evaluation_mode: :compiled,
      pipeline_evaluation_time_us: 5,
      metadata: %{
        "pipeline_time" => %{"match" => 5, "request" => 0, "response" => execution_us}
      }
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp wait_until(view, pred, tries \\ 400) do
    assigns = assigns(view)

    cond do
      pred.(assigns) ->
        :ok

      tries == 0 ->
        flunk(
          "condition never held; last assigns: " <>
            inspect(
              Map.take(assigns, [
                :search_loading,
                :timeline_loading,
                :total_count,
                :whole_set_sort_active,
                :scan_exhausted,
                :scan_complete
              ])
            )
        )

      true ->
        Process.sleep(20)
        wait_until(view, pred, tries - 1)
    end
  end

  defp await_first(view, slug, tries \\ 400) do
    cond do
      List.first(url_order(view)) == slug ->
        :ok

      tries == 0 ->
        flunk("#{slug} never reached the top; rows: #{inspect(Enum.take(url_order(view), 3))}")

      true ->
        Process.sleep(20)
        await_first(view, slug, tries - 1)
    end
  end

  # Last path segment of each rendered row URL, in render order.
  defp url_order(view) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(~s|[data-col-id="url"] span[data-title-from-text]|)
    |> Enum.map(&Floki.text/1)
    |> Enum.map(&(&1 |> String.trim() |> String.split("/") |> List.last()))
  end
end
