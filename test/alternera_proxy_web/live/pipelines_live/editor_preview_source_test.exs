defmodule AlterneraProxyWeb.PipelinesLive.EditorPreviewSourceTest do
  @moduledoc """
  What the pipeline editor's preview runs against: the pipeline's linked
  exchange or its last match (the newest recorded execution in the last
  hour), chosen in the "Preview against" selector and kept in the URL
  (`preview=source|last`). The last match is read when the editor opens and
  kept until Refresh, and the preview starts from the request as the client
  sent it, so a last match this very pipeline changed is not changed twice.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Repo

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

  defp exchange(tenant, path, attrs \\ %{}) do
    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://source.example.test#{path}",
          status_code: 200,
          client_ip: "127.0.0.1",
          request_headers: %{"accept" => "*/*"},
          response_headers: %{"content-type" => "text/plain"},
          requested_at: DateTime.utc_now()
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp pipeline(tenant, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Source #{System.unique_integer([:positive])}",
          host_pattern: "source.example.test",
          priority: 100,
          enabled: true,
          on_receive: [
            %{
              "plugin" => "rewrite",
              "settings" => %{
                "rewrites" => [%{"type" => "headers", "add" => %{"X-Env" => "staging"}}]
              }
            }
          ]
        },
        attrs
      )
      |> PipelineFactory.to_flow(),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  # An execution of `pipeline` on `exchange` recorded `seconds_ago`: its
  # UUIDv7 id carries the time, so it is written directly.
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

  defp edit(conn, pipeline, query \\ "") do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit#{query}")
    view
  end

  defp previewed?(view, path),
    do: has_element?(view, "#pipeline-preview-exchange", "https://source.example.test#{path}")

  defp selected?(view, kind),
    do: has_element?(view, "#pipeline-preview-option-#{kind}[aria-pressed='true']")

  describe "the options" do
    test "with both, both are offered and the linked exchange is the default",
         %{conn: conn, tenant: tenant} do
      linked = exchange(tenant, "/linked")
      matched = exchange(tenant, "/matched")
      pipeline = pipeline(tenant, %{source_exchange_id: linked.id})
      execution(tenant, pipeline, matched, 120)

      view = edit(conn, pipeline)

      assert has_element?(view, "#pipeline-preview-option-source", "Connected exchange ·")
      assert has_element?(view, "#pipeline-preview-option-last", "Last match")
      assert selected?(view, "source")
      refute selected?(view, "last")
      assert previewed?(view, "/linked")
    end

    test "the match says how long matching took", %{conn: conn, tenant: tenant} do
      linked = exchange(tenant, "/linked")
      view = edit(conn, pipeline(tenant, %{source_exchange_id: linked.id}))

      assert has_element?(view, "#pipeline-preview-match-badge", "matched")
      assert has_element?(view, "#pipeline-preview-match-time", "µs")
    end

    test "with no linked exchange, the linked option is listed disabled and the last match is the default",
         %{conn: conn, tenant: tenant} do
      matched = exchange(tenant, "/matched")
      pipeline = pipeline(tenant)
      execution(tenant, pipeline, matched, 30)

      view = edit(conn, pipeline)

      assert has_element?(
               view,
               "#pipeline-preview-option-source[disabled][aria-pressed='false']",
               "Connected exchange · none"
             )

      assert has_element?(
               view,
               "#pipeline-preview-option-source[title='No exchange connected: connect one in the Connected Exchange box, or from Executions']"
             )

      assert selected?(view, "last")
      assert previewed?(view, "/matched")
    end

    test "with a linked exchange and no match in the day, only the linked exchange is offered",
         %{conn: conn, tenant: tenant} do
      linked = exchange(tenant, "/linked")
      matched = exchange(tenant, "/matched")
      pipeline = pipeline(tenant, %{source_exchange_id: linked.id})
      execution(tenant, pipeline, matched, 25 * 3600)

      view = edit(conn, pipeline)

      assert selected?(view, "source")
      refute has_element?(view, "#pipeline-preview-option-last")
      assert previewed?(view, "/linked")
    end

    test "with neither, the Preview column says why it is empty", %{conn: conn, tenant: tenant} do
      view = edit(conn, pipeline(tenant))

      refute has_element?(view, "#pipeline-preview")
      refute has_element?(view, "#pipeline-preview-selector")

      assert has_element?(
               view,
               "#pipeline-editor-preview-column #pipeline-preview-empty",
               "a match from the last day is used automatically"
             )

      assert has_element?(view, "#pipeline-editor-collapse-preview")
    end
  end

  describe "choosing" do
    setup %{tenant: tenant} do
      linked = exchange(tenant, "/linked")
      matched = exchange(tenant, "/matched")
      pipeline = pipeline(tenant, %{source_exchange_id: linked.id})
      execution(tenant, pipeline, matched, 60)
      {:ok, pipeline: pipeline}
    end

    test "switching re-runs the preview against the other exchange and writes the URL",
         %{conn: conn, pipeline: pipeline} do
      view = edit(conn, pipeline)
      assert previewed?(view, "/linked")

      view |> element("#pipeline-preview-option-last") |> render_click()
      path = assert_patch(view)
      assert URI.decode_query(URI.parse(path).query)["preview"] == "last"
      assert selected?(view, "last")
      assert previewed?(view, "/matched")

      view |> element("#pipeline-preview-option-source") |> render_click()
      path = assert_patch(view)
      assert URI.decode_query(URI.parse(path).query)["preview"] == "source"
      assert previewed?(view, "/linked")
    end

    test "switching keeps the unsaved edits", %{conn: conn, pipeline: pipeline} do
      view = edit(conn, pipeline)

      view
      |> element("#pipeline-editor-form")
      |> render_change(%{"pipeline" => %{"name" => "Edited but not saved"}})

      view |> element("#pipeline-preview-option-last") |> render_click()
      assert_patch(view)

      assert has_element?(view, "#pipeline_name[value='Edited but not saved']")
    end

    test "the URL's choice is kept on a reload", %{conn: conn, pipeline: pipeline} do
      view = edit(conn, pipeline, "?preview=last")

      assert selected?(view, "last")
      assert previewed?(view, "/matched")
    end

    test "preview=source without a link falls back to the last match",
         %{conn: conn, tenant: tenant} do
      matched = exchange(tenant, "/matched")
      pipeline = pipeline(tenant)
      execution(tenant, pipeline, matched, 30)

      view = edit(conn, pipeline, "?preview=source")

      assert has_element?(view, "#pipeline-preview-option-source[disabled]")
      refute selected?(view, "source")
      assert selected?(view, "last")
      assert previewed?(view, "/matched")
    end

    test "an invalid choice in the URL falls back to the default",
         %{conn: conn, pipeline: pipeline} do
      view = edit(conn, pipeline, "?preview=bogus")

      assert selected?(view, "source")
      assert previewed?(view, "/linked")
    end

    test "closing the editor drops the choice from the list's URL",
         %{conn: conn, pipeline: pipeline} do
      view = edit(conn, pipeline, "?preview=last")

      render_click(view, "close_editor", %{})
      path = assert_patch(view)

      refute path =~ "preview="
    end
  end

  test "the last match is pinned until Refresh", %{conn: conn, tenant: tenant} do
    first = exchange(tenant, "/first")
    newer = exchange(tenant, "/newer")
    pipeline = pipeline(tenant)
    execution(tenant, pipeline, first, 300)

    view = edit(conn, pipeline)
    assert previewed?(view, "/first")
    assert has_element?(view, "#pipeline-preview-option-last", "5 min ago")

    execution(tenant, pipeline, newer, 0)

    # An edit re-runs the preview, against the same exchange.
    view
    |> element("#pipeline-editor-form")
    |> render_change(%{"pipeline" => %{"name" => "Still pinned"}})

    assert previewed?(view, "/first")
    assert has_element?(view, "#pipeline-preview-option-last", "5 min ago")

    view |> element("#pipeline-preview-run") |> render_click()

    assert previewed?(view, "/newer")
    assert has_element?(view, "#pipeline-preview-option-last", "just now")
  end

  test "the refresh beside Last match reads the last match again", %{conn: conn, tenant: tenant} do
    first = exchange(tenant, "/first")
    newer = exchange(tenant, "/newer")
    pipeline = pipeline(tenant)
    execution(tenant, pipeline, first, 300)

    view = edit(conn, pipeline)
    assert previewed?(view, "/first")

    assert has_element?(
             view,
             "#pipeline-preview-selector #pipeline-preview-last-refresh[title][aria-label]"
           )

    execution(tenant, pipeline, newer, 0)
    view |> element("#pipeline-preview-last-refresh") |> render_click()

    assert previewed?(view, "/newer")
    assert has_element?(view, "#pipeline-preview-option-last", "just now")
  end

  test "a last match this pipeline changed is previewed from the request as the client sent it",
       %{conn: conn, tenant: tenant} do
    # Recorded as forwarded: the pipeline's X-Env is in the head, the head
    # as the client sent it is kept apart.
    matched =
      exchange(tenant, "/changed", %{
        request_headers: %{"accept" => "*/*", "X-Env" => "staging"},
        original_request: %{
          "method" => "GET",
          "url" => "https://source.example.test/changed",
          "headers" => %{"accept" => "*/*"}
        }
      })

    pipeline = pipeline(tenant)
    execution(tenant, pipeline, matched, 10)

    view = edit(conn, pipeline)

    assert selected?(view, "last")
    assert previewed?(view, "/changed")

    # Before: without it; after: the step added it, once.
    assert has_element?(
             view,
             "#pipeline-preview-request-headers [data-header='X-Env'][data-status='added']"
           )

    refute has_element?(
             view,
             "#pipeline-preview-request-headers [data-status='same'][data-header='X-Env']"
           )
  end
end
