defmodule AlterneraProxyWeb.ExportController do
  use AlterneraProxyWeb, :controller

  require Logger

  alias AlterneraProxy.ExportImport.{Archive, Exporter}
  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Recipes
  alias AlterneraProxy.Testing.Test, as: TestResource
  alias AlterneraProxy.Testing.TestMasking

  plug AlterneraProxyWeb.Plugs.AuthorizeTenant, browser_redirect: "/tests"

  # API-authenticated actions (tenant API key auth handled by pipeline)

  @doc """
  Export a single test as YAML, masked
  (`AlterneraProxy.Testing.TestMasking.mask/2`) for an actor who may not see
  this tenant's recorded data unmasked (`AlterneraProxy.MaskingAccess`).
  """
  def export_test(conn, %{"tenant_id" => tenant_id, "id" => test_id}) do
    actor = get_actor(conn)

    case Ash.get(TestResource, test_id, actor: actor, tenant: tenant_id) do
      {:ok, test} ->
        scope = MaskingAccess.scope(actor, tenant_id)
        masked_test = mask_test(test, scope)
        yaml = masked_test |> Exporter.export_test(scope: scope) |> Exporter.to_yaml()
        send_yaml(conn, yaml, "test-#{sanitize(test.name)}.yaml")

      {:error, _} ->
        conn |> put_status(404) |> json(%{error: "Test not found"})
    end
  end

  @doc """
  Export all tests as ZIP (no settings.yaml: importing it leaves tenant
  settings alone), masked for an actor who may not see this tenant's
  recorded data unmasked.
  """
  def export_tests(conn, %{"tenant_id" => tenant_id}) do
    actor = get_actor(conn)

    with {:ok, tests} <- Ash.read(TestResource, actor: actor, tenant: tenant_id),
         {:ok, tenant} <- Ash.get(AlterneraProxy.Accounts.Tenant, tenant_id, actor: actor) do
      scope = MaskingAccess.scope(actor, tenant_id)

      case Archive.create_archive(tests, [], tenant, include_settings: false, scope: scope) do
        {:ok, zip} -> send_zip(conn, zip, "tests-export.zip")
        {:error, reason} -> conn |> put_status(500) |> json(%{error: reason})
      end
    else
      {:error, error} ->
        Logger.error("Failed to export tests for tenant #{tenant_id}: #{inspect(error)}")
        conn |> put_status(500) |> json(%{error: "Failed to load data for export"})
    end
  end

  @doc "Export a single pipeline as YAML."
  def export_pipeline(conn, %{"tenant_id" => tenant_id, "id" => pipeline_id}) do
    actor = get_actor(conn)

    case Ash.get(Pipeline, pipeline_id, actor: actor, tenant: tenant_id) do
      {:ok, pipeline} ->
        # Its tests hold recorded values: masked as a test's export is.
        scope = MaskingAccess.scope(actor, tenant_id)

        yaml =
          pipeline
          |> Exporter.export_pipeline(nil, nil, scope: scope)
          |> Exporter.with_requires([pipeline], tenant_id)
          |> Exporter.to_yaml()

        send_yaml(conn, yaml, "pipeline-#{sanitize(pipeline.name)}.yaml")

      {:error, error} ->
        Logger.warning("Pipeline export: #{pipeline_id} not readable: #{inspect(error)}")
        conn |> put_status(404) |> json(%{error: "Pipeline not found"})
    end
  end

  @doc "Export all pipelines as ZIP (no settings.yaml: importing it leaves tenant settings alone)."
  def export_pipelines(conn, %{"tenant_id" => tenant_id}) do
    actor = get_actor(conn)

    with {:ok, pipelines} <- Ash.read(Pipeline, actor: actor, tenant: tenant_id),
         {:ok, tenant} <- Ash.get(AlterneraProxy.Accounts.Tenant, tenant_id, actor: actor) do
      case Archive.create_archive([], pipelines, tenant, include_settings: false) do
        {:ok, zip} -> send_zip(conn, zip, "pipelines-export.zip")
        {:error, reason} -> conn |> put_status(500) |> json(%{error: reason})
      end
    else
      {:error, error} ->
        Logger.error("Failed to export pipelines for tenant #{tenant_id}: #{inspect(error)}")
        conn |> put_status(500) |> json(%{error: "Failed to load data for export"})
    end
  end

  @doc "Export tenant settings as YAML."
  def export_settings(conn, %{"tenant_id" => tenant_id}) do
    actor = get_actor(conn)

    case Ash.get(AlterneraProxy.Accounts.Tenant, tenant_id, actor: actor) do
      {:ok, tenant} ->
        yaml = tenant |> Exporter.export_settings() |> Exporter.to_yaml()
        send_yaml(conn, yaml, "settings.yaml")

      {:error, error} ->
        Logger.error("Failed to export settings for tenant #{tenant_id}: #{inspect(error)}")
        conn |> put_status(500) |> json(%{error: "Failed to load tenant for export"})
    end
  end

  @doc """
  Export everything as ZIP, the tests masked for an actor who may not see
  this tenant's recorded data unmasked. Pipelines, recipes and tenant
  settings hold no recorded values, so they export the same regardless of
  `scope`. The recipes are every one the tenant has, stale ones included
  (`Pipelines.Recipes.list/1`, which every member may read).
  """
  def export_all(conn, %{"tenant_id" => tenant_id}) do
    actor = get_actor(conn)

    with {:ok, tests} <- Ash.read(TestResource, actor: actor, tenant: tenant_id),
         {:ok, pipelines} <- Ash.read(Pipeline, actor: actor, tenant: tenant_id),
         {:ok, tenant} <- Ash.get(AlterneraProxy.Accounts.Tenant, tenant_id, actor: actor),
         {:ok, recipes} <- Recipes.list(tenant_id) do
      scope = MaskingAccess.scope(actor, tenant_id)

      case Archive.create_archive(tests, pipelines, tenant, scope: scope, recipes: recipes) do
        {:ok, zip} -> send_zip(conn, zip, "export-#{sanitize(tenant.name)}.zip")
        {:error, reason} -> conn |> put_status(500) |> json(%{error: reason})
      end
    else
      {:error, error} ->
        Logger.error("Failed to export all for tenant #{tenant_id}: #{inspect(error)}")
        conn |> put_status(500) |> json(%{error: "Failed to load data for export"})
    end
  end

  # Browser-authenticated actions (use current_user from session)

  def export_all_browser(conn, _params) do
    export_all(conn, %{"tenant_id" => get_tenant_id(conn)})
  end

  def export_tests_browser(conn, _params) do
    export_tests(conn, %{"tenant_id" => get_tenant_id(conn)})
  end

  def export_test_browser(conn, %{"id" => id}) do
    export_test(conn, %{"tenant_id" => get_tenant_id(conn), "id" => id})
  end

  def export_pipelines_browser(conn, _params) do
    export_pipelines(conn, %{"tenant_id" => get_tenant_id(conn)})
  end

  def export_pipeline_browser(conn, %{"id" => id}) do
    export_pipeline(conn, %{"tenant_id" => get_tenant_id(conn), "id" => id})
  end

  def export_settings_browser(conn, _params) do
    export_settings(conn, %{"tenant_id" => get_tenant_id(conn)})
  end

  defp get_actor(conn), do: conn.assigns.current_user

  defp mask_test(test, :unmasked), do: test
  defp mask_test(test, scope), do: TestMasking.mask(test, scope)

  defp get_tenant_id(conn) do
    conn.params["tenant_id"] || conn.assigns.current_user.current_tenant_id
  end

  defp send_yaml(conn, yaml, filename) do
    conn
    |> put_resp_content_type("application/x-yaml")
    |> put_resp_header("content-disposition", ~s(attachment; filename="#{filename}"))
    |> send_resp(200, yaml)
  end

  defp send_zip(conn, zip, filename) do
    conn
    |> put_resp_content_type("application/zip")
    |> put_resp_header("content-disposition", ~s(attachment; filename="#{filename}"))
    |> send_resp(200, zip)
  end

  defp sanitize(nil), do: "unnamed"

  defp sanitize(name) do
    name
    |> String.replace(~r/[^\w\-.]/, "_")
    |> String.downcase()
  end
end
