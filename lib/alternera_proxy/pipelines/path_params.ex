defmodule AlterneraProxy.Pipelines.PathParams do
  @moduledoc """
  The values a pipeline's path template matched (spec 056 S3, FR-051).

  A pipeline has at most one template condition (`Changes.ValidateConditions`).
  When the pipeline is applied (`Pipelines.Runner.cascade_step/2`) the runner
  extracts its values with the matcher's own parser
  (`Matching.PathTemplate.match/2`), percent-decoded, and keeps them per
  pipeline: `ex.path_params[pipeline_id]` (decision D2). While a pipeline's
  steps run, its own values ride on the request as `:path_params`, the way
  its variables ride as `:pipeline_vars`, so a template (`${path.id}`,
  `Proxy.HttpUtils`), the location `{"in": "path", "name": "id"}`
  (`Plugins.Location`) and Lua's `req.path_params` read them. A called
  pipeline does not inherit its caller's.

  `${path}` stays the whole request path (D1).
  """

  alias AlterneraProxy.Matching.PathTemplate
  alias AlterneraProxy.Pipelines.Matcher

  @reference ~r/\$\{path\.([^}]*)\}/

  @doc "Whether `condition` is a path condition with the `template` operator."
  @spec template_condition?(term()) :: boolean()
  def template_condition?(%{"type" => "path", "operator" => "template"}), do: true
  def template_condition?(%{type: "path", operator: "template"}), do: true
  def template_condition?(_condition), do: false

  @doc """
  The template whose values a pipeline with `conditions` reads: its
  enabled, not negated template condition's pattern, or nil. A negated
  template matches exactly the paths it does not fit, so it names nothing.
  """
  @spec template(term()) :: String.t() | nil
  def template(conditions) when is_list(conditions) do
    Enum.find_value(conditions, fn condition ->
      if template_condition?(condition) and enabled?(condition) and
           not Matcher.negated?(condition) do
        case Map.get(condition, "pattern") || Map.get(condition, "value") do
          pattern when is_binary(pattern) -> pattern
          _other -> nil
        end
      end
    end)
  end

  # A mock's or spy's conditions are a map of position to condition
  # (`Testing.Test`): the same, in key order.
  def template(conditions) when is_map(conditions) and not is_struct(conditions),
    do: conditions |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> template()

  def template(_conditions), do: nil

  @doc """
  The template of a pipeline as the runner holds it: `:path_template`,
  which a compiled module embeds, else the template of its `:conditions`.
  """
  @spec pipeline_template(map()) :: String.t() | nil
  def pipeline_template(pipeline) when is_map(pipeline) do
    case Map.fetch(pipeline, :path_template) do
      {:ok, template} -> template
      :error -> template(Map.get(pipeline, :conditions))
    end
  end

  @doc "The parameter names the template of `conditions` declares."
  @spec names(term()) :: [String.t()]
  def names(conditions) do
    case template(conditions) do
      nil -> []
      template -> PathTemplate.names(template)
    end
  end

  @doc """
  The values `pipeline`'s template matched in `path`, or `%{}` when it has
  no template (or, for a pipeline applied without its match, the path does
  not fit).
  """
  @spec extract(map(), term()) :: %{String.t() => String.t()}
  def extract(pipeline, path) do
    with template when is_binary(template) <- pipeline_template(pipeline),
         {:ok, params} <- PathTemplate.match(path || "/", template) do
      params
    else
      _none -> %{}
    end
  end

  @doc """
  The parameter names `value` references, at any depth: `${path.<name>}`
  in a text, and `%{"in" => "path", "name" => name}` as a location.
  """
  @spec references(term()) :: [String.t()]
  def references(value), do: value |> collect([]) |> Enum.reverse() |> Enum.uniq()

  defp collect(text, acc) when is_binary(text) do
    if String.contains?(text, "${path.") do
      Enum.reduce(Regex.scan(@reference, text), acc, fn [_whole, name], acc -> [name | acc] end)
    else
      acc
    end
  end

  defp collect(%{"in" => "path"} = location, acc) do
    case Map.get(location, "name") do
      name when is_binary(name) -> [name | acc]
      _other -> acc
    end
  end

  defp collect(map, acc) when is_map(map),
    do: Enum.reduce(map, acc, fn {_key, value}, acc -> collect(value, acc) end)

  defp collect(list, acc) when is_list(list), do: Enum.reduce(list, acc, &collect/2)
  defp collect(_other, acc), do: acc

  defp enabled?(condition), do: Map.get(condition, "enabled", true) not in [false, nil]
end
