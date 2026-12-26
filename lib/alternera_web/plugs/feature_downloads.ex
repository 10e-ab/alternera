defmodule AlterneraWeb.Plugs.FeatureDownloads do
  @moduledoc """
  Refuses a browser's download of a feature the tenant turned off
  (`Alternera.TenantFeatures`) with a `404` that says so: a request as
  Markdown, a document, a resource's CSV, a mock's stored body, the export
  of tests or of pipelines. These are controller routes
  (`:browser_authenticated`), which `AlterneraWeb.FeatureGate`, a LiveView
  hook, never sees; both ask `TenantFeatures.page_off/2`.

  The tenant is the `tenant_id` parameter or the user's current one, as the
  controllers have it, which check that the user may read it; a mock's body is always read in the current one.
  """

  @behaviour Plug

  import Plug.Conn

  require Logger

  alias Alternera.TenantFeatures

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    conn = fetch_query_params(conn)
    tenant_id = tenant_id(conn, conn.assigns.current_user.current_tenant_id)

    case TenantFeatures.page_off(tenant_id, conn.request_path) do
      nil ->
        conn

      feature ->
        Logger.warning(
          "[FeatureDownloads] #{conn.request_path} refused: tenant #{tenant_id} turned #{feature} off"
        )

        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(404, "#{TenantFeatures.get(feature).name} is turned off for this tenant.")
        |> halt()
    end
  end

  defp tenant_id(%{path_info: ["tests" | _rest]}, current), do: current

  # The settings cache keys a tenant by its id in lower case; the
  # controllers' reads (`Ash.Type.UUID`) also take one with spaces around it,
  # so this casts as they do.
  defp tenant_id(conn, current) do
    case Ash.Type.cast_input(Ash.Type.UUID, conn.query_params["tenant_id"], []) do
      {:ok, tenant_id} when is_binary(tenant_id) -> tenant_id
      _none_or_no_id -> current
    end
  end
end
