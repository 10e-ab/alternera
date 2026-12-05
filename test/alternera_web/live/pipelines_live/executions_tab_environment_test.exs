defmodule AlterneraWeb.PipelinesLive.ExecutionsTabEnvironmentTest do
  @moduledoc """
  The Executions tab's Environment filter (`pipeline_executions.environment_id`,
  copied from the exchange) and the Environment line of an expanded
  execution. The filter narrows loaded and live executions and survives in
  the URL as `pipelines_environment`. Licensed, but for the tenant's
  built-in Saved environment: without the licence the filter offers Saved
  alone, and a line still names the environment an execution ran in.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.PipelineFactory
  import AlterneraWeb.ListHelpers, only: [push_live: 3]

  alias Alternera.Licensing
  alias Alternera.StreamTypes
  alias Alternera.Testing.Environment

  @page "/pipelines?pipelines_tab=executions"
  @form "#pipeline-executions-filter-form"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "env-exec-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    pipeline = insert_pipeline(%{tenant_id: tenant.id, name: "Orders", host_pattern: "o.test"})
    staging = create_environment(tenant, "Staging", "#F59E0B")
    production = create_environment(tenant, "Production", "#EF4444")

    executions = %{
      staging: execute(tenant, pipeline, "https://o.test/staging", staging.id),
      production: execute(tenant, pipeline, "https://o.test/production", production.id),
      none: execute(tenant, pipeline, "https://o.test/none", nil)
    }

    {:ok,
     conn: log_in_user(conn, user),
     tenant: tenant,
     pipeline: pipeline,
     staging: staging,
     production: production,
     executions: executions}
  end

  defp license_environments(on?) do
    features = Map.new(Licensing.configured_features())
    Licensing.put_test_override(:features, Map.put(features, :environments, on?))
  end

  defp create_environment(tenant, name, color) do
    Environment
    |> Ash.Changeset.for_create(:create, %{tenant_id: tenant.id, name: name, color: color})
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp execute(tenant, pipeline, url, environment_id) do
    insert_pipeline_execution(%{
      tenant_id: tenant.id,
      pipeline_id: pipeline.id,
      original_url: url,
      environment_id: environment_id
    })
  end

  defp row(id), do: "#pipeline-executions-stream [data-row-id='#{id}']"

  defp shown(view, executions),
    do: executions |> Enum.filter(fn {_name, e} -> has_element?(view, row(e.id)) end) |> names()

  defp names(executions), do: executions |> Enum.map(&elem(&1, 0)) |> Enum.sort()

  defp change(view, filters) do
    view |> form(@form, %{"pipelines_filters" => filters}) |> render_change()
  end

  describe "licensed" do
    setup do
      license_environments(true)
      :ok
    end

    test "the filter narrows the loaded executions and goes into the URL", %{
      conn: conn,
      staging: staging,
      executions: executions
    } do
      {:ok, view, _html} = live(conn, @page)

      assert has_element?(view, "#pipeline-executions-environment option[value='']", "Any")
      assert has_element?(view, "#pipeline-executions-environment option[value='none']", "None")
      assert shown(view, executions) == names(executions)

      change(view, %{"environment" => staging.id})
      assert assert_patch(view) =~ "pipelines_environment=#{staging.id}"
      assert shown(view, executions) == [:staging]

      change(view, %{"environment" => "none"})
      assert shown(view, executions) == [:none]
    end

    test "a URL value selects the filter", %{
      conn: conn,
      production: production,
      executions: executions
    } do
      {:ok, view, _html} = live(conn, @page <> "&pipelines_environment=#{production.id}")

      assert has_element?(
               view,
               "#pipeline-executions-environment option[value='#{production.id}'][selected]"
             )

      assert shown(view, executions) == [:production]
    end

    test "only a live execution of the filtered environment is added", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline,
      staging: staging,
      production: production
    } do
      {:ok, view, _html} = live(conn, @page <> "&pipelines_environment=#{staging.id}")

      match = execute(tenant, pipeline, "https://o.test/live-staging", staging.id)
      miss = execute(tenant, pipeline, "https://o.test/live-production", production.id)

      # The engine broadcasts the id as the raw insert holds it, 16 bytes.
      raw = %{match | environment_id: Ecto.UUID.dump!(staging.id)}

      push_live(view, StreamTypes.pipeline_executions(tenant.id), [
        {:pipeline_execution, miss},
        {:pipeline_execution, raw}
      ])

      assert has_element?(view, row(match.id))
      refute has_element?(view, row(miss.id))
    end

    test "an expanded execution names its environment", %{conn: conn, executions: executions} do
      {:ok, view, _html} = live(conn, @page)

      view
      |> element("#{row(executions.staging.id)} [phx-value-id]")
      |> render_click()

      assert has_element?(view, "#execution-environment-#{executions.staging.id}", "Staging")
    end
  end

  describe "unlicensed" do
    setup do
      license_environments(false)
      :ok
    end

    test "the filter offers Saved alone, and a line names where it ran", %{
      conn: conn,
      tenant: tenant,
      staging: staging,
      executions: executions
    } do
      {:ok, saved} = Environment.saved(tenant.id)
      {:ok, view, _html} = live(conn, @page)

      assert has_element?(
               view,
               "#pipeline-executions-environment option[value='#{saved.id}']",
               "Saved"
             )

      refute has_element?(view, "#pipeline-executions-environment option[value='#{staging.id}']")
      assert shown(view, executions) == names(executions)

      view
      |> element("#{row(executions.staging.id)} [phx-value-id]")
      |> render_click()

      assert has_element?(view, "#execution-environment-#{executions.staging.id}", "Staging")
    end
  end
end
