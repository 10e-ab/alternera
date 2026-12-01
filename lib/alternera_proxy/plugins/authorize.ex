defmodule AlterneraProxy.Plugins.Authorize do
  @moduledoc """
  Sends the request with the token of the tenant's auth profile for the
  host it goes to (on a reverse site, the site's upstream, which the door
  puts on the request as `upstream_url`): the profile a replay to that URL
  would use. It is written as `call/3`, with `exchange: true`: it reads
  where the request goes (`upstream.url`) and the request's URL, and asks
  `Plugin.Provisional.Credentials`, which the proxy answers with the auth
  profile and its token (`Plugins.PluginHost.Credentials`: the profile
  matched as `Testing.AuthHostMatcher.match_url/2` does, the token from
  `Testing.AuthTokenCache`, fetched once and reused until it is about to
  expire). The token goes into the request's `Authorization` header,
  keeping the case of a header that is already there. A fetch is the
  step's `outbound_us`: the token service's time, not the proxy's, as a
  Request step's calls are.

  The step has no settings. A request no profile applies to, or one whose
  token cannot be fetched, fails the step with `auth_failed`, naming the
  profile or the URL and never the credentials, so the request is not sent
  without its token: the step's error policy, a try or On error decides
  what the client gets.

  A request to the profile's own token URL (scheme, host, port and path)
  goes on as it came, with no token fetched: it is the token request
  itself, most often the proxy's own fetch, which `Testing.AuthTokenFetcher`
  sends through the proxy. With the token endpoint on the API's host, as
  Keycloak's is, the fetch would otherwise meet this step and wait for
  itself, and a Bearer token would replace the Basic credentials a profile
  may send there. Its summary says `token_request: true`.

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

  use AlterneraProxy.Plugin,
    id: "authorize",
    docs: "authorize/docs/user.md",
    name: "Authorize",
    description:
      "Sends the request with the token of the tenant's auth profile for the host it goes to, the profile a replay to that URL would use, in its Authorization header, and once more with a new token when the upstream answers 401; fails with auth_failed when no profile applies or its token cannot be fetched.",
    feature: :auth_profiles,
    exchange: true

  alias AlterneraProxy.Plugin.Inputs
  alias AlterneraProxy.Plugin.Provisional.Credentials

  # Where the request goes, and the request's own URL (the token request
  # check), as it stands at the step.
  @target %{in: :upstream, name: "url"}
  @url_parts for part <- ~w(scheme host port path), do: %{in: :url, name: part}
  # The lower-case form written out (`Location.header/2`), so no call
  # lower-cases the name.
  @header %{in: :request_headers, name: "Authorization", lower: "authorization"}

  # The token goes with the request the proxy sends upstream.
  @impl true
  def sides, do: [:request]

  @impl true
  def init(settings) when settings == %{}, do: {:ok, %{}}

  def init(settings) when is_map(settings),
    do: {:error, ["Authorize takes no settings: the host the request goes to picks the profile"]}

  def init(_settings), do: {:error, ["Authorize settings must be an object"]}

  # It has no settings, so the schema says nothing: it reads where the
  # request goes and writes its Authorization header.
  @impl true
  def signature(_settings, derived) do
    reads = for location <- [@target | @url_parts], do: %{location: location, at: []}

    %{
      derived
      | reads: derived.reads ++ reads,
        writes: derived.writes ++ [%{location: @header, at: []}]
    }
  end

  @impl true
  # A request with no tenant has no profiles to pick from; it says so rather
  # than reporting that none applies.
  def call(inputs, _opts, context) do
    case Map.get(context, :tenant_id) do
      nil ->
        {:error, "auth_failed", "the request belongs to no tenant, so no auth profile applies"}

      _tenant_id ->
        authorize(inputs, context)
    end
  end

  defp authorize(inputs, context) do
    case Credentials.authorization(context, read(inputs, @target), request_url(inputs)) do
      {:token_request, profile} ->
        {:ok, [], %{auth_profile: profile, token_request: true}}

      {:ok, %{value: value, profile: profile, directives: directives, outbound_us: outbound_us}} ->
        # The header is redacted in the recording whether or not the
        # tenant redacts; the renewal is the host's.
        {:ok, [{@header, value}], with_outbound(%{auth_profile: profile}, outbound_us),
         %{directives: Map.put(directives, :redact_headers, [@header.name])}}

      {:error, message} ->
        {:error, "auth_failed", message}

      {:error, message, outbound_us} ->
        {:error, "auth_failed", message, %{outbound_us: outbound_us}}
    end
  end

  defp with_outbound(summary, 0), do: summary
  defp with_outbound(summary, outbound_us), do: Map.put(summary, :outbound_us, outbound_us)

  # The request's own URL as it stands at the step, scheme, host, port and
  # path: the token request goes out through the forward door, where the
  # request carries them.
  defp request_url(inputs) do
    case Enum.map(@url_parts, &read(inputs, &1)) do
      [scheme, host, port, path]
      when is_binary(scheme) and is_binary(host) and is_integer(port) ->
        # The host alone (`url.host`); an IPv6 address goes in brackets.
        host = if String.contains?(host, ":"), do: "[#{host}]", else: host
        "#{scheme}://#{host}:#{port}#{path || "/"}"

      _other ->
        nil
    end
  end

  defp read(inputs, location) do
    case Inputs.read(inputs, location) do
      {:ok, value} -> value
      _missing -> nil
    end
  end

  @impl true
  def editor, do: {:builtin, :authorize}

  @impl true
  def settings_schema, do: []

  @impl true
  def describe(_settings), do: "Authorization from the auth profile for the request's host"

  @impl true
  def raises(_settings), do: ["auth_failed"]
end
