defmodule AlterneraProxyWeb.Live.Shared.AdminReturn do
  @moduledoc """
  Remembers which admin detail page you were last on, so the navbar "Admin"
  link takes you back there instead of dropping you on the list.

  Without this, a super admin configuring one tenant pays a detour on every
  round trip: customer tenant → Monitor → Admin lands on the tenant *list*, because
  the tenant lives in the path (`/tenants/:id`) while the only state the navbar
  carries between pages is the query string (see `AlterneraProxyWeb.Layouts.app/1`,
  which re-appends the current query to every nav link). Tenant admins never see
  this — their Admin link already points at `current_tenant_id`.

  ## Mechanism

  `TenantShowLive` and `UserShowLive` stamp their own id into the query string
  they build for the navbar (`admin_tenant` / `admin_user`), so it rides along
  to every other page for free. `target/1` reads it back.

  The two params are mutually exclusive **by construction**: each `stamp_*`
  drops the other, so the last detail page visited always wins and there is no
  precedence rule to get wrong.

  ## Where the memory is cleared

  Deliberately, in three places — otherwise "back to the list" would be
  immediately undone by the next click on "Admin":

    * `clear/1` — landing on `/admin` at all (`AdminLive.build_admin_uri/1`)
    * `list_path/2` — the explicit "← Back to Tenants" / "← Back to Users"
      links on the two detail pages
    * the not-found redirects in both detail LiveViews, which drop the whole
      query string, so a deleted tenant or user self-clears after one bounce

  A stale or hand-edited id is safe: `target/1` only emits ids that look like
  UUIDs (never anything that could reshape the path), and mounting an id that
  no longer resolves notifies "not found" and redirects to `/admin`.
  """

  @tenant_param "admin_tenant"
  @user_param "admin_user"
  @params [@tenant_param, @user_param]

  @uuid_regex ~r/\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/

  @doc """
  Records `tenant_id` as the page to return to, dropping any remembered user.
  Takes and returns the raw param map a `build_*_uri/2` is about to encode.
  """
  def stamp_tenant(params, tenant_id) when is_map(params) do
    params |> Map.drop(@params) |> Map.put(@tenant_param, tenant_id)
  end

  @doc "Records `user_id` as the page to return to, dropping any remembered tenant."
  def stamp_user(params, user_id) when is_map(params) do
    params |> Map.drop(@params) |> Map.put(@user_param, user_id)
  end

  @doc "Drops the memory from a raw param map — for pages that are themselves the list."
  def clear(params) when is_map(params), do: Map.drop(params, @params)

  @doc """
  The "back to the list" href for a detail page, given the query string that
  page is carrying.

  Does two things beyond plain navigation: forgets the remembered page (asking
  for the list and being dragged back in by the next click on "Admin" would be
  worse than no memory at all), and pins `admin_tab`, so a link labelled "Back
  to Tenants" lands on the tenants list even when you arrived by deep link and
  `/admin` would otherwise default to users.
  """
  def list_path(tab, query_string) when tab in ["tenants", "users"] do
    kept =
      query_string
      |> decode()
      |> Enum.reject(fn {key, _} -> key in ["admin_tab" | @params] end)

    "/admin?" <> URI.encode_query([{"admin_tab", tab} | kept])
  end

  @doc """
  The navbar "Admin" destination for a super admin, given the query string the
  navbar is carrying. Falls back to the admin list when nothing is remembered.
  """
  def target(query_string) when is_binary(query_string) do
    case remembered(query_string) do
      {@tenant_param, id} -> "/tenants/#{id}" <> query_string
      {@user_param, id} -> "/users/#{id}" <> query_string
      nil -> "/admin" <> query_string
    end
  end

  def target(_), do: "/admin"

  defp remembered(query_string) do
    query_string
    |> decode()
    |> Enum.find_value(fn
      {key, value} when key in @params ->
        if Regex.match?(@uuid_regex, value), do: {key, value}

      _ ->
        nil
    end)
  end

  # Decodes with `query_decoder/1` rather than `decode_query/1`: the latter
  # deduplicates, which would drop values from repeated keys like methods[].
  defp decode("?" <> query), do: Enum.to_list(URI.query_decoder(query))
  defp decode(_), do: []
end
