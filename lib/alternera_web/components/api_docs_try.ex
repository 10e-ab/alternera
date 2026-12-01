defmodule AlterneraWeb.Components.ApiDocsTry do
  @moduledoc """
  Try it out in the API docs (`Components.ApiDocsPanel`).
  The browser cannot send the request itself: the API's hosts are reached
  through the proxy, and a page on the app's origin calling them would be a
  cross-origin request they do not allow. So Swagger UI's fetch is handed
  to the `ApiDocs` hook (`assets/js/api_docs.js`), which pushes the request
  to the panel, and the panel sends it as an example's Try does
  (`Proxy.ReplayExecutor` in `:proxy` mode: through the tenant's pipelines,
  recorded, by the reverse door for a reverse site's host).

  `request/3` turns what the hook sent into the replay's attributes, or
  refuses it: only an http or https URL on one of the definition's hosts
  (`Pipelines.Matcher.host_pattern_matches?/2`, wildcards included), so the
  form is not a way to send anywhere else, a known method, and string
  headers and body. It runs, as a Replay sent from a pipeline does, in
  the environment the reader picks (`environments/2`, Live for none);
  the panel starts on the first that follows saves, so a Try on a tenant
  under release control runs what is saved rather than what is live
  unless the reader picks otherwise. `reply/2` is what goes back to the
  hook: the status,
  the headers and the body, as text when it is UTF-8 and else base64.
  """

  require Logger

  alias Alternera.Licensing
  alias Alternera.Pipelines.Matcher
  alias Alternera.Pipelines.Releases
  alias Alternera.Proxy.ReplayExecutor
  alias Alternera.Testing.Environment
  alias AlterneraWeb.PipelinesLive.ReplayRequest

  @type reply :: %{required(:ref) => String.t(), optional(atom()) => term()}

  @doc """
  The replay attributes of a Try sent by the hook (`params`: `method`,
  `url`, `headers` as a map, `body` a string or nil) for a definition with
  `hosts` in `tenant_id`, or `{:error, message}` saying why it is not sent.
  `environment` is `{:chosen, id}` (nil for Live) when the reader had
  environments to pick from, and nil when there were none.
  """
  @spec request(map(), [String.t()], String.t(), {:chosen, String.t() | nil} | nil) ::
          {:ok, map()} | {:error, String.t()}
  def request(params, hosts, tenant_id, environment \\ nil) do
    with {:ok, method} <- method(params["method"]),
         {:ok, url, host} <- url(params["url"], hosts),
         {:ok, headers} <- headers(params["headers"]),
         {:ok, body} <- body(params["body"]) do
      {:ok,
       %{
         method: method,
         url: url,
         headers: headers,
         body: body,
         mode: :proxy,
         direction: ReplayRequest.direction(%{host_pattern: host}, tenant_id),
         tenant_id: tenant_id,
         record_exchange: true,
         trace_id: Uniq.UUID.uuid7()
       }
       |> put_environment(environment)}
    end
  end

  @doc """
  The environments of `tenant_id` a Try can run in, read as `actor`: the
  ones that run here (a remote one serves its requests on its own
  installation), `%{id, name, source}`. None without the environments
  licence, and then the panel draws no choice.
  """
  @spec environments(String.t(), term()) :: [map()]
  def environments(tenant_id, actor) do
    if Licensing.feature_enabled?(:environments) do
      case Environment.by_tenant(tenant_id, actor: actor, tenant: tenant_id) do
        {:ok, environments} ->
          for environment <- environments,
              environment.location != :remote,
              do: Map.take(environment, [:id, :name, :source])

        {:error, error} ->
          Logger.error(
            "[ApiDocsTry] Could not read the environments of tenant #{tenant_id}: " <>
              inspect(error)
          )

          []
      end
    else
      []
    end
  end

  @doc """
  The environment a Try starts in: the first of `environments` that
  follows saves, else Live (nil).
  """
  @spec default_environment([map()]) :: String.t() | nil
  def default_environment(environments) do
    Enum.find_value(environments, fn environment ->
      if environment.source == :saves, do: environment.id
    end)
  end

  @doc "What a Try in `tenant_id` runs in `environment_id` (nil for Live), as a sentence."
  @spec runs_what(String.t(), [map()], String.t() | nil) :: String.t()
  def runs_what(tenant_id, environments, environment_id) do
    case Enum.find(environments, &(&1.id == environment_id)) do
      %{source: :saves, name: name} ->
        "Try it out runs the saved pipelines, as #{name} follows saves."

      %{name: name} ->
        "Try it out runs what #{name} serves."

      nil ->
        if Releases.control?(tenant_id),
          do: "Try it out runs what is live.",
          else: "Try it out runs the saved pipelines."
    end
  end

  defp put_environment(attrs, {:chosen, _id} = chosen), do: Map.put(attrs, :environment, chosen)
  defp put_environment(attrs, nil), do: attrs

  defp method(method) when is_binary(method) do
    method = String.upcase(method)

    if method in ReplayExecutor.known_methods(),
      do: {:ok, method},
      else: {:error, "#{method} is not a method sent from here"}
  end

  defp method(_method), do: {:error, "the request has no method"}

  defp url(url, hosts) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) ->
        if Enum.any?(hosts, &Matcher.host_pattern_matches?(&1, host)),
          do: {:ok, url, host},
          else: {:error, "#{host} is not one of the definition's hosts"}

      _other ->
        {:error, "the URL needs an http or https host"}
    end
  end

  defp url(_url, _hosts), do: {:error, "the request has no URL"}

  defp headers(nil), do: {:ok, []}

  defp headers(headers) when is_map(headers) do
    if Enum.all?(headers, fn {name, value} -> is_binary(name) and is_binary(value) end),
      do: {:ok, Enum.map(headers, fn {name, value} -> {name, value} end)},
      else: {:error, "the headers are not all text"}
  end

  defp headers(_headers), do: {:error, "the headers are not all text"}

  defp body(nil), do: {:ok, nil}
  defp body(body) when is_binary(body), do: {:ok, body}
  defp body(_body), do: {:error, "only a text body is sent from here"}

  @doc """
  What the hook gets for the Try `ref`: the replay's response, or the
  message of a refusal or a failed send.
  """
  @spec reply(String.t(), {:ok, map()} | {:error, String.t()}) :: reply()
  def reply(ref, {:ok, %{status: status, headers: headers, body: body}}) do
    {body, encoding} =
      cond do
        body in [nil, ""] -> {"", "text"}
        String.valid?(body) -> {body, "text"}
        true -> {Base.encode64(body), "base64"}
      end

    %{
      ref: ref,
      status: status,
      headers: Enum.map(headers, fn {name, value} -> [name, value] end),
      body: body,
      encoding: encoding
    }
  end

  def reply(ref, {:error, message}) when is_binary(message), do: %{ref: ref, error: message}
end
