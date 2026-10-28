defmodule AlterneraProxyWeb.MovedPageController do
  @moduledoc """
  Redirects from the addresses of pages that moved to where they live now,
  so a bookmark or a link written down before the move keeps working.

    * `/stores` became the Stores tab of the Pipelines page
      (`/pipelines?pipelines_tab=stores`, spec 062). A `tenant_id` query
      param, which pins the browser tab to a tenant, is carried over.
  """
  use AlterneraProxyWeb, :controller

  def stores(conn, params) do
    query =
      case params do
        %{"tenant_id" => tenant_id} when is_binary(tenant_id) and tenant_id != "" ->
          [pipelines_tab: "stores", tenant_id: tenant_id]

        _params ->
          [pipelines_tab: "stores"]
      end

    redirect(conn, to: ~p"/pipelines?#{query}")
  end
end
