defmodule Alternera.Plugins.PluginHost.Credentials do
  @moduledoc """
  The proxy's answer to `Plugin.Provisional.Credentials` (Authorize): the
  tenant's auth profile for the URL a request goes to, the profile a
  replay to that URL would use (`Testing.AuthHostMatcher.match_url/2`:
  https, or http when the profile allows it, on the profile's port, the
  exact host before the longest `*.suffix`), and its token from
  `Testing.AuthTokenCache`, fetched once and reused until it is about to
  expire. A fetch is the answer's `outbound_us`, and joins the exchange's
  trace (the request's `trace_id`, else its id).

  A request to the profile's own token URL (scheme, host, port and path,
  the URL resolved as `Testing.AuthTokenFetcher` resolves it) is the token
  request itself, most often the proxy's own fetch sent through the proxy,
  and is answered `{:token_request, profile}`.

  The answer's directives hold `authorization_renewal`
  (`Proxy.AuthRenewal.directive/2`), what the door renews the token by when
  the upstream answers `401`. A preview (`dry_run?`) fetches nothing: its
  value names the profile, and it leaves no renewal.

  `for_call/3` answers for a call a step makes itself (a Request step's
  `authorize`): the profile for the URL is matched as above; and when the
  exchange is that profile's own token request (`auth_info.token_fetch`,
  its token endpoint on a host whose pipeline makes this call) the call
  fails at once: the cache would park it on that very fetch, which waits
  for this pipeline, until the step's timeout ended both. `renew:` drops
  the rejected token first (`AuthTokenCache.authorize_timed/5`).
  """

  require Logger

  alias Alternera.Pipelines.OutboundCall
  alias Alternera.Pipelines.TenantVars
  alias Alternera.Proxy.AuthRenewal
  alias Alternera.Proxy.Simulated
  alias Alternera.Testing.AuthHostMatcher
  alias Alternera.Testing.AuthTokenCache
  alias Alternera.Testing.VariableSubstitutor
  alias Alternera.VariablePlaceholders

  @doc "See `Plugin.Provisional.Credentials.authorization/3`."
  def authorization(context, target_url, request_url) do
    tenant_id = Map.get(context, :tenant_id)

    case AuthHostMatcher.match_url(tenant_id, target_url) do
      {:ok, profile} ->
        if token_request?(request_url, tenant_id, profile),
          do: {:token_request, profile.name},
          else: token(context, tenant_id, profile, target_url)

      :nomatch ->
        {:error, "no enabled auth profile applies to #{safe_url(target_url)}"}
    end
  end

  @doc "See `Plugin.Provisional.Credentials.for_call/3`."
  def for_call(context, url, opts) do
    fields = OutboundCall.context_fields(context)
    tenant_id = fields.tenant_id

    with {:ok, profile} <- call_profile(tenant_id, url),
         :ok <- not_own_fetch(fields.token_fetch, profile, fields.environment_id) do
      # The token of the environment the exchange runs in: the profile's
      # `{{VARS}}` resolve there (`Pipelines.TenantVars.environment/1`).
      case AuthTokenCache.authorize_timed([], tenant_id, profile, fields.environment_id,
             renew: Keyword.get(opts, :renew),
             trace_id: fields.trace_id,
             scope: scope(Map.get(context, :exchange_request))
           ) do
        {{:ok, headers}, outbound_us} ->
          {:ok,
           %{
             value: AuthRenewal.authorization(headers),
             profile: profile.name,
             outbound_us: outbound_us
           }}

        # A renewal refused as too soon after the token's fetch, logged once
        # per token by `AuthTokenCache`: not said again for every call.
        {{:error, {:recent, detail}}, outbound_us} ->
          {:error, "no new token from auth profile #{inspect(profile.name)}: #{detail}",
           outbound_us}

        {{:error, detail}, outbound_us} ->
          Logger.warning(
            "[Credentials] no token from auth profile #{inspect(profile.name)} for a step's call"
          )

          {:error, "no token from auth profile #{inspect(profile.name)}: #{detail}", outbound_us}
      end
    end
  end

  # A simulated request's tokens are its run's alone.
  defp scope(%{auth_info: auth_info}), do: auth_info |> Simulated.of() |> Simulated.run_id()
  defp scope(_no_exchange), do: nil

  defp call_profile(tenant_id, url) do
    case AuthHostMatcher.match_url(tenant_id, url) do
      {:ok, profile} -> {:ok, profile}
      :nomatch -> {:error, "no enabled auth profile applies to #{call_url(url)}"}
    end
  end

  # The fetch of the same profile in the same environment is the one key
  # the call would wait on; another environment's is another key.
  defp not_own_fetch(%{profile_id: id, environment_id: env}, %{id: id} = profile, env),
    do:
      {:error,
       "the exchange is auth profile #{inspect(profile.name)}'s own token request, " <>
         "so a call cannot wait for that token"}

  defp not_own_fetch(_token_fetch, _profile, _environment_id), do: :ok

  # The call's scheme, host, port and path, as its error names the call:
  # the query may hold a secret.
  defp call_url(url) do
    uri = URI.parse(url)
    host = if uri.host && String.contains?(uri.host, ":"), do: "[#{uri.host}]", else: uri.host
    port = if is_integer(uri.port), do: ":#{uri.port}", else: ""
    "#{uri.scheme}://#{host}#{port}#{uri.path || "/"}"
  end

  defp token(%{dry_run?: true}, _tenant_id, profile, _url),
    do:
      {:ok,
       %{
         value: "(token of auth profile #{inspect(profile.name)})",
         profile: profile.name,
         directives: %{},
         outbound_us: 0
       }}

  defp token(context, tenant_id, profile, url) do
    request = Map.get(context, :exchange_request) || %{}
    trace_id = Map.get(request, :trace_id) || Map.get(request, :id)

    environment_id = TenantVars.environment(request)

    case AuthTokenCache.authorize_timed(%{}, tenant_id, profile, environment_id,
           trace_id: trace_id,
           scope: scope(request)
         ) do
      {{:ok, headers}, outbound_us} ->
        value = AuthRenewal.authorization(headers)

        {:ok,
         %{
           value: value,
           profile: profile.name,
           directives: AuthRenewal.directive(url, value),
           outbound_us: outbound_us
         }}

      {{:error, detail}, outbound_us} ->
        {:error, "no token from auth profile #{inspect(profile.name)}: #{detail}", outbound_us}
    end
  end

  # Scheme, host, port and path are compared; the query is not.
  defp token_request?(request_url, tenant_id, profile) do
    case {endpoint(request_url), endpoint(token_url(tenant_id, profile))} do
      {nil, _token} -> false
      {endpoint, endpoint} -> true
      _other -> false
    end
  end

  # The token URL as `Testing.AuthTokenFetcher` resolves it for a step
  # (environment `nil`: global variables only).
  defp token_url(_tenant_id, %{token_url: url}) when url in [nil, ""], do: nil

  defp token_url(tenant_id, %{token_url: url}) do
    if String.contains?(url, "{{") do
      VariablePlaceholders.substitute(url, VariableSubstitutor.load_variables(tenant_id, nil))
    else
      url
    end
  end

  defp endpoint(nil), do: nil

  defp endpoint(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, port: port, path: path}
      when is_binary(scheme) and is_binary(host) and host != "" ->
        {String.downcase(scheme), String.downcase(host), port, path_or_root(path)}

      _other ->
        nil
    end
  end

  defp path_or_root(path) when path in [nil, ""], do: "/"
  defp path_or_root(path), do: path

  # Scheme, host and port only: a query may hold a secret.
  defp safe_url(nil), do: "the request (it has no URL)"

  defp safe_url(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, port: port} when is_binary(host) ->
        host = if String.contains?(host, ":"), do: "[#{host}]", else: host
        "#{scheme}://#{host}:#{port}"

      _other ->
        "the request's URL"
    end
  end
end
