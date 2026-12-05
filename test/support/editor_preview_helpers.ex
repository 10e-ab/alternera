defmodule AlterneraWeb.EditorPreviewHelpers do
  @moduledoc """
  The setup and helpers of the pipeline editor's preview panel tests
  (`AlterneraWeb.PipelinesLive.EditorPreviewTest` and
  `AlterneraWeb.PipelinesLive.EditorPreviewResultsTest`). The tests live in
  two files so that ExUnit runs them side by side: each test mounts the
  editor and runs the preview, and one module's tests run one after
  another.
  """

  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.HttpExchange

  @endpoint AlterneraWeb.Endpoint

  def setup_editor_preview(_ctx) do
    for module <- [AlterneraWeb.PipelinesLive.PreviewPanel, Alternera.Pipelines.Preview] do
      Alternera.LogLevelHelpers.raise_module_level(module, :info)
    end

    tenant =
      create_tenant(%{
        name: "T#{System.unique_integer([:positive])}",
        body_transformations_enabled: false
      })

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "POST",
        url: "https://preview.example.test/orders/7",
        status_code: 201,
        request_headers: %{
          "content-type" => "application/json",
          "authorization" => "Bearer very-secret-token"
        },
        response_headers: %{"content-type" => "application/json", "server" => "nginx"},
        request_text_body: ~s({"qty":1}),
        request_content_type: "application/json",
        response_text_body: ~s({"ok":true}),
        response_content_type: "application/json",
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, tenant: tenant, exchange: exchange}
  end

  def sign_in(conn, tenant, role), do: log_in_user(conn, MaskingFixtures.member(tenant, role))

  def new_path(exchange_id),
    do:
      "/pipelines/new/flow?pipeline_layout=parallel&" <>
        URI.encode_query(from_exchange: exchange_id)

  def insert_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Preview #{System.unique_integer([:positive])}",
          host_pattern: "preview.example.test",
          priority: 100,
          enabled: true,
          conditions: [
            %{"type" => "method", "value" => "POST"},
            %{"type" => "path", "pattern" => "/orders/7", "operator" => "equals"}
          ],
          steps: [
            %{
              "plugin" => "rewrite",
              "settings" => %{
                "direction" => "request",
                "rewrites" => [%{"type" => "headers", "add" => %{"X-Env" => "staging"}}]
              }
            }
          ]
        },
        attrs
      )
      |> Alternera.PipelineFactory.with_steps(),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  def run_preview(view), do: view |> element("#pipeline-preview-run") |> render_click()

  # A step editor's text field as the browser reports it while it is typed:
  # its own change event, `_target` naming it, no blur.
  def type_into(view, name, value) do
    view
    |> element("##{name}")
    |> render_change(%{"_target" => [name], name => value})
  end

  # Opens the editor on the exchange's seed and adds the request step of
  # `plugin` (Rewrite unless named) the tests work in as step 0 (the seed
  # itself has no steps).
  def open_with_request_step(conn, exchange_id, plugin \\ "rewrite") do
    {:ok, view, html} = live(conn, new_path(exchange_id))
    add_step(view, plugin)
    {:ok, view, html}
  end

  # Adds a step of `plugin` from a section's picker: Before's (request
  # side), or for `side` "response" After's.
  def add_step(view, plugin, _index \\ nil, side \\ "request") do
    list = if side == "response", do: "after", else: "before"

    view
    |> element("#pipeline-add-step-#{list}")
    |> render_change(%{"_target" => ["add_step", list], "add_step" => %{list => plugin}})

    view
  end

  # The card of the step at `index` of its side's section.
  def card(index, "request"), do: "pipeline-step-before-#{index}"
  def card(index, "response"), do: "pipeline-step-after-#{index}"

  def add_transformation(view, index, side, type) do
    name = "#{card(index, side)}-add-#{side}"
    view |> element("##{name}") |> render_change(%{name => type})
  end
end
