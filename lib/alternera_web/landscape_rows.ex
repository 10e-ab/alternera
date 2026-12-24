defmodule AlterneraWeb.LandscapeRows do
  @moduledoc """
  The rows a page takes from its flow and data dialogs
  (`RequestLive.Components.add_flow_modal/1`, `add_data_modal/1`), for
  the two pages that hold a landscape: a request and a spec.

  `added_flow/2` turns the flow form into a flow row (its pipeline's name
  into the pipeline's id); `put_row/3` puts a row into a list, at the end
  or in the place of the one the form names; `merge_row/2` is what an
  edited row becomes.
  """

  require Logger

  # The keys the flow dialog shows: an edited flow keeps every other key.
  @flow_form_keys ~w(starts_when name does from comes_through goes_through to pipeline_id no_caller)

  @doc """
  A flow from a form: its own keys, trimmed, blanks left out; `from` and
  `to` hold one system each from the form, as a list of one, or "none"
  (Alternera itself), an empty list. A `from` of "unknown" (no known
  caller) is the flow's `no_caller` mark.
  """
  @spec flow_params(map()) :: map()
  def flow_params(flow) do
    for key <- ~w(starts_when name does from comes_through goes_through to pipeline_id),
        value = String.trim(flow[key] || ""),
        value != "",
        reduce: %{} do
      acc -> put_flow_value(acc, key, value)
    end
  end

  # `from` "unknown" marks the flow as having no known caller; any other
  # start takes the mark off.
  defp put_flow_value(flow, "from", "unknown"),
    do: flow |> Map.put("from", []) |> Map.put("no_caller", "true")

  defp put_flow_value(flow, "from", value),
    do: flow |> Map.delete("no_caller") |> Map.put("from", flow_value("from", value))

  defp put_flow_value(flow, key, value), do: Map.put(flow, key, flow_value(key, value))

  defp flow_value(key, "none") when key in ~w(from to), do: []
  defp flow_value(key, value) when key in ~w(from to), do: String.split(value, ",", trim: true)
  defp flow_value(_key, value), do: value

  @doc """
  A row from a modal: added at the end, or, when the form says which
  (`"index"`), put in that row's place (`merge_row/2`).
  """
  @spec put_row([map()], map(), map()) :: [map()]
  def put_row(rows, row, %{"index" => index}) do
    case row_at(rows, index) do
      {at, old} ->
        List.replace_at(rows, at, merge_row(old, row))

      nil ->
        Logger.warning("Landscape rows: an edit named no row: #{inspect(index)}")
        rows ++ [row]
    end
  end

  def put_row(rows, row, _params), do: rows ++ [row]

  @doc "The row the form's `index` names, as `{index, row}`, or nil."
  @spec row_at([map()], term()) :: {non_neg_integer(), map()} | nil
  def row_at(rows, index) when is_binary(index) do
    with {at, ""} when at >= 0 <- Integer.parse(index), %{} = row <- Enum.at(rows, at) do
      {at, row}
    else
      _ -> nil
    end
  end

  def row_at(_rows, _index), do: nil

  @doc """
  An edited row. A flow keeps the keys the form does not show; the ones it
  shows are as the form has them, a field left empty taking its key out.
  A data row is the form's, with the id the row had.
  """
  @spec merge_row(map(), map()) :: map()
  def merge_row(old, %{"name" => _} = flow),
    do: old |> Map.drop(@flow_form_keys) |> Map.merge(flow)

  def merge_row(old, row), do: old |> Map.take(["id"]) |> Map.merge(row)

  @doc """
  A flow's fields from the form, its pipeline's name turned into the
  pipeline's id (`pipelines` are `{id, name}`).
  """
  @spec added_flow(map(), [{String.t(), String.t()}]) :: {:ok, map()} | {:error, String.t()}
  def added_flow(flow, pipelines) do
    case pipeline_id(flow["pipeline_id"] || "", pipelines) do
      {:ok, id} ->
        {:ok, flow_params(Map.put(flow, "pipeline_id", id))}

      :unknown ->
        {:error, "No pipeline is named #{String.trim(flow["pipeline_id"])}."}
    end
  end

  @doc "A pipeline by its name (or its id): `\"\"` for none."
  @spec pipeline_id(String.t(), [{String.t(), String.t()}]) :: {:ok, String.t()} | :unknown
  def pipeline_id(value, pipelines) do
    value = String.trim(value)

    cond do
      value == "" ->
        {:ok, ""}

      found = Enum.find(pipelines, fn {id, name} -> name == value or id == value end) ->
        {:ok, elem(found, 0)}

      true ->
        :unknown
    end
  end
end
