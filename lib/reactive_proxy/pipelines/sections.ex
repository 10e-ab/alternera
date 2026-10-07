defmodule ReactiveProxy.Pipelines.Sections do
  @moduledoc """
  A pipeline's three sections: `on_request`, `on_response` and
  `on_error`, each a list of nodes (`Pipelines.Node`). The section a step
  sits in is its phase, so a step's settings carry no `direction`: the
  runner injects it from the section (`Pipelines.Runner.prepare/2`).

  `split_flat/2` turns the flat step list pipelines had before sections
  into sections by each step's stored `direction`, keeping their order;
  the data migration, the import of an older export and
  `Runner.prepare/2` (given a list) share it, so the three agree.
  """

  @sections [:on_request, :on_response, :on_error]
  @section_names Enum.map(@sections, &Atom.to_string/1)

  @type t :: %{required(String.t()) => [map()]}

  @doc "The section keys, as atoms."
  @spec keys() :: [atom()]
  def keys, do: @sections

  @doc "The section keys, as stored."
  @spec names() :: [String.t()]
  def names, do: @section_names

  @doc """
  The direction a section's steps run in: `\"request\"` for `on_request`,
  `\"response\"` for `on_response`; nil for `on_error`, whose steps take
  the phase of the error they handle.
  """
  @spec direction(atom() | String.t()) :: String.t() | nil
  def direction(section) when section in [:on_request, "on_request"], do: "request"
  def direction(section) when section in [:on_response, "on_response"], do: "response"
  def direction(_section), do: nil

  @doc """
  Splits a flat step list into sections by each step's
  `settings.direction`: `\"response\"` goes to `on_response`, everything
  else (Configuration, a step with no direction) to `on_request`, in
  stored order. Each moved step loses `settings.direction`.

  Options:

    * `:continue` — `true` marks every moved step `\"on_error\" =>
      \"continue\"`, so a step stored before error policies existed keeps
      its effect (a failure is recorded and the exchange goes on).
  """
  @spec split_flat([map()] | nil, keyword()) :: t()
  def split_flat(steps, opts \\ [])
  def split_flat(nil, opts), do: split_flat([], opts)

  def split_flat(steps, opts) when is_list(steps) do
    continue? = Keyword.get(opts, :continue, false)

    {request, response} =
      Enum.split_with(steps, fn step -> step_direction(step) != "response" end)

    %{
      "on_request" => Enum.map(request, &strip(&1, continue?)),
      "on_response" => Enum.map(response, &strip(&1, continue?)),
      "on_error" => []
    }
  end

  @doc """
  Puts sections back into one flat list, each step's `direction` taken
  from its section: `on_request` then `on_response`. Containers cannot be
  expressed in a flat list: their plugin steps are kept in walk order and
  the containers dropped. `on_error` is dropped. Returns the list and the
  ids of the containers dropped (for the caller to log).
  """
  @spec flatten(map()) :: {[map()], [String.t()]}
  def flatten(sections) when is_map(sections) do
    {request, dropped_request} = flatten_section(get(sections, :on_request), "request")
    {response, dropped_response} = flatten_section(get(sections, :on_response), "response")
    {request ++ response, dropped_request ++ dropped_response}
  end

  defp flatten_section(nodes, direction) do
    pairs = ReactiveProxy.Pipelines.Node.flatten(List.wrap(nodes), "")

    {steps, dropped} =
      Enum.split_with(pairs, fn {node, _path} ->
        ReactiveProxy.Pipelines.Node.type(node) == :step
      end)

    steps =
      Enum.map(steps, fn {step, _path} ->
        settings = Map.get(step, "settings") || %{}

        step
        |> Map.put("settings", Map.put(settings, "direction", direction))
        |> Map.delete("on_error")
        |> Map.delete("timeout_ms")
      end)

    {steps, Enum.map(dropped, fn {node, _path} -> ReactiveProxy.Pipelines.Node.id(node) end)}
  end

  @doc """
  A section's list from a pipeline or a map of sections, atom or string
  keys; `[]` when absent.
  """
  @spec get(map(), atom()) :: [map()]
  def get(map, section) when is_map(map) and section in @sections do
    case Map.get(map, section, Map.get(map, Atom.to_string(section))) do
      list when is_list(list) -> list
      _none -> []
    end
  end

  @doc "Whether a map carries sections (any of the three keys)."
  @spec sections?(map()) :: boolean()
  def sections?(map) when is_map(map),
    do: Enum.any?(@sections, &(Map.has_key?(map, &1) or Map.has_key?(map, Atom.to_string(&1))))

  def sections?(_other), do: false

  defp step_direction(%{} = step) do
    settings = Map.get(step, "settings", Map.get(step, :settings)) || %{}
    Map.get(settings, "direction", Map.get(settings, :direction))
  end

  defp step_direction(_step), do: nil

  defp strip(%{} = step, continue?) do
    step = stringify_keys(step)
    settings = Map.get(step, "settings") || %{}
    step = Map.put(step, "settings", Map.drop(settings, ["direction", :direction]))
    if continue?, do: Map.put(step, "on_error", "continue"), else: step
  end

  defp strip(other, _continue?), do: other

  defp stringify_keys(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
end
