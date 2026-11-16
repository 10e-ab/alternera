defmodule AlterneraProxy.Pipelines.ApiDefinitions.Links do
  @moduledoc """
  Which pipelines handle an operation of an API definition: the matcher
  (`Pipelines.Matcher.matches?/2`, what live traffic runs) on a made-up
  request for it, against a list of pipelines in evaluation order (the
  stored ones, or the released ones, `Pipelines.Releases.served/2`).

  The request goes to the definition's first host (an exact one if it has
  one; for `*.suffix` a name below the suffix,
  `SiteUpstream.probe_host/1`), with the operation's method and its path,
  each `{name}` filled with `sample` (a template matches any one segment),
  no headers, no query and no body, from `127.0.0.1`. The chain is every
  pipeline that matches it, in order, up to the first that ends the
  matched set (an Upstream or its own steps); the endpoint is the chain's
  last pipeline, the one whose Implementation decides the response.

  A link is **one-to-one** when the endpoint matches that operation alone:
  one method, the operation's, a `template` path condition of the same
  shape as the operation's path (parameter names aside), and no other
  condition (a header, a query, a caller, a body, a negated one). Any other
  endpoint *covers* the operation, with the reasons. No chain at all is
  *not implemented*.

  A condition that reads the body, a header or the client sees the made-up
  request as it is; a pipeline matched on those is not in the chain, which
  is what the definition can say about it.
  """

  alias AlterneraProxy.Matching.PathTemplate
  alias AlterneraProxy.Pipelines.ApiDefinitions.Contract
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Matcher
  alias AlterneraProxy.Pipelines.SiteUpstream

  @sample "sample"

  @type link ::
          %{
            chain: [map()],
            endpoint: map() | nil,
            kind: :one_to_one | :covered | :not_implemented,
            reasons: [String.t()]
          }

  @doc "The host the made-up requests go to: an exact host first, else a probe of a suffix."
  @spec request_host([String.t()]) :: String.t() | nil
  def request_host([]), do: nil

  def request_host(hosts) do
    exact = Enum.find(hosts, &(not String.starts_with?(&1, "*.")))
    SiteUpstream.probe_host(exact || hd(hosts))
  end

  @doc """
  The link of `operation` (`Operations.t()`) on `host` against
  `pipelines`, in evaluation order. `contracts` is `%{pipeline id =>
  Contract.t()}`, read once per report.
  """
  @spec link(map(), String.t() | nil, [map()], %{String.t() => Contract.t()}, String.t()) ::
          link()
  def link(_operation, nil, _pipelines, _contracts, _tenant_id),
    do: %{
      chain: [],
      endpoint: nil,
      kind: :not_implemented,
      reasons: ["the definition has no hosts"]
    }

  def link(operation, host, pipelines, contracts, tenant_id) do
    request = request(operation, host, tenant_id)
    chain = chain(pipelines, request)

    case List.last(chain) do
      nil ->
        %{chain: [], endpoint: nil, kind: :not_implemented, reasons: []}

      endpoint ->
        reasons = covered_reasons(operation, Map.fetch!(contracts, endpoint.id))
        kind = if reasons == [], do: :one_to_one, else: :covered
        %{chain: chain, endpoint: endpoint, kind: kind, reasons: reasons}
    end
  end

  @doc "The made-up request for `operation` on `host`."
  @spec request(map(), String.t(), String.t()) :: map()
  def request(operation, host, tenant_id) do
    path = sample_path(operation.path)

    %{
      method: operation.method,
      url: "https://" <> host <> path,
      headers: %{"host" => host},
      path: path,
      host: host,
      scheme: "https",
      query_string: "",
      client_ip: "127.0.0.1",
      tenant_id: tenant_id,
      request_id: "api-definition-link",
      pipeline_dry_run: true
    }
  end

  @doc "`path` with every `{name}` segment as `sample`."
  @spec sample_path(String.t()) :: String.t()
  def sample_path(path),
    do: Regex.replace(~r/\{[^}\/]+\}/, path, @sample)

  defp chain(pipelines, request) do
    Enum.reduce_while(pipelines, [], fn pipeline, chain ->
      if Matcher.matches?(pipeline, request) do
        chain = [pipeline | chain]
        if Flow.pivot_kind(pipeline) == :continue, do: {:cont, chain}, else: {:halt, chain}
      else
        {:cont, chain}
      end
    end)
    |> Enum.reverse()
  end

  defp covered_reasons(operation, contract) do
    [
      method_reason(operation, contract.methods),
      path_reason(operation, contract.template),
      other_reason(contract.other_conditions)
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp method_reason(_operation, nil), do: "it matches every method"
  defp method_reason(_operation, []), do: "it matches every method"

  defp method_reason(%{method: method}, [method]), do: nil

  defp method_reason(_operation, methods),
    do: "it matches the methods #{Enum.join(methods, ", ")}"

  defp path_reason(_operation, nil), do: "it has no path template or exact path"

  defp path_reason(%{path: path}, template) do
    if shape(path) == shape(template),
      do: nil,
      else: "its path template #{template} matches other paths too"
  end

  defp other_reason([]), do: nil

  defp other_reason(types),
    do: "it picks requests by conditions a definition cannot express (#{Enum.join(types, ", ")})"

  @doc "A path with its parameters' names left out, to compare two paths' shapes."
  @spec shape(String.t()) :: [String.t() | :param] | nil
  def shape(path) do
    case PathTemplate.parse(path) do
      {:ok, segments} ->
        Enum.map(segments, fn
          {:literal, literal} -> literal
          {:param, _name} -> :param
        end)

      {:error, _message} ->
        nil
    end
  end
end
