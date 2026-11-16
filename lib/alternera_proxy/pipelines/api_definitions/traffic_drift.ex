defmodule AlterneraProxy.Pipelines.ApiDefinitions.TrafficDrift do
  @moduledoc """
  The drift report's traffic check: the recorded requests to a
  definition's hosts (`Traffic.samples/4`, the last `Traffic.window_days/0`
  days, at most `Traffic.limit/0`), each matched to an operation of the
  document the report's side reads (`Drift.side_document/2`), compiled
  with its registry schemas (`Compile.compile/2`). Read on demand only.

  A request's path, less the base path (one outside it is counted and
  left out), is matched against each operation's path template; among the
  templates that match, the one with fewest parameters wins, as OpenAPI's
  concrete paths win over templated ones, and the method picks the
  operation (a `HEAD` without one is checked as its `GET`). Per operation
  with traffic, the report gives:

    * `statuses`: the statuses answered that the operation does not list
      (by code, by its `2XX` range or under `default`), with how often;
    * `request_body` and `response_body`: how many JSON bodies were checked
      against the schema their content gives, how many it refused, and
      the first refusal's errors (`JsonSchema.summary/2`: where and what
      the schema asked, never the value); `skipped` counts the bodies
      that could not be checked (cut, unreadable or not JSON). An error at
      a place whose recorded value was masked to a token is not counted:
      the token says nothing of the value's type;
    * `query_names`: query parameter names seen that the operation does
      not declare, as information, not drift.

  The requests that match no operation are grouped by method and an
  inferred path template (`PathInference.templates/1`), with how many.
  Headers are not checked.
  """

  require Logger

  alias AlterneraProxy.MaskToken
  alias AlterneraProxy.Matching.PathTemplate
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.BasePath
  alias AlterneraProxy.Pipelines.ApiDefinitions.Compile
  alias AlterneraProxy.Pipelines.ApiDefinitions.Drift
  alias AlterneraProxy.Pipelines.ApiDefinitions.PathInference
  alias AlterneraProxy.Pipelines.ApiDefinitions.Traffic
  alias AlterneraProxy.Pipelines.SchemaRegistry
  alias AlterneraProxy.Plugin.Provisional.JsonSchema

  @type body_check :: %{
          checked: non_neg_integer(),
          failed: non_neg_integer(),
          first_error: String.t() | nil,
          skipped: non_neg_integer()
        }

  @type operation :: %{
          key: String.t(),
          method: String.t(),
          path: String.t(),
          requests: pos_integer(),
          statuses: [{integer(), pos_integer()}],
          request_body: body_check(),
          response_body: body_check(),
          query_names: [String.t()],
          drift?: boolean()
        }

  @type t :: %{
          read: non_neg_integer(),
          window_days: pos_integer(),
          limit: pos_integer(),
          outside_base: non_neg_integer(),
          operations: [operation()],
          unmatched: [%{method: String.t(), path: String.t(), requests: pos_integer()}],
          without_traffic: [String.t()]
        }

  @doc """
  The traffic check of `definition` on `side` (`:saved` or `:live`), read
  as `actor`: `{:ok, report}` or `{:error, message}` (logged).
  """
  @spec report(map(), term(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def report(definition, actor, opts \\ []) do
    side = Keyword.get(opts, :side, :saved)
    tenant_id = definition.tenant_id

    with {:ok, hosts} <- hosts(definition),
         {:ok, compiled} <- compiled(definition, side),
         {:ok, samples} <- Traffic.samples(tenant_id, hosts, actor, opts) do
      {:ok, build(compiled, samples, Keyword.get(opts, :limit, Traffic.limit()))}
    end
  end

  defp hosts(definition) do
    case ApiDefinitions.hosts(definition) do
      {:ok, hosts} -> {:ok, hosts}
      :error -> {:error, "The hosts of its reverse site could not be read"}
    end
  end

  defp compiled(definition, side) do
    {:ok, document, revision, base_path} = Drift.side_document(definition, side)
    source = if side == :live, do: :live, else: :newest

    if is_map(document) do
      %{name: definition.name, revision: revision, base_path: base_path, document: document}
      |> Compile.compile(SchemaRegistry.lookup(definition.tenant_id, source))
      |> case do
        {:ok, compiled} ->
          {:ok, compiled}

        {:error, reason} ->
          Logger.warning(
            "No traffic check of API definition #{definition.id} (#{side}): #{reason}"
          )

          {:error, "The definition could not be read for checking: #{reason}"}
      end
    else
      {:ok, %{"base_path" => nil, "operations" => []}}
    end
  end

  # ---- The report -------------------------------------------------------------

  defp build(compiled, samples, limit) do
    base = compiled["base_path"]
    operations = compiled["operations"]

    {outside, inside} =
      Enum.reduce(samples, {0, []}, fn sample, {outside, inside} ->
        case BasePath.strip(base, sample.path) do
          {:ok, path} -> {outside, [%{sample | path: path} | inside]}
          :outside -> {outside + 1, inside}
        end
      end)

    {matched, unmatched} =
      inside
      |> Enum.reverse()
      |> Enum.map(&{find(operations, &1), &1})
      |> Enum.split_with(fn {operation, _sample} -> operation end)

    checked =
      matched
      |> Enum.group_by(fn {operation, _} -> operation end, &elem(&1, 1))
      |> Enum.map(fn {operation, samples} -> check(operation, samples) end)
      |> Enum.sort_by(&{&1.path, &1.method})

    seen = MapSet.new(checked, & &1.key)

    %{
      read: length(samples),
      window_days: Traffic.window_days(),
      limit: limit,
      outside_base: outside,
      operations: checked,
      unmatched: unmatched(Enum.map(unmatched, &elem(&1, 1))),
      without_traffic:
        operations
        |> Enum.map(&key/1)
        |> Enum.reject(&MapSet.member?(seen, &1))
    }
  end

  defp key(operation), do: operation["method"] <> " " <> operation["path"]

  @doc false
  # The operation of `operations` (compiled) `sample` is for, or nil.
  def find(operations, %{method: method, path: path}) do
    at_path =
      operations
      |> Enum.filter(&(PathTemplate.match(trim(path), &1["path"]) != :no_match))
      |> Enum.group_by(&param_count(&1["path"]))
      |> Enum.min_by(&elem(&1, 0), fn -> {0, []} end)
      |> elem(1)

    Enum.find(at_path, &(&1["method"] == method)) ||
      if(method == "HEAD", do: Enum.find(at_path, &(&1["method"] == "GET")))
  end

  defp trim("/"), do: "/"
  defp trim(path), do: String.trim_trailing(path, "/")

  defp param_count(template), do: length(Regex.scan(~r/\{[^}]*\}/, template))

  defp check(operation, samples) do
    responses = operation["responses"] || %{}
    declared_query = for %{"in" => "query", "name" => name} <- operation["parameters"], do: name

    statuses =
      samples
      |> Enum.map(& &1.status)
      |> Enum.reject(&(is_nil(&1) or listed?(responses, &1)))
      |> Enum.frequencies()
      |> Enum.sort()

    request_schema = json_schema(operation["request_body"])

    request_body =
      samples
      |> Enum.map(&{request_schema, &1.request})
      |> body_check()

    response_body =
      samples
      |> Enum.map(&{json_schema(response(responses, &1.status)), &1.response})
      |> body_check()

    query_names =
      samples
      |> Enum.flat_map(& &1.query_names)
      |> Enum.uniq()
      |> Enum.reject(&(&1 in declared_query))
      |> Enum.sort()

    %{
      key: key(operation),
      method: operation["method"],
      path: operation["path"],
      requests: length(samples),
      statuses: statuses,
      request_body: request_body,
      response_body: response_body,
      query_names: query_names,
      drift?: statuses != [] or request_body.failed > 0 or response_body.failed > 0
    }
  end

  defp listed?(responses, status), do: response(responses, status) != nil

  defp response(_responses, nil), do: nil

  defp response(responses, status) do
    responses[Integer.to_string(status)] || responses["#{div(status, 100)}XX"] ||
      responses["#{div(status, 100)}xx"] || responses["default"]
  end

  # The schema of a body's JSON content: `application/json`, else the first
  # `+json` type, else nil (not checked).
  defp json_schema(%{"content" => %{} = content}) do
    case Map.fetch(content, "application/json") do
      {:ok, schema} ->
        schema

      :error ->
        content
        |> Enum.sort()
        |> Enum.find_value(fn {type, schema} ->
          if String.ends_with?(String.downcase(type), "+json"), do: schema
        end)
    end
  end

  defp json_schema(_body), do: nil

  defp body_check(pairs) do
    Enum.reduce(pairs, %{checked: 0, failed: 0, first_error: nil, skipped: 0}, fn
      {nil, _body}, acc ->
        acc

      {_schema, :none}, acc ->
        acc

      {schema, {:json, value}}, acc ->
        case errors(schema, value) do
          [] ->
            %{acc | checked: acc.checked + 1}

          errors ->
            %{
              acc
              | checked: acc.checked + 1,
                failed: acc.failed + 1,
                first_error: acc.first_error || JsonSchema.summary(errors, 3)
            }
        end

      {_schema, _cut_or_unreadable}, acc ->
        %{acc | skipped: acc.skipped + 1}
    end)
  end

  defp errors(schema, value) do
    case JsonSchema.run(schema, value) do
      :ok ->
        []

      {:error, errors} ->
        Enum.reject(errors, &masked?(value, &1.path))

      {:invalid_schema, reason} ->
        Logger.warning("A schema of an API definition does not build: #{reason}")
        [%{path: "$", message: "the schema does not build: #{reason}"}]
    end
  end

  # Whether the value at `path` (`$.a[1].b`) is a mask token. A path that
  # does not resolve is not.
  defp masked?(value, path) do
    path
    |> String.trim_leading("$")
    |> then(&Regex.scan(~r/\.([^.\[]+)|\[(\d+)\]/, &1))
    |> Enum.reduce_while(value, fn
      [_, name], %{} = map -> step(Map.fetch(map, name))
      [_, "", index], list when is_list(list) -> step(Enum.fetch(list, String.to_integer(index)))
      _part, _value -> {:halt, :none}
    end)
    |> MaskToken.token?()
  end

  defp step({:ok, value}), do: {:cont, value}
  defp step(:error), do: {:halt, :none}

  defp unmatched(samples) do
    templates = samples |> Enum.map(&trim(&1.path)) |> PathInference.templates()

    samples
    |> Enum.frequencies_by(&{&1.method, Map.fetch!(templates, trim(&1.path))})
    |> Enum.map(fn {{method, path}, count} -> %{method: method, path: path, requests: count} end)
    |> Enum.sort_by(&{-&1.requests, &1.path, &1.method})
  end
end
