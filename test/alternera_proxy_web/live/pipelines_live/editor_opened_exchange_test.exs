defmodule AlterneraProxyWeb.PipelinesLive.EditorOpenedExchangeTest do
  @moduledoc """
  The exchange the pipeline editor was opened from: every Edit Pipeline
  link on an execution or an exchange carries it (`exchange=<id>`,
  `PipelineExecutionComponents.pipeline_edit_path/4`). The editor offers it
  first in "Preview against" (`#pipeline-preview-option-opened`, kept in
  the URL as `preview=opened`) without touching the link or the draft, and
  under the Connected Exchange box as "Opened from exchange … Connect it"
  (`#pipeline-link-opened-exchange`), which links it as Update does. One
  the user cannot read is not offered, and the Preview column says so.
  """

  # async: false — editing sessions (the draft) run under the application's
  # supervisor and registry.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Repo
  alias AlterneraProxyWeb.Components.PipelineExecutionComponents

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "u#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp exchange(tenant, path) do
    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://opened.example.test#{path}",
      status_code: 200,
      client_ip: "127.0.0.1",
      request_headers: %{"accept" => "*/*"},
      response_headers: %{"content-type" => "text/plain"},
      requested_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp pipeline(tenant, attrs \\ %{}) do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: tenant.id,
            name: "Opened #{System.unique_integer([:positive])}",
            host_pattern: "opened.example.test",
            priority: 100,
            enabled: true
          },
          attrs
        ),
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    pipeline
  end

  defp execution(tenant, pipeline, exchange, seconds_ago) do
    at = DateTime.add(DateTime.utc_now(), -seconds_ago, :second)

    Repo.insert_all("pipeline_executions", [
      %{
        id: Ecto.UUID.dump!(UUIDv7.from_datetime(at)),
        tenant_id: Ecto.UUID.dump!(tenant.id),
        pipeline_id: Ecto.UUID.dump!(pipeline.id),
        exchange_id: Ecto.UUID.dump!(exchange.id),
        request_id: "req-#{System.unique_integer([:positive])}",
        method: "GET",
        original_url: exchange.url,
        transformed_url: exchange.url,
        conditions_matched: true,
        summary: %{},
        execution_time_us: 100,
        success: true,
        inserted_at: DateTime.to_naive(at)
      }
    ])
  end

  defp edit(conn, pipeline, query) do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit#{query}")
    view
  end

  defp settle(tenant, pipeline) do
    case Sessions.lookup(Sessions.key(tenant.id, :pipeline, pipeline.id)) do
      nil -> :ok
      pid -> _ = :sys.get_state(pid)
    end

    :ok
  end

  defp previewed?(view, path),
    do: has_element?(view, "#pipeline-preview-exchange", "https://opened.example.test#{path}")

  defp selected?(view, kind),
    do: has_element?(view, "#pipeline-preview-option-#{kind}[aria-pressed='true']")

  test "the Edit Pipeline path carries the exchange it was clicked from" do
    exchange_id = Ecto.UUID.generate()
    path = PipelineExecutionComponents.pipeline_edit_path("p1", "t1", "/monitor", exchange_id)
    query = URI.decode_query(URI.parse(path).query)

    assert query["exchange"] == exchange_id
    assert query["tenant_id"] == "t1"
    assert query["return_to"] == "/monitor"

    refute PipelineExecutionComponents.pipeline_edit_path("p1", "t1", "/monitor") =~ "exchange="
  end

  test "the opened exchange is offered after the connected one, chosen, and previewed; the link and the draft stay",
       %{conn: conn, tenant: tenant} do
    linked = exchange(tenant, "/linked")
    opened = exchange(tenant, "/opened")
    matched = exchange(tenant, "/matched")
    pipeline = pipeline(tenant, %{source_exchange_id: linked.id})
    execution(tenant, pipeline, matched, 60)

    view = edit(conn, pipeline, "?exchange=#{opened.id}")

    assert has_element?(view, "#pipeline-preview-option-opened", "Linked exchange ·")
    assert has_element?(view, "#pipeline-preview-option-source")
    assert has_element?(view, "#pipeline-preview-option-last")

    # The connected exchange comes first; the opened one is still chosen.
    assert has_element?(
             view,
             "#pipeline-preview-selector button:first-child#pipeline-preview-option-source"
           )

    assert selected?(view, "opened")
    assert previewed?(view, "/opened")

    assert has_element?(view, "#pipeline-linked-exchange-id", linked.id)
    assert has_element?(view, "#pipeline-opened-exchange", String.slice(opened.id, -8, 8))
    assert has_element?(view, "#pipeline-link-opened-exchange")
    refute has_element?(view, "#pipeline-preview-opened-unavailable")

    settle(tenant, pipeline)
    refute has_element?(view, "#editing-draft-changes")

    # Switching away and back keeps the opened exchange in the URL.
    view |> element("#pipeline-preview-option-last") |> render_click()
    query = URI.decode_query(URI.parse(assert_patch(view)).query)
    assert query["preview"] == "last"
    assert query["exchange"] == opened.id
    assert previewed?(view, "/matched")

    view |> element("#pipeline-preview-option-opened") |> render_click()
    query = URI.decode_query(URI.parse(assert_patch(view)).query)
    assert query["preview"] == "opened"
    assert query["exchange"] == opened.id
    assert previewed?(view, "/opened")

    settle(tenant, pipeline)
    assert has_element?(view, "#pipeline-linked-exchange-id", linked.id)
    refute has_element?(view, "#editing-draft-changes")
  end

  test "Connect it links the opened exchange as a draft change and hides the line",
       %{conn: conn, tenant: tenant} do
    linked = exchange(tenant, "/linked")
    opened = exchange(tenant, "/opened")
    pipeline = pipeline(tenant, %{source_exchange_id: linked.id})

    view = edit(conn, pipeline, "?exchange=#{opened.id}")

    view |> element("#pipeline-link-opened-exchange") |> render_click()

    assert has_element?(view, "#pipeline-linked-exchange-id", opened.id)
    refute has_element?(view, "#pipeline-opened-exchange")
    # The opened exchange is the linked one now: no duplicate option.
    refute has_element?(view, "#pipeline-preview-option-opened")
    assert selected?(view, "source")
    assert previewed?(view, "/opened")

    settle(tenant, pipeline)
    assert has_element?(view, "#editing-draft-changes")

    # Not written until Save.
    assert Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id).source_exchange_id ==
             linked.id
  end

  test "an opened exchange that is the linked one is not offered twice",
       %{conn: conn, tenant: tenant} do
    linked = exchange(tenant, "/linked")
    pipeline = pipeline(tenant, %{source_exchange_id: linked.id})

    view = edit(conn, pipeline, "?exchange=#{linked.id}")

    refute has_element?(view, "#pipeline-preview-option-opened")
    refute has_element?(view, "#pipeline-opened-exchange")
    assert selected?(view, "source")
    assert previewed?(view, "/linked")
  end

  test "an exchange that is not recorded for the tenant is not offered, and the Preview says so",
       %{conn: conn, tenant: tenant} do
    linked = exchange(tenant, "/linked")
    pipeline = pipeline(tenant, %{source_exchange_id: linked.id})

    view = edit(conn, pipeline, "?exchange=#{Ecto.UUID.generate()}")

    refute has_element?(view, "#pipeline-preview-option-opened")
    refute has_element?(view, "#pipeline-opened-exchange")
    assert has_element?(view, "#pipeline-preview-opened-unavailable")
    assert selected?(view, "source")
    assert previewed?(view, "/linked")
  end

  test "an exchange of another tenant is not offered", %{conn: conn, tenant: tenant} do
    other = create_tenant(%{name: "Other #{System.unique_integer([:positive])}"})
    foreign = exchange(other, "/foreign")
    pipeline = pipeline(tenant)

    view = edit(conn, pipeline, "?exchange=#{foreign.id}")

    refute has_element?(view, "#pipeline-preview-option-opened")
    assert has_element?(view, "#pipeline-preview-opened-unavailable")
    assert has_element?(view, "#pipeline-preview-empty")
  end

  test "a value that is not an exchange id is ignored", %{conn: conn, tenant: tenant} do
    linked = exchange(tenant, "/linked")
    pipeline = pipeline(tenant, %{source_exchange_id: linked.id})

    view = edit(conn, pipeline, "?exchange=not-an-id")

    refute has_element?(view, "#pipeline-preview-option-opened")
    refute has_element?(view, "#pipeline-preview-opened-unavailable")
    assert selected?(view, "source")
  end

  test "preview=last with an opened exchange still selects the last match",
       %{conn: conn, tenant: tenant} do
    opened = exchange(tenant, "/opened")
    matched = exchange(tenant, "/matched")
    pipeline = pipeline(tenant)
    execution(tenant, pipeline, matched, 60)

    view = edit(conn, pipeline, "?exchange=#{opened.id}&preview=last")

    assert has_element?(view, "#pipeline-preview-option-opened")
    assert selected?(view, "last")
    assert previewed?(view, "/matched")
  end

  test "with no link, the connected option is listed disabled before this exchange and the last match",
       %{conn: conn, tenant: tenant} do
    opened = exchange(tenant, "/opened")
    matched = exchange(tenant, "/matched")
    pipeline = pipeline(tenant)
    execution(tenant, pipeline, matched, 60)

    view = edit(conn, pipeline, "?exchange=#{opened.id}")

    assert has_element?(
             view,
             "#pipeline-preview-option-source[disabled] + #pipeline-preview-option-opened + #pipeline-preview-option-last"
           )

    assert has_element?(view, "#pipeline-preview-option-source", "Connected exchange · none")
    assert selected?(view, "opened")
    refute selected?(view, "source")
  end

  describe "refreshing the last match from the header" do
    test "updates the header, the selector and Connect last match",
         %{conn: conn, tenant: tenant} do
      linked = exchange(tenant, "/linked")
      older = exchange(tenant, "/older")
      newer = exchange(tenant, "/newer")
      pipeline = pipeline(tenant, %{source_exchange_id: linked.id})
      execution(tenant, pipeline, older, 32 * 60)

      view = edit(conn, pipeline, "")
      header = "#pipeline-editor-activity-#{pipeline.id}"

      assert has_element?(view, "#{header}-last-match-at", "Last matched 32 min ago")
      assert has_element?(view, "#pipeline-preview-option-last", "Last match")

      assert has_element?(
               view,
               "#{header}-last-match #pipeline-last-match-refresh[title][aria-label]"
             )

      execution(tenant, pipeline, newer, 8 * 60)

      # Kept while editing until refreshed.
      assert has_element?(view, "#pipeline-preview-option-last", "Last match")

      view |> element("#pipeline-last-match-refresh") |> render_click()

      assert has_element?(view, "#{header}-last-match-at", "Last matched 8 min ago")

      assert has_element?(
               view,
               "#{header}-last-match-link[href='/search?exchange_id=#{newer.id}']"
             )

      assert has_element?(view, "#pipeline-preview-option-last[data-exchange-id='#{newer.id}']")
      assert has_element?(view, "#pipeline-preview-option-last", "Last match")

      # The linked preview stays where it was.
      assert selected?(view, "source")
      assert previewed?(view, "/linked")

      view |> element("#pipeline-linked-exchange-last-match") |> render_click()
      assert has_element?(view, "#pipeline-linked-exchange-id", newer.id)
    end

    test "is shown with no match in the last day, and finds a new one",
         %{conn: conn, tenant: tenant} do
      matched = exchange(tenant, "/matched")
      pipeline = pipeline(tenant)
      header = "#pipeline-editor-activity-#{pipeline.id}"

      view = edit(conn, pipeline, "")
      assert has_element?(view, "#{header}-last-match-none")
      assert has_element?(view, "#pipeline-last-match-refresh")
      assert has_element?(view, "#pipeline-linked-exchange-last-match[disabled]")

      execution(tenant, pipeline, matched, 10)
      view |> element("#pipeline-last-match-refresh") |> render_click()

      assert has_element?(view, "#{header}-last-match-at", "Last matched")
      refute has_element?(view, "#pipeline-linked-exchange-last-match[disabled]")
      assert selected?(view, "last")
      assert previewed?(view, "/matched")
    end

    test "re-runs a preview on the last match against the new match",
         %{conn: conn, tenant: tenant} do
      older = exchange(tenant, "/older")
      newer = exchange(tenant, "/newer")
      pipeline = pipeline(tenant)
      execution(tenant, pipeline, older, 600)

      view = edit(conn, pipeline, "?preview=last")
      assert previewed?(view, "/older")

      execution(tenant, pipeline, newer, 5)
      view |> element("#pipeline-last-match-refresh") |> render_click()

      assert selected?(view, "last")
      assert previewed?(view, "/newer")
    end

    test "leaves a preview on this exchange where it is", %{conn: conn, tenant: tenant} do
      opened = exchange(tenant, "/opened")
      older = exchange(tenant, "/older")
      newer = exchange(tenant, "/newer")
      pipeline = pipeline(tenant)
      execution(tenant, pipeline, older, 600)

      view = edit(conn, pipeline, "?exchange=#{opened.id}")
      assert previewed?(view, "/opened")

      execution(tenant, pipeline, newer, 5)
      view |> element("#pipeline-last-match-refresh") |> render_click()

      assert selected?(view, "opened")
      assert previewed?(view, "/opened")
      assert has_element?(view, "#pipeline-preview-option-last[data-exchange-id='#{newer.id}']")
    end

    test "is not shown for a new pipeline", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/pipelines/new")
      refute has_element?(view, "#pipeline-last-match-refresh")
    end
  end

  test "closing the editor drops the exchange from the list's URL",
       %{conn: conn, tenant: tenant} do
    opened = exchange(tenant, "/opened")
    pipeline = pipeline(tenant)

    view = edit(conn, pipeline, "?exchange=#{opened.id}&preview=opened")

    render_click(view, "close_editor", %{})
    path = assert_patch(view)

    refute path =~ "exchange="
    refute path =~ "preview="
  end
end
