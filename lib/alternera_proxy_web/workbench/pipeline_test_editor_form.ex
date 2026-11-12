defmodule AlterneraProxyWeb.Workbench.PipelineTestEditorForm do
  @moduledoc """
  The pipeline test editor's draft changes (`Workbench.PipelineTestEditorItem`),
  as plain functions over the draft (`Testing.PipelineTestDraft`): what a
  tab's form posted, as the draft's rows; the lists Add and Remove act on;
  and the assertion builder's events on the expectations
  (`AssertionBuilder.Tree`).
  """

  alias AlterneraProxyWeb.Components.AssertionBuilder.Tree

  @doc """
  `draft` with `fun` applied to the list at `path`: keys, and
  `{:stub, key}` for an answer by its key (`row_list/2`).
  """
  @spec update_list(map(), list(), (list() -> list())) :: map()
  def update_list(draft, path, fun),
    do: update_in(draft, Enum.map(path, &access/1), &fun.(&1 || []))

  # A path step into the draft: a key, or a stub by its key.
  defp access({:stub, key}) do
    fn
      :get_and_update, stubs, next ->
        {gets, updated} =
          Enum.map_reduce(stubs || [], [], fn stub, acc ->
            if stub["key"] == key do
              {got, new} = next.(stub)
              {got, acc ++ [new]}
            else
              {nil, acc ++ [stub]}
            end
          end)

        {gets, updated}

      :get, stubs, next ->
        stubs |> List.wrap() |> Enum.find(&(&1["key"] == key)) |> next.()
    end
  end

  defp access(key) when is_binary(key), do: Access.key(key)

  @doc "The list `add_row`/`remove_row` name, as a path into the draft, and the row it adds; nil for none."
  def row_list("input_headers", _params), do: {["input", "headers"], ["", ""]}
  def row_list("call_inputs", _params), do: {["input", "inputs"], ["", ""]}
  def row_list("call_context", _params), do: {["input", "context"], ["", ""]}
  def row_list("labels", _params), do: {["labels"], ["", ""]}
  def row_list("ignored_headers", _params), do: {["ignored_headers"], ""}
  def row_list("ignored_paths", _params), do: {["ignored_paths"], ""}

  def row_list("seed", _params),
    do:
      {["store_seed"],
       %{"store" => "", "key" => "", "value" => "null", "age_ms" => 0, "ttl_ms" => nil}}

  def row_list("stub_headers", %{"stub" => key}) when is_binary(key),
    do: {["stubs", {:stub, key}, "response_headers"], ["", ""]}

  def row_list(_list, _params), do: nil

  @doc "`list` without the row at `index` as an event sends it."
  def delete_at(list, index) do
    case Tree.index(index) do
      {:ok, index} -> List.delete_at(list, index)
      :error -> list
    end
  end

  @doc "`list` with `item` at its end, unless it holds it already."
  def add_new(list, item), do: if(item in list, do: list, else: list ++ [item])

  @doc "An answer with what the Answers form posted for it."
  def answered(stub, posted) do
    stub
    |> Map.put("status_code", int(posted["status_code"]))
    |> Map.put("response_headers", pairs(posted["response_headers"]))
    |> then(fn stub ->
      if stub["binary"] in [true, "true"],
        do: stub,
        else: Map.put(stub, "response_text_body", posted["response_text_body"] || "")
    end)
  end

  @doc "A Store seed row as the form posted it."
  def seed_row(row) do
    %{
      "store" => row["store"] || "",
      "key" => row["key"] || "",
      "value" => row["value"] || "",
      "age_ms" => int(row["age_ms"]),
      "ttl_ms" => if(row["ttl_ms"] in [nil, ""], do: nil, else: int(row["ttl_ms"]))
    }
  end

  @doc ~S(Rows a form posts as `%{"0" => …, "1" => …}`, in their order.)
  def indexed(nil), do: []
  def indexed(rows) when is_list(rows), do: rows

  def indexed(%{} = rows) do
    rows
    |> Enum.flat_map(fn {index, row} ->
      case Tree.index(index) do
        {:ok, index} -> [{index, row}]
        :error -> []
      end
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  @doc "Header or label rows the form posted (`[i][name]`, `[i][value]`), as `[name, value]` pairs."
  def pairs(rows), do: rows |> indexed() |> Enum.map(&[&1["name"] || "", &1["value"] || ""])

  # A number as typed: the integer when it is one, else the text, which
  # the draft refuses or reads as it does (`PipelineTestDraft`).
  defp int(text) when is_binary(text) do
    case Integer.parse(String.trim(text)) do
      {int, ""} -> int
      _other -> text
    end
  end

  defp int(other), do: other

  @doc """
  An assertion builder event on the expectations `tree`: `{:ok, tree}`, or
  `:unhandled` for an event it is not, and `:error` for one whose path or
  index does not parse.
  """
  def expectations_event("add_assertion", %{"path" => path}, tree),
    do: {:ok, Tree.add_assertion(tree, path, Tree.new_assertion("status_code"))}

  def expectations_event("add_assertion_group", %{"path" => path}, tree),
    do: {:ok, Tree.add_group(tree, path)}

  def expectations_event("remove_assertion_group", %{"path" => path}, tree),
    do: {:ok, Tree.remove_group(tree, path)}

  def expectations_event("toggle_assertion_combinator", %{"path" => path}, tree),
    do: {:ok, Tree.toggle_combinator(tree, path)}

  def expectations_event("toggle_assertion_group_not", %{"path" => path}, tree),
    do: {:ok, Tree.toggle_group(tree, path, "not")}

  def expectations_event("toggle_assertion_group_enabled", %{"path" => path}, tree),
    do: {:ok, Tree.toggle_group(tree, path, "enabled")}

  def expectations_event("update_assertion_type", params, tree) do
    with {:ok, path, index, type} <- Tree.field(params, "assertion_type_") do
      {:ok, Tree.set_type(tree, path, index, type)}
    end
  end

  def expectations_event("update_assertion_operator", params, tree) do
    with {:ok, path, index, operator} <- Tree.field(params, "assertion_operator_") do
      {:ok, Tree.set_operator(tree, path, index, operator)}
    end
  end

  def expectations_event("update_assertion_value", %{"path" => path} = params, tree) do
    with {:ok, index} <- Tree.index(params["index"]) do
      {:ok, Tree.set_value(tree, path, index, params["value"], params)}
    end
  end

  def expectations_event("update_assertion_value", params, tree) do
    with {:ok, path, index, value} <- Tree.field(params, "assertion_value_") do
      {:ok, Tree.set_value(tree, path, index, value, params)}
    end
  end

  def expectations_event(event, %{"path" => path} = params, tree) do
    with {:ok, index} <- Tree.index(params["index"]) do
      assertion_event(event, tree, path, index, params["value"])
    end
  end

  def expectations_event(_event, _params, _tree), do: :unhandled

  defp assertion_event("remove_assertion", tree, path, index, _value),
    do: {:ok, Tree.remove_assertion(tree, path, index)}

  defp assertion_event("toggle_assertion_enabled", tree, path, index, _value),
    do: {:ok, Tree.toggle_assertion(tree, path, index, "enabled")}

  defp assertion_event("toggle_normalize_json", tree, path, index, _value),
    do: {:ok, Tree.toggle_assertion(tree, path, index, "normalize_json")}

  defp assertion_event("update_assertion_header_name", tree, path, index, value),
    do: {:ok, Tree.set_field(tree, path, index, "header_name", value || "")}

  defp assertion_event("update_assertion_description", tree, path, index, value),
    do: {:ok, Tree.set_field(tree, path, index, "description", value || "")}

  defp assertion_event("update_assertion_ignore_fields", tree, path, index, value),
    do: {:ok, Tree.set_field(tree, path, index, "ignore_fields", value || "")}

  defp assertion_event("update_assertion_error_type", tree, path, index, value),
    do: {:ok, Tree.set_field(tree, path, index, "error_type", String.trim(value || ""))}

  defp assertion_event("update_assertion_json_path", tree, path, index, value),
    do: {:ok, Tree.set_field(tree, path, index, "path", value || "")}

  defp assertion_event("update_assertion_schema", tree, path, index, value),
    do: {:ok, Tree.set_schema(tree, path, index, value)}

  defp assertion_event(_event, _tree, _path, _index, _value), do: :unhandled
end
