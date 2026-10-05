defmodule ReactiveProxy.Testing.AuthHostMatcher do
  @moduledoc """
  Matches a target URL to the best enabled `AuthProfile` for a tenant
  (025 FR-008 / FR-009). A profile's token goes only to https and only to one
  port: see `match_url/2`.

  Precedence: an exact hostname pattern beats a wildcard; among wildcards, the
  longest suffix wins. Comparison is case-insensitive and considers only
  `enabled == true` profiles.

  A per-tenant list of enabled profiles is cached in ETS (same pattern as
  `VariableSubstitutor`) to keep the send-time lookup off the database. The
  cache is dropped via `invalidate/1` whenever a profile changes.
  """

  alias ReactiveProxy.Testing.AuthProfile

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
    if ReactiveProxy.Licensing.feature_enabled?(:auth_profiles) do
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
        |> enabled_profiles()
        |> Enum.filter(&scheme_and_port_allowed?(&1, scheme, port))
        |> pick_most_specific(host)
    end
  end

  defp pick_most_specific(profiles, host) do
    profiles
    |> Enum.reduce({nil, nil}, fn profile, {_best, best_score} = acc ->
      case specificity(profile.host_pattern, host) do
        nil -> acc
        score -> if best_score == nil or score > best_score, do: {profile, score}, else: acc
      end
    end)
    |> case do
      {nil, _} -> :nomatch
      {profile, _} -> {:ok, profile}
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

  ## ── internals ───────────────────────────────────────────────────────────

  # Specificity score for a (pattern, host) pair, or nil when it doesn't match.
  # Exact match → {2, host_length}; wildcard → {1, suffix_length}. Comparing the
  # tuples gives: exact beats any wildcard, and among wildcards the longest
  # suffix wins.
  defp specificity("*." <> suffix, host) do
    if String.ends_with?(host, "." <> suffix), do: {1, String.length(suffix)}, else: nil
  end

  defp specificity(pattern, host) do
    if pattern == host, do: {2, String.length(host)}, else: nil
  end

  defp enabled_profiles(tenant_id) do
    case lookup_cache(tenant_id) do
      {:ok, profiles} ->
        profiles

      :miss ->
        profiles = load_enabled_profiles(tenant_id)
        cache_put(tenant_id, profiles)
        profiles
    end
  end

  defp lookup_cache(tenant_id) do
    case :ets.info(@cache_table) do
      :undefined ->
        :miss

      _ ->
        case :ets.lookup(@cache_table, tenant_id) do
          [{^tenant_id, profiles}] -> {:ok, profiles}
          [] -> :miss
        end
    end
  end

  defp cache_put(tenant_id, profiles) do
    case :ets.info(@cache_table) do
      :undefined -> :ok
      _ -> :ets.insert(@cache_table, {tenant_id, profiles})
    end
  end

  defp load_enabled_profiles(tenant_id) do
    case AuthProfile.enabled_for_tenant(tenant_id, tenant: tenant_id, authorize?: false) do
      {:ok, profiles} ->
        profiles

      {:error, error} ->
        Logger.error("[AuthHostMatcher] Failed to load enabled profiles: #{inspect(error)}")
        []
    end
  end
end
