defmodule AlterneraProxy.Testing.AuthHostMatcher do
  @moduledoc """
  Matches a target URL to the best enabled `AuthProfile` for a tenant
  (025 FR-008 / FR-009). A profile's token goes only to https and only to one
  port: see `match_url/2`.

  Precedence: an exact hostname pattern beats a `*.suffix` pattern; among
  suffixes, the longest wins (`AlterneraProxy.HostPattern.Index.lookup/3`
  order). A suffix matches every host below it at any depth, never the
  suffix itself. Comparison is case-insensitive and considers only
  `enabled == true` profiles.

  A per-tenant `HostPattern.Index` of the enabled profiles is cached in ETS
  (same pattern as `VariableSubstitutor`) to keep the send-time lookup off
  the database. The cache is per node and dropped via `invalidate/1` whenever
  a profile changes, here and, through `AuthTokenCache`, on the other nodes.
  """

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.HostPattern.Index
  alias AlterneraProxy.Testing.AuthProfile

  require Logger

  @cache_table :auth_host_matcher_cache

  @doc """
  Initializes the ETS cache for enabled profiles. Called on application startup.
  """
  def init_cache do
    case :ets.info(@cache_table) do
      :undefined ->
        :ets.new(@cache_table, [:set, :public, :named_table, read_concurrency: true])
        :ok

      _ ->
        :ok
    end
  end

  @doc """
  Returns `{:ok, profile}` for the most-specific enabled profile that applies
  to `url`, or `:nomatch`.

  A profile applies only when the URL's scheme is `https`, or `http` and the
  profile has `allow_http`; any other scheme never matches. The URL's
  effective port (explicit, else the scheme default) must equal the profile's
  `port`, or the scheme default when that is nil. The host must match the
  profile's `host_pattern`. These tests run before the most-specific pick, so
  an exact-host profile that fails the scheme or port test does not shadow a
  wildcard profile that passes.
  """
  @spec match_url(String.t(), String.t() | nil) :: {:ok, AuthProfile.t()} | :nomatch
  def match_url(_tenant_id, url) when url in [nil, ""], do: :nomatch

  def match_url(tenant_id, url) when is_binary(url) do
    if AlterneraProxy.Licensing.feature_enabled?(:auth_profiles) do
      match_licensed(tenant_id, url)
    else
      # Auth profiles are a licensed feature. When disabled, the runtime applies
      # no profile token (the feature does nothing on the free tier), matching
      # the gated management surfaces.
      :nomatch
    end
  end

  defp match_licensed(tenant_id, url) do
    case target_of(url) do
      nil ->
        :nomatch

      {scheme, host, port} ->
        tenant_id
        |> enabled_profiles_index()
        |> Index.lookup(host, nil)
        |> Enum.find(&scheme_and_port_allowed?(&1, scheme, port))
        |> case do
          nil -> :nomatch
          profile -> {:ok, profile}
        end
    end
  end

  # {scheme, host, effective_port} for a URL whose scheme is http or https and
  # which has a host; nil for anything else (no token travels to those).
  defp target_of(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, port: port}
      when is_binary(scheme) and is_binary(host) and host != "" ->
        scheme = String.downcase(scheme)

        if scheme in ["http", "https"] do
          {scheme, String.downcase(host), port || default_port(scheme)}
        end

      _ ->
        nil
    end
  end

  defp scheme_and_port_allowed?(profile, "https", port),
    do: (profile.port || default_port("https")) == port

  defp scheme_and_port_allowed?(profile, "http", port),
    do: profile.allow_http == true and (profile.port || default_port("http")) == port

  defp default_port("https"), do: 443
  defp default_port("http"), do: 80

  @doc """
  Extracts the lowercased hostname from an absolute URL, or `nil` when the
  input has no parseable host.
  """
  @spec host_of(String.t()) :: String.t() | nil
  def host_of(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" -> String.downcase(host)
      _ -> nil
    end
  end

  def host_of(_url), do: nil

  @doc """
  Drops the tenant's cached enabled-profile list. Called from `AuthProfile`
  resource changes so a later match sees the update.
  """
  @spec invalidate(String.t()) :: :ok
  def invalidate(tenant_id) do
    case :ets.info(@cache_table) do
      :undefined -> :ok
      _ -> :ets.delete(@cache_table, tenant_id)
    end

    :ok
  end

  @doc """
  Drops every tenant's list: `AuthTokenCache`'s sweep, for a node that missed
  a change.
  """
  @spec invalidate_all() :: :ok
  def invalidate_all do
    case :ets.info(@cache_table) do
      :undefined -> :ok
      _ -> :ets.delete_all_objects(@cache_table)
    end

    :ok
  end

  ## ── internals ───────────────────────────────────────────────────────────

  # The profile's port is not part of its pattern (validation refuses a
  # `:port` there), so the index is looked up without one and the scheme and
  # port test runs on the ordered result.
  defp enabled_profiles_index(tenant_id) do
    case lookup_cache(tenant_id) do
      {:ok, index} ->
        index

      :miss ->
        # A read that failed is not cached: "could not read" is not "no
        # profiles", and until 2026-11-02 the empty index stood until the
        # tenant's next profile write. No profile applies to this request;
        # the next one asks again.
        case load_enabled_profiles(tenant_id) do
          {:ok, profiles} ->
            index = build_index(profiles)
            cache_put(tenant_id, index)
            index

          :error ->
            build_index([])
        end
    end
  end

  # Only exact and suffix patterns take part, the shapes `AuthProfile`
  # accepts; a stored row of any other shape (written before validation
  # moved to `HostPattern`) is logged and left out.
  defp build_index(profiles) do
    profiles
    |> Enum.flat_map(fn profile ->
      case parse_pattern(profile) do
        {:ok, parsed} -> [{parsed, profile}]
        :error -> []
      end
    end)
    |> Index.build()
  end

  defp parse_pattern(profile) do
    case HostPattern.parse(profile.host_pattern) do
      {:ok, {tier, _host, nil} = parsed} when tier in [:exact, :suffix] ->
        {:ok, parsed}

      other ->
        Logger.warning(
          "[AuthHostMatcher] profile #{profile.id} host pattern " <>
            "#{inspect(profile.host_pattern)} is not an exact host or *.suffix " <>
            "(#{inspect(other)}); the profile matches no host"
        )

        :error
    end
  end

  defp lookup_cache(tenant_id) do
    case :ets.info(@cache_table) do
      :undefined ->
        :miss

      _ ->
        case :ets.lookup(@cache_table, tenant_id) do
          [{^tenant_id, %{exact: _} = index}] -> {:ok, index}
          [{^tenant_id, _stale}] -> :miss
          [] -> :miss
        end
    end
  end

  defp cache_put(tenant_id, index) do
    case :ets.info(@cache_table) do
      :undefined -> :ok
      _ -> :ets.insert(@cache_table, {tenant_id, index})
    end
  end

  defp load_enabled_profiles(tenant_id) do
    case AuthProfile.enabled_for_tenant(tenant_id, tenant: tenant_id, authorize?: false) do
      {:ok, profiles} ->
        {:ok, profiles}

      {:error, error} ->
        Logger.error("[AuthHostMatcher] Failed to load enabled profiles: #{inspect(error)}")
        :error
    end
  end
end
