defmodule AlterneraProxy.Testing.PipelineTestText do
  @moduledoc """
  A pipeline test as text, for the flow's Text layout while a test is edited
  (`Workbench.PipelineTestEditor`): the test's draft
  (`Testing.PipelineTestDraft`) as YAML, read back into a draft. The
  counterpart of `Testing.TestText` for a mock or a spy, on the same core
  (`AlterneraProxy.YamlText`).

    * `render/1` writes the draft in reading order: `name`, `enabled`,
      `labels`, `call` (a call test's `parameters` and `context`, whose
      presence makes it one), `request`, `answers`, `store_seed`, `expectations`,
      `ignored_headers`, `ignored_paths`, `staleness` (how the staleness
      check compares the answers, `Testing.StubStaleness`). An empty list
      or map is left out.
      The editing ids (a stub's `key` and `id`, an assertion's `id`) are not
      shown, and a header is a `name` and a `value`, so that order and a
      repeated header survive.
    * `parse/1` reads such a text back, or says what it cannot read, each
      reason on its line: YAML it cannot parse, a field it does not know, a
      value of the wrong kind, down to the fields of the request and of an
      answer.
    * `merge/2` puts what was read into the draft. An answer keeps the ids
      of the one with the same `kind`, `pipeline_id`, `step_id` and
      `ordinal`, and a binary answer its body, which the text does not show.
      An assertion keeps the id of the one it equals, or else of the one at
      its place, so a run's results stay on it; a new one gets a new id.

  What is a valid test is the save's to say, as for the form: the text only
  refuses what it cannot put into a draft.
  """

  alias AlterneraProxy.Testing.PipelineTestDraft
  alias AlterneraProxy.Testing.StubStaleness
  alias AlterneraProxy.YamlText

  @fields ~w(name enabled labels call request answers store_seed expectations
             ignored_headers ignored_paths staleness)

  @call_fields ~w(parameters context)

  @request_fields ~w(method url headers body)
  @answer_fields ~w(kind pipeline_id step_id ordinal method url status_code
                    response_headers response_body binary)
  @answer_text ~w(pipeline_id step_id method url response_body)

  @rank %{
    head:
      Enum.uniq(
        @fields ++
          ~w(kind pipeline_id step_id ordinal method url headers status_code response_headers
             response_body binary store key value age_ms ttl_ms combinator enabled assertions
             groups type operator header_name side part path parameters context compare)
      ),
    tail: ~w(body),
    plain: ~w(labels parameters context)
  }

  @type diagnostic :: YamlText.diagnostic()

  @doc "The fields of the text."
  @spec fields() :: [String.t()]
  def fields, do: @fields

  @doc "The draft as text."
  @spec render(PipelineTestDraft.t()) :: String.t()
  def render(draft) when is_map(draft) do
    %{
      "name" => draft["name"] || "",
      "enabled" => draft["enabled"] != false,
      "labels" => Map.new(draft["labels"] || [], &pair/1),
      "call" => call(draft),
      "request" => request(draft["input"] || %{}),
      "answers" => Enum.map(draft["stubs"] || [], &answer/1),
      "store_seed" => draft["store_seed"] || [],
      "expectations" => group(draft["expectations"] || %{}),
      "ignored_headers" => draft["ignored_headers"] || [],
      "ignored_paths" => draft["ignored_paths"] || [],
      "staleness" => draft["staleness"] || %{}
    }
    |> Map.reject(fn {_key, value} -> value in [[], %{}] end)
    |> YamlText.write(@rank)
  end

  # A call test's (`PipelineTestDraft.call?/1`): what it passes the
  # pipeline. A request test has none; an empty call is still a call.
  defp call(draft) do
    if PipelineTestDraft.call?(draft) do
      input = draft["input"]

      %{
        "parameters" => Map.new(input["inputs"] || [], &pair/1),
        "context" => Map.new(input["context"] || [], &pair/1)
      }
      |> Map.reject(fn {_key, value} -> value == %{} end)
      |> then(&if(&1 == %{}, do: %{"parameters" => nil}, else: &1))
    else
      %{}
    end
  end

  defp request(input) do
    %{
      "method" => input["method"],
      "url" => input["url"],
      "headers" => rows(input["headers"]),
      "body" => input["body"]
    }
    |> Map.reject(fn {_key, value} -> value in [nil, "", []] end)
  end

  defp answer(stub) do
    %{
      "kind" => stub["kind"],
      "pipeline_id" => stub["pipeline_id"],
      "step_id" => stub["step_id"],
      "ordinal" => stub["ordinal"],
      "method" => stub["method"],
      "url" => stub["url"],
      "status_code" => stub["status_code"],
      "response_headers" => rows(stub["response_headers"]),
      "response_body" => stub["response_text_body"],
      "binary" => stub["binary"] == true
    }
    |> Map.reject(fn {key, value} ->
      value in [nil, []] or (key == "binary" and value == false) or
        (key == "ordinal" and value == 0)
    end)
  end

  defp rows(pairs) do
    Enum.map(pairs || [], fn pair ->
      {name, value} = pair(pair)
      %{"name" => name, "value" => value}
    end)
  end

  # A stored list is taken as it is (`PipelineTestDraft`), so a row may be a
  # name and a value as well as a pair.
  defp pair([name, value]), do: {name, value}
  defp pair(%{"name" => name} = row), do: {name, row["value"]}

  defp group(%{} = group) do
    group
    |> Map.update("assertions", [], fn rows -> Enum.map(rows, &Map.delete(&1, "id")) end)
    |> Map.update("groups", [], fn groups -> Enum.map(groups, &group/1) end)
  end

  @doc "The text read back, or the reasons it cannot be, each on its line."
  @spec parse(String.t()) :: {:ok, map()} | {:error, [diagnostic()]}
  def parse(text) when is_binary(text) do
    with {:ok, data} <-
           YamlText.read(text, noun: "test", example: "name: …, request: …, answers: […], …"),
         :ok <- YamlText.unknown_fields(data, text, @fields, "test") do
      errors =
        for field <- @fields,
            message = invalid(field, Map.get(data, field)) do
          YamlText.error(YamlText.key_line(text, field) || 1, message)
        end

      if errors == [], do: {:ok, data}, else: {:error, errors}
    end
  end

  defp invalid(_field, nil), do: nil
  defp invalid("name", value) when is_binary(value), do: nil
  defp invalid("name", _value), do: "name: text."
  defp invalid("enabled", value) when is_boolean(value), do: nil
  defp invalid("enabled", _value), do: "enabled must be true or false."

  defp invalid("labels", %{} = labels) do
    if Enum.all?(labels, fn {_key, value} -> scalar?(value) end),
      do: nil,
      else: "labels: each value is text."
  end

  defp invalid("labels", _value), do: "labels must be a map."

  defp invalid("call", %{} = call) do
    cond do
      name = unknown(call, @call_fields) ->
        "call: unknown field #{name}."

      name = Enum.find(@call_fields, &(not values?(call[&1]))) ->
        "call: #{name} is a map of names to values."

      true ->
        nil
    end
  end

  defp invalid("call", _value), do: "call must be a map (parameters, context)."

  defp invalid("request", %{} = request) do
    cond do
      name = unknown(request, @request_fields) -> "request: unknown field #{name}."
      name = not_text(request, ~w(method url body)) -> "request: #{name} is text."
      not rows?(request["headers"]) -> "request: headers are a list of name and value."
      true -> nil
    end
  end

  defp invalid("request", _value), do: "request must be a map."

  defp invalid("answers", rows) when is_list(rows), do: Enum.find_value(rows, &invalid_answer/1)

  defp invalid("answers", _value), do: "answers must be a list."

  defp invalid("store_seed", rows) when is_list(rows) do
    if Enum.all?(rows, &is_map/1), do: nil, else: "store_seed: each entry is a map."
  end

  defp invalid("store_seed", _value), do: "store_seed must be a list."

  defp invalid("expectations", %{} = group) do
    if group?(group), do: nil, else: "expectations: assertions and groups are lists of maps."
  end

  defp invalid("expectations", _value), do: "expectations must be a map."

  defp invalid(field, rows) when field in ~w(ignored_headers ignored_paths) do
    if is_list(rows) and Enum.all?(rows, &is_binary/1),
      do: nil,
      else: "#{field} must be a list of text."
  end

  defp invalid("staleness", value) do
    case StubStaleness.validate(value) do
      :ok -> nil
      {:error, reason} -> "staleness: #{reason}."
    end
  end

  defp invalid_answer(%{} = row) do
    cond do
      name = unknown(row, @answer_fields) ->
        "answers: unknown field #{name}."

      row["kind"] not in ["upstream", "call", nil] ->
        "answers: kind is upstream or call."

      name = not_text(row, @answer_text) ->
        "answers: #{name} is text."

      not count?(row["ordinal"]) ->
        "answers: ordinal is a whole number from 0."

      not (is_integer(row["status_code"]) or is_nil(row["status_code"])) ->
        "answers: status_code is a number."

      row["binary"] not in [true, false, nil] ->
        "answers: binary must be true or false."

      not rows?(row["response_headers"]) ->
        "answers: response_headers are a list of name and value."

      true ->
        nil
    end
  end

  defp invalid_answer(_other), do: "answers: each answer is a map."

  defp not_text(row, fields),
    do: Enum.find(fields, &(not (is_binary(row[&1]) or is_nil(row[&1]))))

  defp count?(value), do: is_nil(value) or (is_integer(value) and value >= 0)

  defp unknown(row, known), do: row |> Map.keys() |> Enum.find(&(&1 not in known))

  defp values?(nil), do: true
  defp values?(%{} = values), do: Enum.all?(values, fn {_name, value} -> scalar?(value) end)
  defp values?(_other), do: false

  defp rows?(nil), do: true

  defp rows?(rows) when is_list(rows) do
    Enum.all?(rows, fn
      %{"name" => name} = row when is_binary(name) ->
        scalar?(Map.get(row, "value", "")) and unknown(row, ~w(name value)) == nil

      _other ->
        false
    end)
  end

  defp rows?(_other), do: false

  defp group?(%{} = group) do
    assertions = Map.get(group, "assertions", [])
    groups = Map.get(group, "groups", [])

    is_list(assertions) and is_list(groups) and Enum.all?(assertions, &is_map/1) and
      Enum.all?(groups, &group?/1)
  end

  defp group?(_other), do: false

  defp scalar?(value), do: is_binary(value) or is_number(value) or is_boolean(value)

  @doc "`draft` with the fields read from the text in it."
  @spec merge(map(), PipelineTestDraft.t()) :: PipelineTestDraft.t()
  def merge(fields, draft) when is_map(fields) and is_map(draft) do
    draft
    |> Map.merge(%{
      "name" => fields["name"] || "",
      "enabled" => fields["enabled"] != false,
      "labels" => Enum.map(fields["labels"] || %{}, fn {key, value} -> [key, text(value)] end),
      "input" => fields["request"] |> merged_input() |> Map.merge(merged_call(fields)),
      "stubs" => merged_stubs(fields["answers"] || [], draft["stubs"] || []),
      "expectations" => merged_group(fields["expectations"] || %{}, draft["expectations"] || %{})
    })
    # The lists the text holds as they are, empty when it leaves one out.
    |> Map.merge(Map.new(~w(store_seed ignored_headers ignored_paths), &{&1, fields[&1] || []}))
    |> merged_staleness(fields)
  end

  # Empty when the text leaves it out, as the lists; a draft that never
  # had one (from before the setting) gets none.
  defp merged_staleness(draft, fields) do
    if Map.has_key?(fields, "staleness") or Map.has_key?(draft, "staleness"),
      do: Map.put(draft, "staleness", StubStaleness.normalize(fields["staleness"] || %{})),
      else: draft
  end

  defp merged_input(nil), do: merged_input(%{})

  defp merged_input(request) do
    %{
      "method" => request["method"] || "GET",
      "url" => request["url"] || "",
      "headers" => pairs(request["headers"]),
      "body" => request["body"] || ""
    }
  end

  # The text's `call` makes the draft a call test; without one it is a
  # request test.
  defp merged_call(%{"call" => %{} = call}),
    do: %{
      "kind" => "call",
      "inputs" =>
        Enum.map(call["parameters"] || %{}, fn {name, value} -> [name, text(value)] end),
      "context" => Enum.map(call["context"] || %{}, fn {name, value} -> [name, text(value)] end)
    }

  defp merged_call(_fields), do: %{}

  # Each stub is taken once: a pasted copy of an answer is a new one.
  defp merged_stubs(rows, stubs) do
    {merged, _left} =
      Enum.map_reduce(rows, stubs, fn row, left ->
        kind = row["kind"] || "upstream"
        same = {kind, row["pipeline_id"], row["step_id"], row["ordinal"] || 0}

        found =
          Enum.find(
            left,
            &({&1["kind"], &1["pipeline_id"], &1["step_id"], &1["ordinal"]} == same)
          )

        {merged_stub(row, kind, found || PipelineTestDraft.upstream_stub()), left -- [found]}
      end)

    merged
  end

  defp merged_stub(row, kind, stub) do
    Map.merge(stub, %{
      "kind" => kind,
      "pipeline_id" => row["pipeline_id"],
      "step_id" => row["step_id"],
      "ordinal" => row["ordinal"] || 0,
      "method" => row["method"],
      "url" => row["url"],
      "status_code" => row["status_code"],
      "response_headers" => pairs(row["response_headers"]),
      "response_text_body" =>
        if(stub["binary"], do: stub["response_text_body"], else: row["response_body"] || "")
    })
  end

  defp pairs(rows),
    do: Enum.map(rows || [], fn row -> [row["name"], text(Map.get(row, "value", ""))] end)

  defp text(value) when is_binary(value), do: value
  defp text(value), do: to_string(value)

  defp merged_group(group, old) do
    old_groups = Map.get(old, "groups", [])

    group
    |> Map.put(
      "assertions",
      with_ids(Map.get(group, "assertions", []), Map.get(old, "assertions", []))
    )
    |> Map.put(
      "groups",
      group
      |> Map.get("groups", [])
      |> Enum.with_index()
      |> Enum.map(fn {inner, index} -> merged_group(inner, Enum.at(old_groups, index) || %{}) end)
    )
  end

  defp with_ids(rows, old) do
    {rows, _used} =
      rows
      |> Enum.with_index()
      |> Enum.map_reduce(MapSet.new(), fn {row, index}, used ->
        free = Enum.reject(old, &MapSet.member?(used, &1["id"]))
        at = Enum.at(old, index)

        match =
          Enum.find(free, &(Map.delete(&1, "id") == row)) ||
            if(at && not MapSet.member?(used, at["id"]) && not same_elsewhere?(at, rows), do: at)

        id = (match && match["id"]) || Ash.UUID.generate()
        {Map.put(row, "id", id), MapSet.put(used, id)}
      end)

    rows
  end

  defp same_elsewhere?(row, rows), do: Map.delete(row, "id") in rows
end
