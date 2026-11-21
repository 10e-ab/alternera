defmodule AlterneraProxy.Plugin.JsonDocEditTest do
  @moduledoc """
  Edits through `Plugin.JsonDoc` against the decode, edit and encode they
  stand in for: the edited text decodes to what `JsonPath.put/3` (and
  Transform's remove, rename and merge, restated here) make of the decoded
  text, its index is the one `JsonIndex.build/2` makes of it from scratch,
  and the bytes the edit did not touch are the ones that were there. A
  document over a file is edited over it, into a piece table, and gives
  the in-memory edit's text and index.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AlterneraProxy.Plugin.JsonDoc
  alias AlterneraProxy.Plugin.JsonIndex
  alias AlterneraProxy.Plugin.JsonPath
  alias Jason.OrderedObject

  ## Generated JSON

  defp tree do
    scalar =
      one_of([
        constant({:lit, "null"}),
        constant({:lit, "true"}),
        map(integer(), &{:lit, Integer.to_string(&1)}),
        constant({:lit, "1.50"}),
        map(string(:alphanumeric, max_length: 30), &{:lit, Jason.encode!(&1)}),
        constant({:lit, ~s("\\u00e9")})
      ])

    tree(scalar, fn child ->
      one_of([
        map(list_of(child, max_length: 6), &{:arr, &1}),
        map(list_of(tuple({key(), child}), max_length: 5), &{:obj, &1})
      ])
    end)
  end

  defp key, do: member_of(["a", "b", "0", "1", "k.d", "é"])

  defp ws, do: member_of(["", " ", "\n  "])

  defp write({:lit, text}, _ws), do: text

  defp write({:arr, items}, ws),
    do: ["[", ws, Enum.map_intersperse(items, [",", ws], &write(&1, ws)), ws, "]"]

  defp write({:obj, members}, ws) do
    [
      "{",
      ws,
      Enum.map_intersperse(members, [",", ws], fn {k, v} ->
        [Jason.encode!(k), ":", ws, write(v, ws)]
      end),
      ws,
      "}"
    ]
  end

  defp text(tree, ws), do: IO.iodata_to_binary([ws, write(tree, ws), ws])

  defp value do
    one_of([
      integer(),
      string(:alphanumeric, max_length: 20),
      constant(nil),
      map(list_of(integer(), max_length: 4), & &1),
      map(list_of(tuple({key(), integer()}), max_length: 4), &%OrderedObject{values: &1})
    ])
  end

  defp path(min \\ 0),
    do:
      list_of(member_of(["a", "b", "0", "1", "2", "k.d", "é", "x"]),
        min_length: min,
        max_length: 4
      )

  defp edit do
    one_of([
      tuple({constant(:put), path(), value()}),
      tuple({constant(:remove), path()}),
      tuple({constant(:rename), path(1), path(1)}),
      tuple(
        {constant(:merge),
         map(
           list_of(
             tuple(
               {key(),
                one_of([
                  integer(),
                  map(
                    list_of(tuple({key(), integer()}), max_length: 3),
                    &%OrderedObject{values: &1}
                  )
                ])}
             ),
             max_length: 3
           ),
           &%OrderedObject{values: &1}
         )}
      )
    ])
  end

  ## The reference: the decoded text, edited

  defp reference(json, {:put, path, value}) do
    case JsonPath.put(json, path, value) do
      {:ok, json} -> {:ok, json}
      {:error, reason} -> {:error, reason}
    end
  end

  defp reference(json, {:remove, path}), do: {:ok, remove_path(json, path)}

  defp reference(json, {:rename, from, to}) do
    case JsonPath.fetch(json, from) do
      :error -> {:error, :not_found}
      {:ok, _value} when from == to -> {:ok, json}
      {:ok, value} -> rename(json, from, to, value)
    end
  end

  defp reference(%OrderedObject{} = json, {:merge, patch}), do: {:ok, deep_merge(json, patch)}
  defp reference(_json, {:merge, _patch}), do: :not_object

  defp remove_path(%OrderedObject{values: values} = object, [key]),
    do: %{object | values: Enum.reject(values, fn {k, _v} -> k == key end)}

  defp remove_path(%OrderedObject{} = object, [key | rest]) do
    case List.keyfind(object.values, key, 0) do
      {^key, child} -> put_key(object, key, remove_path(child, rest))
      nil -> object
    end
  end

  defp remove_path(list, [segment | rest]) when is_list(list) do
    case {JsonPath.index(segment, list), rest} do
      {{:ok, i}, []} -> List.delete_at(list, i)
      {{:ok, i}, rest} -> List.update_at(list, i, &remove_path(&1, rest))
      {:error, _rest} -> list
    end
  end

  defp remove_path(other, _path), do: other

  defp rename(json, from, to, value) do
    {parent, [old]} = Enum.split(from, -1)

    case {Enum.split(to, -1), JsonPath.fetch(json, parent)} do
      {{^parent, [new]}, {:ok, %OrderedObject{}}} ->
        {:ok, rename_key(json, parent, old, new)}

      _other ->
        JsonPath.put(remove_path(json, from), to, value)
    end
  end

  defp rename_key(%OrderedObject{values: values} = object, [], old, new) do
    {^old, value} = List.keyfind(values, old, 0)

    values =
      values
      |> Enum.reject(fn {k, _v} -> k == new end)
      |> List.keyreplace(old, 0, {new, value})

    %{object | values: values}
  end

  defp rename_key(%OrderedObject{} = object, [key | rest], old, new) do
    {^key, child} = List.keyfind(object.values, key, 0)
    put_key(object, key, rename_key(child, rest, old, new))
  end

  defp rename_key(list, [segment | rest], old, new) when is_list(list) do
    {:ok, i} = JsonPath.index(segment, list)
    List.update_at(list, i, &rename_key(&1, rest, old, new))
  end

  defp deep_merge(%OrderedObject{} = left, %OrderedObject{values: patch}) do
    Enum.reduce(patch, left, fn {key, value}, acc ->
      case {List.keyfind(acc.values, key, 0), value} do
        {{^key, %OrderedObject{} = existing}, %OrderedObject{}} ->
          put_key(acc, key, deep_merge(existing, value))

        _other ->
          put_key(acc, key, value)
      end
    end)
  end

  defp put_key(%OrderedObject{values: values} = object, key, value) do
    if List.keymember?(values, key, 0),
      do: %{object | values: List.keyreplace(values, key, 0, {key, value})},
      else: %{object | values: values ++ [{key, value}]}
  end

  ## Through the document

  defp through(doc, {:put, path, value}), do: JsonDoc.put(doc, path, value)
  defp through(doc, {:remove, path}), do: JsonDoc.remove(doc, path)
  defp through(doc, {:rename, from, to}), do: JsonDoc.rename(doc, from, to)

  defp through(doc, {:merge, patch}) do
    if JsonDoc.object?(doc), do: JsonDoc.merge(doc, patch), else: :not_object
  end

  property "an edit gives the decoded edit's value and a rebuilt index" do
    check all(
            tree <- tree(),
            ws <- ws(),
            min <- integer(1..48),
            every <- integer(1..3),
            edits <- list_of(edit(), min_length: 1, max_length: 4),
            max_runs: 1000
          ) do
      text = text(tree, ws)
      opts = [min_entry_bytes: min, checkpoint_every: every]
      {:ok, doc} = JsonDoc.open(text, opts)
      {:ok, json} = JsonPath.decode(text)

      Enum.reduce_while(edits, {doc, json}, fn edit, {doc, json} ->
        case {through(doc, edit), reference(json, edit)} do
          {{:ok, doc}, {:ok, json}} ->
            new_text = JsonDoc.text(doc)

            assert JsonPath.decode(new_text) == {:ok, json},
                   "#{inspect(edit)} on #{inspect(text)} gave #{inspect(new_text)}"

            assert {:ok, doc.index} == JsonIndex.build(new_text, opts),
                   "index after #{inspect(edit)}: #{inspect(new_text)}"

            {:cont, {doc, json}}

          {same, same} ->
            {:halt, :ok}

          {ours, theirs} ->
            flunk(
              "#{inspect(edit)} on #{inspect(JsonDoc.text(doc))}: " <>
                "#{inspect(ours)} against #{inspect(theirs)}"
            )
        end
      end)
    end
  end

  ## Examples

  test "an edit changes only the value's bytes" do
    {:ok, doc} = JsonDoc.open(~s({ "a" : 1.50,\n  "b": "\\u00e9", "c": [1, 2] }))

    assert {:ok, doc} = JsonDoc.put(doc, ["b"], 3)
    assert JsonDoc.text(doc) == ~s({ "a" : 1.50,\n  "b": 3, "c": [1, 2] })

    assert {:ok, doc} = JsonDoc.put(doc, ["d", "e"], %OrderedObject{values: [{"f", true}]})
    assert JsonDoc.text(doc) == ~s({ "a" : 1.50,\n  "b": 3, "c": [1, 2],"d":{"e":{"f":true}} })

    assert {:ok, doc} = JsonDoc.remove(doc, ["c", "0"])
    assert JsonDoc.text(doc) == ~s({ "a" : 1.50,\n  "b": 3, "c": [2],"d":{"e":{"f":true}} })

    assert {:ok, doc} = JsonDoc.rename(doc, ["a"], ["z"])
    assert JsonDoc.text(doc) == ~s({ "z" : 1.50,\n  "b": 3, "c": [2],"d":{"e":{"f":true}} })
  end

  test "errors as JsonPath.put gives them" do
    {:ok, doc} = JsonDoc.open(~s({"a": 1, "l": [1]}))
    assert JsonDoc.put(doc, [], 1) == {:error, "no field"}
    assert JsonDoc.put(doc, ["a", "b"], 1) == {:error, "b is not inside an object or array"}
    assert JsonDoc.put(doc, ["l", "5"], 1) == {:error, "no array element 5"}
    assert JsonDoc.put(doc, ["a"], {:not, :json}) |> elem(0) == :error
    assert JsonDoc.rename(doc, ["x"], ["y"]) == {:error, :not_found}
  end

  ## Over a file

  property "an edit over a file gives the in-memory edit's text and index" do
    dir = scratch_dir()

    check all(
            tree <- tree(),
            ws <- ws(),
            min <- integer(1..48),
            every <- integer(1..3),
            edits <- list_of(edit(), min_length: 1, max_length: 5),
            max_runs: 500
          ) do
      text = text(tree, ws)
      opts = [min_entry_bytes: min, checkpoint_every: every]
      {:ok, inline} = JsonDoc.open(text, opts)
      {:ok, on_file} = JsonDoc.open(file_of(dir, text), opts)

      Enum.reduce_while(edits, {inline, on_file}, fn edit, {inline, on_file} ->
        case {through(inline, edit), through(on_file, edit)} do
          {{:ok, inline}, {:ok, on_file}} ->
            assert JsonDoc.to_binary(on_file) == JsonDoc.text(inline),
                   "#{inspect(edit)} over the file of #{inspect(text)}"

            assert on_file.index == inline.index
            assert JsonDoc.size(on_file) == byte_size(JsonDoc.text(inline))
            {:cont, {inline, on_file}}

          {same, same} ->
            {:halt, :ok}

          {ours, theirs} ->
            flunk(
              "#{inspect(edit)}: #{inspect(ours)} in memory, #{inspect(theirs)} over the file"
            )
        end
      end)
    end
  end

  test "an edit over a file reads it by blocks and keeps it as it was" do
    dir = scratch_dir()
    # Past one 64 KiB block either side of the edits.
    items = Enum.map(1..20_000, &%{"id" => &1, "tag" => "t#{&1}"})
    text = Jason.encode!(%{"head" => 1, "items" => items, "tail" => "end"})
    file = file_of(dir, text)
    {:ok, doc} = JsonDoc.open(file)

    {:ok, doc} = JsonDoc.put(doc, ["items", "15000", "tag"], "changed")
    {:ok, doc} = JsonDoc.put(doc, ["head"], %{"n" => 2})
    {:ok, doc} = JsonDoc.remove(doc, ["items", "3"])
    {:ok, doc} = JsonDoc.rename(doc, ["tail"], ["last"])

    assert JsonDoc.pieces?(doc)
    assert JsonDoc.body(doc) == doc
    assert JsonDoc.fetch(doc, ["items", "14999", "tag"]) == {:ok, "changed"}
    assert JsonDoc.fetch(doc, ["head", "n"]) == {:ok, 2}
    assert JsonDoc.fetch(doc, ["last"]) == {:ok, "end"}

    {:ok, expected} = JsonDoc.open(text)
    {:ok, expected} = JsonDoc.put(expected, ["items", "15000", "tag"], "changed")
    {:ok, expected} = JsonDoc.put(expected, ["head"], %{"n" => 2})
    {:ok, expected} = JsonDoc.remove(expected, ["items", "3"])
    {:ok, expected} = JsonDoc.rename(expected, ["tail"], ["last"])

    streamed = doc |> JsonDoc.stream() |> Enum.to_list()
    assert IO.iodata_to_binary(streamed) == JsonDoc.text(expected)
    assert Enum.all?(streamed, &(byte_size(&1) <= 65_536))
    assert doc.index == expected.index
    # The file is the one the edits were made over, unchanged.
    assert File.read!(elem(file, 1)) == text

    # Written out, the document reads its new file.
    out = file_of(dir, JsonDoc.to_binary(doc))
    {:ok, written} = JsonDoc.written(doc, out)
    assert written.source == out
    assert JsonDoc.fetch(written, ["items", "14999", "tag"]) == {:ok, "changed"}
    # config/test.exs silences the logger; this line is the contract.
    Logger.put_module_level(JsonDoc, :error)
    on_exit(fn -> Logger.delete_module_level(JsonDoc) end)

    assert {{:error, :size}, log} =
             ExUnit.CaptureLog.with_log(fn -> JsonDoc.written(doc, {:file, elem(out, 1), 1}) end)

    assert log =~ "is not put on it"
  end

  test "an empty file edited" do
    {:ok, doc} = JsonDoc.open(file_of(scratch_dir(), "{}"))
    assert {:ok, doc} = JsonDoc.put(doc, ["a"], 1)
    assert JsonDoc.to_binary(doc) == ~s({"a":1})
  end

  defp scratch_dir do
    dir = Path.join(System.tmp_dir!(), "json_doc_edit_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp file_of(dir, text) do
    path = Path.join(dir, "body-#{System.unique_integer([:positive])}")
    File.write!(path, text)
    {:file, path, byte_size(text)}
  end
end
