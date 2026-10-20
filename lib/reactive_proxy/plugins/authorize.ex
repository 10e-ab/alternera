defmodule ReactiveProxy.Plugins.Authorize do
  @moduledoc """
  Sends the request with the token of the tenant's auth profile for the
  host it goes to (on a reverse site, the site's upstream, which the door
  puts on the request as `upstream_url`): the profile a replay to that URL
  would use
  (`Testing.AuthHostMatcher.match_url/2`: https, or http when the profile
  allows it, on the profile's port, the exact host before the longest
  `*.suffix`). The token comes from `Testing.AuthTokenCache`, fetched once
  and reused until it is about to expire, and goes into the request's
  `Authorization` header (`AuthTokenCache.authorize/5`, keeping the case
  of a header that is already there).

  The step has no settings. A request no profile applies to, or one whose
  token cannot be fetched, fails the step with `auth_failed`, naming the
  profile or the URL and never the credentials, so the request is not sent
  without its token: the step's error policy, a try or On error decides
  what the client gets.

  When the upstream answers the request with a `401`, the door renews the
  token and sends the request once more (`Proxy.AuthRenewal`, by the
  `authorization_renewal` directive this step leaves): once, and only a
  request the door still has whole. The token fetch joins the exchange's
  trace.

  The header it writes is added to the exchange's `redact_headers`
  (the directive a Configuration step sets, applied whether or not the
  tenant redacts), so the recording keeps the redaction marker, never the
  token. In the editor's preview it fetches nothing: the header names the
  profile instead of holding a token. Auth profiles are a licensed
  feature: the runner does not call the step on an installation without
  it.
  """

  use ReactiveProxy.Plugin,
    id: "authorize",
    name: "Authorize",
    description:
      "Sends the request with the token of the tenant's auth profile for the host it goes to, the profile a replay to that URL would use, in its Authorization header, and once more with a new token when the upstream answers 401; fails with auth_failed when no profile applies or its token cannot be fetched.",
    feature: :auth_profiles

  alias ReactiveProxy.Proxy.AuthRenewal
  alias ReactiveProxy.Testing.AuthHeaderWriter
  alias ReactiveProxy.Testing.AuthHostMatcher
  alias ReactiveProxy.Testing.AuthTokenCache

  @header "Authorization"

  # The token goes with the request the proxy sends upstream.
  @impl true
  def sides, do: [:request]

  @impl true
  def init(settings) when settings == %{}, do: {:ok, %{}}

  def init(settings) when is_map(settings),
    do: {:error, ["Authorize takes no settings: the host the request goes to picks the profile"]}

  def init(_settings), do: {:error, ["Authorize settings must be an object"]}

  @impl true
  # A request with no tenant has no profiles to pick from; it says so rather
  # than reporting that none applies.
  def request(request, _opts, context) do
    case Map.get(context, :tenant_id) do
      nil ->
        {:error, "auth_failed", "the request belongs to no tenant, so no auth profile applies"}

      tenant_id ->
        authorize(request, tenant_id, context)
    end
  end

  defp authorize(request, tenant_id, context) do
    url = target_url(request)

    case AuthHostMatcher.match_url(tenant_id, url) do
      {:ok, profile} ->
        headers = Map.get(request, :headers) || %{}

        case token_headers(headers, tenant_id, profile, request, context) do
          {:ok, headers} ->
            {:cont, Map.put(request, :headers, headers),
             %{
               directives:
                 Map.merge(
                   %{redact_headers: [authorization_key(headers)]},
                   renewal(url, headers, context)
                 ),
               summary: %{auth_profile: profile.name}
             }}

          {:error, detail} ->
            {:error, "auth_failed",
             "no token from auth profile #{inspect(profile.name)}: #{detail}"}
        end

      :nomatch ->
        {:error, "auth_failed", "no enabled auth profile applies to #{safe_url(url)}"}
    end
  end

  # A preview (`dry_run?`) describes the header instead of fetching a token:
  # it names the profile, so the editor shows which one applies and never
  # a token.
  defp token_headers(headers, _tenant_id, profile, _request, %{dry_run?: true}),
    do:
      {:ok,
       AuthHeaderWriter.put_authorization(
         headers,
         "(token of auth profile #{inspect(profile.name)})"
       )}

  # The fetch, when the token is not cached, joins the exchange's trace
  # (`Proxy.TraceContext`): the request's, else its own id.
  defp token_headers(headers, tenant_id, profile, request, _context),
    do:
      AuthTokenCache.authorize(headers, tenant_id, profile, nil,
        trace_id: Map.get(request, :trace_id) || Map.get(request, :id)
      )

  # What the door renews the token by when the upstream answers 401
  # (`Proxy.AuthRenewal`). A preview sends nothing, so it leaves none.
  defp renewal(_url, _headers, %{dry_run?: true}), do: %{}

  defp renewal(url, headers, _context),
    do: AuthRenewal.directive(url, AuthRenewal.authorization(headers))

  # Where the request goes: on a reverse site its upstream (`upstream_url`,
  # set by the door), elsewhere the URL as the request stands at the step,
  # an earlier Rewrite included.
  defp target_url(request) do
    case request do
      %{upstream_url: url} when is_binary(url) ->
        url

      %{scheme: scheme, host: host, port: port}
      when is_binary(scheme) and is_binary(host) and is_integer(port) ->
        "#{scheme}://#{host}:#{port}/"

      %{url: url} when is_binary(url) ->
        url

      _other ->
        nil
    end
  end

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

  # The name the header went out under, in its own case, for the redaction.
  defp authorization_key(headers) do
    Enum.find_value(headers, @header, fn {key, _value} ->
      if String.downcase(to_string(key)) == "authorization", do: to_string(key)
    end)
  end

  @impl true
  def editor, do: ReactiveProxyWeb.PipelinesLive.Plugins.AuthorizeEditor

  @impl true
  def settings_schema, do: []

  @impl true
  def describe(_settings), do: "Authorization from the auth profile for the request's host"
end
