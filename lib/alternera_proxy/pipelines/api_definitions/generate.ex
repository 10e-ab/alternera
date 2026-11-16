defmodule AlterneraProxy.Pipelines.ApiDefinitions.Generate do
  @moduledoc """
  An OpenAPI 3.1 document written from the stored pipelines under a
  definition's hosts.

  Every pipeline under the hosts (`Drift.under?/2`), not private, with a
  `template` path condition and a method condition gives an operation per
  method. Each operation's facts are taken from the endpoint its link finds
  (`Links.link/5`), so a pipeline that a later one overrides gives what
  that one says, the same as the drift report reads them:

    * `operationId` the endpoint's name, `summary` its description;
    * a path parameter (`schema: {type: string}`) per template variable;
    * `requestBody` from the request contract's schema, `responses` from
      the response contract (a status per key of `schemas`, `default` for
      one `schema`, else a `default` with no content). Each schema is
      written as the step holds it, `registry:` references included, so the
      document is in the form a definition stores
      (`ApiDefinitions.OpenApi.merge/3` writes it out whole).

  With a base path, only the pipelines that can match a path under it
  count (`ApiDefinitions.BasePath.under?/2`), and each template is written
  without it (`BasePath.strip/2`), as OpenAPI paths after a `servers` url.

  A pipeline with no template or no method under the hosts, or a template
  outside the base path, is listed in `skipped` with the reason. Security is left out: a pipeline's access
  scopes name no OpenAPI security scheme.
  """

  alias AlterneraProxy.Pipelines.ApiDefinitions.BasePath
  alias AlterneraProxy.Pipelines.ApiDefinitions.Contract
  alias AlterneraProxy.Pipelines.ApiDefinitions.Drift
  alias AlterneraProxy.Pipelines.ApiDefinitions.Links
  alias AlterneraProxy.Pipelines.ApiDefinitions.Operations
  alias AlterneraProxy.Pipelines.Private

  @doc """
  `{document, skipped}` for a definition called `title` over `hosts`, from
  `pipelines` in evaluation order (`Releases.served/2`'s). `skipped` is
  `[%{id, name, reason}]`.
  """
  @spec document(String.t(), [String.t()], [map()], String.t(), String.t() | nil) ::
          {map(), [map()]}
  def document(title, hosts, pipelines, tenant_id, base_path \\ nil) do
    host = Links.request_host(hosts)
    contracts = Map.new(pipelines, &{&1.id, Contract.of(&1)})

    under =
      Enum.filter(
        pipelines,
        &(not Private.private?(&1) and Drift.under?(&1, hosts) and
            BasePath.under?(&1, base_path))
      )

    {operations, skipped} =
      Enum.reduce(under, {[], []}, fn pipeline, {operations, skipped} ->
        contract = Map.fetch!(contracts, pipeline.id)

        case shape(contract, base_path) do
          {:ok, methods, path} ->
            ops = for method <- methods, do: %{method: method, path: path}
            {operations ++ ops, skipped}

          {:skip, reason} ->
            {operations, [%{id: pipeline.id, name: pipeline.name, reason: reason} | skipped]}
        end
      end)

    paths =
      operations
      |> Enum.uniq()
      |> Enum.reduce(%{}, fn %{method: method, path: path} = operation, paths ->
        stub =
          Map.merge(operation, %{key: method <> " " <> path, path: BasePath.join(base_path, path)})

        case host && Links.link(stub, host, pipelines, contracts, tenant_id) do
          %{endpoint: %{} = endpoint} ->
            written = operation(Map.fetch!(contracts, endpoint.id))

            Map.update(
              paths,
              path,
              %{String.downcase(method) => written},
              &Map.put(&1, String.downcase(method), written)
            )

          _no_endpoint ->
            paths
        end
      end)

    document = %{
      "openapi" => "3.1.0",
      "info" => %{"title" => title, "version" => "1"},
      "paths" => paths
    }

    {document, Enum.reverse(skipped)}
  end

  @doc """
  The operations a pipeline's contract (`Contract.of/1`) gives under
  `base_path`: `{:ok, methods, path}`, the OpenAPI methods of its method
  condition and its template without the base path, or `{:skip, reason}`.
  """
  @spec shape(Contract.t(), String.t() | nil) ::
          {:ok, [String.t()], String.t()} | {:skip, String.t()}
  def shape(%{template: nil}, _base_path), do: {:skip, "it has no path template or exact path"}

  def shape(%{methods: methods}, _base_path) when methods in [nil, []],
    do: {:skip, "it has no method condition"}

  def shape(%{methods: methods, template: template}, base_path) do
    known = Enum.filter(methods, &(String.downcase(&1) in Operations.methods()))

    case {known, BasePath.strip(base_path, template)} do
      {[], _path} -> {:skip, "it names no OpenAPI method"}
      {_known, :outside} -> {:skip, "its path template #{template} is not under #{base_path}"}
      {known, {:ok, path}} -> {:ok, known, path}
    end
  end

  @doc "The OpenAPI operation object a pipeline's contract states (`Contract.of/1`)."
  @spec operation(Contract.t()) :: map()
  def operation(contract) do
    %{"operationId" => contract.name, "responses" => responses(contract.response)}
    |> put_present("summary", contract.description)
    |> put_present("parameters", parameters(contract.path_params))
    |> put_present("requestBody", request_body(contract.request))
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, _key, ""), do: map
  defp put_present(map, _key, []), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp parameters(names) do
    for name <- names,
        do: %{
          "name" => name,
          "in" => "path",
          "required" => true,
          "schema" => %{"type" => "string"}
        }
  end

  defp request_body({:contract, %{"by_status" => _}}), do: nil

  defp request_body({:contract, schema}),
    do: %{"required" => true, "content" => %{"application/json" => %{"schema" => schema}}}

  defp request_body(_side), do: nil

  defp responses({:contract, %{"by_status" => by_status}}) when map_size(by_status) > 0,
    do: Map.new(by_status, fn {status, schema} -> {status, json_response(status, schema)} end)

  defp responses({:contract, %{"by_status" => _empty}}), do: no_content()

  defp responses({:contract, schema}), do: %{"default" => json_response("default", schema)}
  defp responses(_side), do: no_content()

  defp no_content, do: %{"default" => %{"description" => "The response"}}

  defp json_response(status, schema) do
    %{
      "description" => if(status == "default", do: "The response", else: "Status #{status}"),
      "content" => %{"application/json" => %{"schema" => schema}}
    }
  end
end
