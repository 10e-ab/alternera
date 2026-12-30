defmodule AlterneraWeb.MaskedQueryOraclesTest do
  @moduledoc """
  A query value the screen shows masked must not be found by filtering or
  sorting on it: the URL filters of Pipelines → Executions and the URL sort
  of Search read the URL without its query string.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.PipelineFactory
  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Proxy.HttpExchange

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, role: :log_viewer})
    %{conn: log_in_user(conn, user), tenant: tenant}
  end

  describe "Pipelines → Executions" do
    setup ctx do
      pipeline = insert_pipeline(%{tenant_id: ctx.tenant.id, host_pattern: "h.example.test"})

      execution =
        PipelineExecution
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          pipeline_id: pipeline.id,
          method: "GET",
          original_url: "https://h.example.test/cb?token=abc123",
          conditions_matched: true,
          execution_time_us: 1200,
          success: true
        })
        |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)

      %{execution: execution}
    end

    for {param, hit} <- [{"pipelines_path", "/cb"}, {"pipelines_host", "h.example.test"}] do
      test "#{param} does not match the query string", ctx do
        base = "/pipelines?pipelines_tab=executions&time_range=60&#{unquote(param)}="
        row = "[data-row-id='#{ctx.execution.id}']"

        {:ok, view, _html} = live(ctx.conn, base <> URI.encode_www_form(unquote(hit)))
        render_async(view)
        assert has_element?(view, row)

        {:ok, view, _html} = live(ctx.conn, base <> URI.encode_www_form("token=abc"))
        render_async(view)
        refute has_element?(view, row)
      end
    end
  end

  describe "Search" do
    @marker "url-sort.example.test"

    setup ctx do
      # Oldest first, the query strings in another order than the age.
      ids =
        for token <- ["m", "z", "a"] do
          exchange =
            HttpExchange
            |> Ash.Changeset.for_create(:create, %{
              tenant_id: ctx.tenant.id,
              method: "GET",
              url: "https://#{@marker}/cb?token=#{token}",
              forwarded_url: "https://#{@marker}/up?token=#{token}",
              status_code: 200,
              response_time_us: 1_000,
              requested_at: DateTime.utc_now()
            })
            |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

          Process.sleep(2)
          exchange.id
        end

      %{newest_first: Enum.reverse(ids)}
    end

    # A sort in the URL orders the query, one clicked after the scan the rows
    # in memory: both leave equal paths newest first, whichever way they sort.
    for field <- ~w(url forwarded_url), dir <- ~w(asc desc) do
      test "sorting by #{field} #{dir} does not order the query strings", ctx do
        base = "/search?url=#{@marker}&time_range=60&timeline_collapsed=true"
        sort = "&search_sort=#{unquote(field)}&search_dir=#{unquote(dir)}"

        {:ok, view, _html} = live(ctx.conn, base <> sort)
        assert shown_ids(view, 3) == ctx.newest_first

        {:ok, view, _html} = live(ctx.conn, base)
        assert shown_ids(view, 3) == ctx.newest_first
        render_click(view, "sort", %{"field" => unquote(field), "direction" => unquote(dir)})
        assert shown_ids(view, 3) == ctx.newest_first
      end
    end
  end

  defp shown_ids(view, count, tries \\ 400) do
    ids =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#http-exchanges-stream [data-row-id]")
      |> LazyHTML.attribute("data-row-id")

    cond do
      length(ids) == count -> ids
      tries == 0 -> flunk("the rows never showed: #{inspect(ids)}")
      true -> Process.sleep(20) && shown_ids(view, count, tries - 1)
    end
  end
end
