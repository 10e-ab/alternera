defmodule AlterneraWeb.Components.ApiDocsTryReleaseTest do
  @moduledoc """
  Where Try it out in the API docs runs (`Components.ApiDocsTry`,
  `Components.ApiDocsPanel`): in the environment the reader picks, as a
  Replay sent from a pipeline does, starting on the first that follows
  saves, and the panel says what it runs.
  """

  # async: false — release control is read from SettingsCache by the LiveView
  # process, which only the shared cache reaches.
  use AlterneraWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  alias Alternera.Licensing
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Releases
  alias Alternera.Testing.Environment
  alias AlterneraWeb.Components.ApiDocsTry
  alias AlterneraWeb.PipelinesLive.ApiDocsLive

  @params %{"method" => "GET", "url" => "https://shop.example.com/orders", "headers" => %{}}
  @hosts ["shop.example.com"]

  setup %{conn: conn} do
    raise_module_level(ApiDocsLive, :error)

    Licensing.put_test_override(
      :features,
      Map.put(Map.new(Licensing.configured_features()), :environments, true)
    )

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: @hosts,
          source: """
          openapi: 3.1.0
          info: {title: Shop, version: "1"}
          paths:
            /orders:
              get:
                responses:
                  "200": {description: ok}
          """
        },
        actor: user,
        tenant: tenant.id
      )

    {:ok, conn: log_in_user(conn, user), user: user, tenant: tenant, definition: definition}
  end

  defp environment!(ctx, attrs) do
    {:ok, environment} =
      Environment
      |> Ash.Changeset.for_create(:create, Map.put(attrs, :tenant_id, ctx.tenant.id))
      |> Ash.create(authorize?: false, tenant: ctx.tenant.id)

    environment
  end

  test "a Try carries the environment it was given, and none without a choice", ctx do
    assert {:ok, attrs} = ApiDocsTry.request(@params, @hosts, ctx.tenant.id)
    refute Map.has_key?(attrs, :environment)

    assert {:ok, %{environment: {:chosen, nil}}} =
             ApiDocsTry.request(@params, @hosts, ctx.tenant.id, {:chosen, nil})

    assert {:ok, %{environment: {:chosen, "e1"}}} =
             ApiDocsTry.request(@params, @hosts, ctx.tenant.id, {:chosen, "e1"})
  end

  test "runs_what names what runs in Live and in an environment", ctx do
    environments = [
      %{id: "dev", name: "Dev", source: :saves},
      %{id: "qa", name: "QA", source: :releases}
    ]

    assert ApiDocsTry.runs_what(ctx.tenant.id, environments, nil) ==
             "Try it out runs the saved pipelines."

    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)

    assert ApiDocsTry.runs_what(ctx.tenant.id, environments, nil) ==
             "Try it out runs what is live."

    assert ApiDocsTry.runs_what(ctx.tenant.id, environments, "dev") ==
             "Try it out runs the saved pipelines, as Dev follows saves."

    assert ApiDocsTry.runs_what(ctx.tenant.id, environments, "qa") ==
             "Try it out runs what QA serves."

    assert ApiDocsTry.default_environment(environments) == "dev"
    assert ApiDocsTry.default_environment([Enum.at(environments, 1)]) == nil
  end

  test "the panel offers the environments, starts on Saved", ctx do
    {:ok, saved} = Environment.saved(ctx.tenant.id)
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    qa = environment!(ctx, %{name: "QA", source: :releases})

    {:ok, view, _html} = live(ctx.conn, ApiDocsLive.path(ctx.definition.id))

    assert has_element?(
             view,
             ~s(#api-docs-page-environment option[value="#{saved.id}"][selected])
           )

    assert has_element?(view, ~s(#api-docs-page-environment option[value="#{qa.id}"]))
    assert has_element?(view, "#api-docs-page-try-note", "as Saved follows saves")

    view
    |> form("#api-docs-page-environment-form")
    |> render_change(%{"environment" => ""})

    assert has_element?(view, "#api-docs-page-try-note", "runs what is live")
  end

  test "without the licence the panel offers Saved alone", ctx do
    Licensing.put_test_override(
      :features,
      Map.put(Map.new(Licensing.configured_features()), :environments, false)
    )

    {:ok, saved} = Environment.saved(ctx.tenant.id)
    qa = environment!(ctx, %{name: "QA", source: :releases})

    assert [%{id: id}] = ApiDocsTry.environments(ctx.tenant.id, ctx.user)
    assert id == saved.id

    {:ok, view, _html} = live(ctx.conn, ApiDocsLive.path(ctx.definition.id))

    assert has_element?(
             view,
             ~s(#api-docs-page-environment option[value="#{saved.id}"][selected])
           )

    refute has_element?(view, ~s(#api-docs-page-environment option[value="#{qa.id}"]))
  end
end
