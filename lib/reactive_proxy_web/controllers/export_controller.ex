defmodule ReactiveProxyWeb.ExportController do
  use ReactiveProxyWeb, :controller

  require Logger

  alias ReactiveProxy.ExportImport.{Archive, Exporter}
  alias ReactiveProxy.RoutingRules.RoutingRule
  alias ReactiveProxy.Testing.Test, as: TestResource
  alias ReactiveProxyWeb.LiveUserAuth

  # Both pipelines put the signed-in user (or the API key's owner) in
  # `current_user`; there is no system-actor fallback for a request without one.
  plug :require_actor
  plug :authorize_tenant

  # API-authenticated actions (tenant API key auth handled by pipeline)

  @doc "Export a single test as YAML."
  def export_test(conn, %{"tenant_id" => tenant_id, "id" => test_id}) do
    actor = get_actor(conn)

    case Ash.get(TestResource, test_id, actor: actor, tenant: tenant_id) do
      {:ok, test} ->
        yaml = test |> Exporter.export_test() |> Exporter.to_yaml()
        send_yaml(conn, yaml, "test-#{sanitize(test.name)}.yaml")

      {:error, _} ->
        conn |> put_status(404) |> json(%{error: "Test not found"})
    end
  end

  @doc "Export all tests as ZIP (no settings.yaml: importing it leaves tenant settings alone)."
  def export_tests(conn, %{"tenant_id" => tenant_id}) do
    actor = get_actor(conn)

    with {:ok, tests} <- Ash.read(TestResource, actor: actor, tenant: tenant_id),
         {:ok, tenant} <- Ash.get(ReactiveProxy.Accounts.Tenant, tenant_id, actor: actor) do
      case Archive.create_archive(tests, [], tenant, include_settings: false) do
        {:ok, zip} -> send_zip(conn, zip, "tests-export.zip")
        {:error, reason} -> conn |> put_status(500) |> json(%{error: reason})
      end
    else
      {:error, error} ->
        Logger.error("Failed to export tests for tenant #{tenant_id}: #{inspect(error)}")
        conn |> put_status(500) |> json(%{error: "Failed to load data for export"})
    end
  end

  @doc "Export a single rule as YAML."
  def export_rule(conn, %{"tenant_id" => tenant_id, "id" => rule_id}) do
    actor = get_actor(conn)

    case Ash.get(RoutingRule, rule_id, actor: actor, tenant: tenant_id) do
      {:ok, rule} ->
        yaml = rule |> Exporter.export_rule() |> Exporter.to_yaml()
        send_yaml(conn, yaml, "rule-#{sanitize(rule.name)}.yaml")

      {:error, _} ->
        conn |> put_status(404) |> json(%{error: "Rule not found"})
    end
  end

  @doc "Export all rules as ZIP (no settings.yaml: importing it leaves tenant settings alone)."
  def export_rules(conn, %{"tenant_id" => tenant_id}) do
    actor = get_actor(conn)

    with {:ok, rules} <- Ash.read(RoutingRule, actor: actor, tenant: tenant_id),
         {:ok, tenant} <- Ash.get(ReactiveProxy.Accounts.Tenant, tenant_id, actor: actor) do
      case Archive.create_archive([], rules, tenant, include_settings: false) do
        {:ok, zip} -> send_zip(conn, zip, "rules-export.zip")
        {:error, reason} -> conn |> put_status(500) |> json(%{error: reason})
      end
    else
      {:error, error} ->
        Logger.error("Failed to export rules for tenant #{tenant_id}: #{inspect(error)}")
        conn |> put_status(500) |> json(%{error: "Failed to load data for export"})
    end
  end

  @doc "Export tenant settings as YAML."
  def export_settings(conn, %{"tenant_id" => tenant_id}) do
    actor = get_actor(conn)

    case Ash.get(ReactiveProxy.Accounts.Tenant, tenant_id, actor: actor) do
      {:ok, tenant} ->
        yaml = tenant |> Exporter.export_settings() |> Exporter.to_yaml()
        send_yaml(conn, yaml, "settings.yaml")

      {:error, error} ->
        Logger.error("Failed to export settings for tenant #{tenant_id}: #{inspect(error)}")
        conn |> put_status(500) |> json(%{error: "Failed to load tenant for export"})
    end
  end

  @doc "Export everything as ZIP."
  def export_all(conn, %{"tenant_id" => tenant_id}) do
    actor = get_actor(conn)

    with {:ok, tests} <- Ash.read(TestResource, actor: actor, tenant: tenant_id),
         {:ok, rules} <- Ash.read(RoutingRule, actor: actor, tenant: tenant_id),
         {:ok, tenant} <- Ash.get(ReactiveProxy.Accounts.Tenant, tenant_id, actor: actor) do
      case Archive.create_archive(tests, rules, tenant) do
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

  def export_rules_browser(conn, _params) do
    export_rules(conn, %{"tenant_id" => get_tenant_id(conn)})
  end

  def export_rule_browser(conn, %{"id" => id}) do
    export_rule(conn, %{"tenant_id" => get_tenant_id(conn), "id" => id})
  end

  def export_settings_browser(conn, _params) do
    export_settings(conn, %{"tenant_id" => get_tenant_id(conn)})
  end

  defp get_actor(conn), do: conn.assigns.current_user

  defp get_tenant_id(conn) do
    conn.params["tenant_id"] || conn.assigns.current_user.current_tenant_id
  end

  defp require_actor(conn, _opts) do
    if conn.assigns[:current_user] do
      conn
    else
      Logger.warning("Export refused: no authenticated user on #{conn.request_path}")
      conn |> put_status(401) |> json(%{error: "Unauthorized"}) |> halt()
    end
  end

  # The tenant comes from the path on the API routes and from `?tenant_id=`
  # (or the current tenant) on the browser routes; either way the caller needs
  # an enabled membership or the super_admin_bypass gate, the same rule the
  # tenant page applies. A denial used to surface as a 500 from the policies.
  defp authorize_tenant(conn, _opts) do
    user = conn.assigns.current_user
    tenant_id = get_tenant_id(conn)

    cond do
      is_nil(tenant_id) ->
        deny(conn, "No tenant selected")

      LiveUserAuth.has_tenant_access?(user, tenant_id) ->
        conn

      true ->
        Logger.warning("User #{user.id} attempted export of tenant #{tenant_id} without access")
        deny(conn, "You do not have access to this tenant")
    end
  end

  defp deny(conn, message) do
    if browser_action?(conn) do
      conn |> put_flash(:error, message) |> redirect(to: ~p"/tests") |> halt()
    else
      conn |> put_status(403) |> json(%{error: message}) |> halt()
    end
  end

  defp browser_action?(conn) do
    conn |> action_name() |> Atom.to_string() |> String.ends_with?("_browser")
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
