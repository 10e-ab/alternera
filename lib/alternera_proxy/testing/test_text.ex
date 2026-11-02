defmodule AlterneraProxy.Testing.TestText do
  @moduledoc """
  A mock or a spy as text, for the test editor's Text layout
  (`AlterneraProxyWeb.TestsLive.Editor.TextMode`): the test's fields as
  YAML, read back into its editing document (`Testing.TestDocument`). The
  counterpart of `ExportImport.PipelineText`, on the same core
  (`AlterneraProxy.YamlText`).

    * `render/1` writes a document with its keys in reading order: what
      the test is, what it matches, the request it was made from, what it
      answers, then what it checks. A field without a value, an empty list
      or map, and a switch at its default (`@defaults`) are left out; the
      name, type, enabled and priority are always written. Conditions and
      response header rows go without their editing ids; a header row
      shows `enabled: false` only when it is off.
    * `parse/1` reads such a text back: each field the text holds
      (`text_fields/0`) with its value, a field left out as nil, empty or
      its default. What it cannot read (YAML it cannot parse, a field it
      does not know, a value of the wrong kind) is refused with the line it
      is on, and nothing is read.
    * `merge/3` puts the fields read into the editor's document. The text
      shows the values the tenant masks masked (the editor passes the
      document masked, `display`), so a value that still reads as it was
      shown is the stored one (`real`), and a condition or a header row
      that is unchanged keeps its editing id; a changed one keeps the id
      at its place.
    * `check/3` is the save's own check of a document (the resource's
      validations, without writing anything), and `diagnostics/2` puts
      its errors on the lines of their fields.

  The fields the text does not show (a binary or file-backed body, the
  linked exchange, what a recorded request carried besides) stay as the
  document holds them. Comments and the order the user wrote the keys in
  do not survive a read: a test is stored as data, not as text.
  """

  require Logger

  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestDocument
  alias AlterneraProxy.YamlText

  # What the text shows, in reading order (`@rank`).
  @text_fields ~w(name type description enabled priority host_pattern labels conditions
                  request_headers query_params request_content_type request_text_body
                  status_code response_headers response_content_type
                  response_content_encoding response_text_body response_script
                  response_delay_ms concurrency_limit queue_size queue_timeout_ms
                  over_limit_status answer_over_pipeline assertions
                  similarity_config url_pattern_config ignored_diff_patterns
                  target_url target_method timeout_ms cron_schedule schedule_enabled
                  environment_id use_host_auth)

  @always ~w(name type enabled priority)

  # A field at its default is left out, and one left out takes it.
  @defaults %{
    "enabled" => true,
    "answer_over_pipeline" => false,
    "use_host_auth" => true,
    "schedule_enabled" => false,
    "response_delay_ms" => 0,
    "target_method" => "GET",
    "timeout_ms" => 30_000
  }

  @maps ~w(labels request_headers query_params assertions similarity_config
           url_pattern_config ignored_diff_patterns)
  @string_maps ~w(labels request_headers query_params)
  @integers ~w(priority status_code response_delay_ms concurrency_limit queue_size
               queue_timeout_ms over_limit_status timeout_ms)
  @booleans ~w(enabled answer_over_pipeline schedule_enabled use_host_auth)
  @types ~w(mock spy probe)

  @rank %{
    head:
      Enum.uniq(
        @text_fields ++ ~w(type operator name value enabled combinator assertions groups request)
      ),
    tail: [],
    plain: ~w(labels request_headers query_params similarity_config url_pattern_config
              ignored_diff_patterns)
  }

  @type diagnostic :: YamlText.diagnostic()

  @doc "The fields the text shows."
  @spec text_fields() :: [String.t()]
  def text_fields, do: @text_fields

  @doc "The document (`Testing.TestDocument`, as the editor shows it) as text."
  @spec render(TestDocument.t()) :: String.t()
  def render(doc) when is_map(doc) do
    @text_fields
    |> Enum.map(fn field -> {field, text_value(field, doc[field])} end)
    |> Enum.reject(fn {field, value} -> left_out?(field, value) end)
    |> Map.new()
    |> YamlText.write(@rank)
  end

  defp text_value("conditions", conditions) when is_list(conditions),
    do: Enum.map(conditions, &without_ids/1)

  defp text_value("response_headers", rows) when is_list(rows) do
    Enum.map(rows, fn row ->
      shown = %{"name" => row["name"] || "", "value" => row["value"] || ""}
      if row["enabled"] == false, do: Map.put(shown, "enabled", false), else: shown
    end)
  end

  defp text_value(_field, value), do: value

  defp without_ids(map) when is_map(map), do: Map.drop(map, ["_eid", "_key"])
  defp without_ids(other), do: other

  defp left_out?(field, _value) when field in @always, do: false
  defp left_out?(_field, value) when value in [nil, "", [], %{}], do: true
  defp left_out?(field, value), do: Map.fetch(@defaults, field) == {:ok, value}

  @doc """
  The text read back as the test's fields (every one of `text_fields/0`),
  or the reasons it cannot be, each on its line.
  """
  @spec parse(String.t()) :: {:ok, map()} | {:error, [diagnostic()]}
  def parse(text) when is_binary(text) do
    with {:ok, data} <-
           YamlText.read(text, noun: "test", example: "name: …, type: mock, conditions: […], …"),
         :ok <- YamlText.unknown_fields(data, text, @text_fields, "test") do
      {fields, errors} =
        Enum.map_reduce(@text_fields, [], fn field, errors ->
          case read_field(field, Map.get(data, field)) do
            {:ok, value} ->
              {{field, value}, errors}

            {:error, message} ->
              {{field, nil},
               errors ++ [YamlText.error(YamlText.key_line(text, field) || 1, message)]}
          end
        end)

      case errors do
        [] -> {:ok, Map.new(fields)}
        errors -> {:error, errors}
      end
    end
  end

  defp read_field("type", nil),
    do: {:error, "type: the test's type (#{Enum.join(@types, ", ")}) is needed."}

  defp read_field(field, nil), do: {:ok, absent(field)}

  defp read_field("name", value), do: string("name", value)

  defp read_field("type", value) when value in @types, do: {:ok, value}

  defp read_field("type", value),
    do: {:error, "type: #{inspect(value)} is not a test type (#{Enum.join(@types, ", ")})."}

  defp read_field(field, value) when field in @booleans and is_boolean(value), do: {:ok, value}
  defp read_field(field, _value) when field in @booleans, do: {:error, "#{field}: true or false."}

  defp read_field(field, value) when field in @integers and is_integer(value), do: {:ok, value}

  defp read_field(field, _value) when field in @integers,
    do: {:error, "#{field}: a whole number."}

  defp read_field("conditions", conditions) when is_list(conditions) do
    if Enum.all?(conditions, &(is_map(&1) and is_binary(&1["type"]))),
      do: {:ok, conditions},
      else: {:error, "conditions: each condition is a map with a type (type: method, …)."}
  end

  defp read_field("conditions", _value),
    do: {:error, "conditions must be a list of conditions."}

  defp read_field("response_headers", rows) when is_list(rows) do
    if Enum.all?(rows, &header_row?/1),
      do: {:ok, Enum.map(rows, &header_row/1)},
      else:
        {:error,
         "response_headers: each header is name: …, value: … (enabled: false to keep it off)."}
  end

  # A plain `name: value` map reads as rows too.
  defp read_field("response_headers", %{} = headers) do
    if Enum.all?(headers, fn {_name, value} -> scalar?(value) end),
      do:
        {:ok,
         Enum.map(headers, fn {name, value} ->
           %{"name" => to_string(name), "value" => scalar(value), "enabled" => true}
         end)},
      else: {:error, "response_headers: each header's value is text."}
  end

  defp read_field("response_headers", _value),
    do: {:error, "response_headers must be a list of headers (name: …, value: …)."}

  defp read_field(field, %{} = map) when field in @string_maps do
    if Enum.all?(map, fn {_key, value} -> scalar?(value) end),
      do: {:ok, Map.new(map, fn {key, value} -> {to_string(key), scalar(value)} end)},
      else: {:error, "#{field}: each value is text."}
  end

  defp read_field(field, %{} = map) when field in @maps, do: {:ok, map}
  defp read_field(field, _value) when field in @maps, do: {:error, "#{field} must be a map."}

  defp read_field(field, value), do: string(field, value)

  defp string(_field, value) when is_binary(value), do: {:ok, value}
  defp string(_field, value) when is_number(value), do: {:ok, to_string(value)}
  defp string(field, _value), do: {:error, "#{field}: text."}

  defp header_row?(%{"name" => name} = row) when is_binary(name),
    do:
      scalar?(Map.get(row, "value", "")) and
        Map.get(row, "enabled", true) in [true, false] and
        Enum.all?(Map.keys(row), &(&1 in ~w(name value enabled)))

  defp header_row?(_row), do: false

  defp header_row(row),
    do: %{
      "name" => row["name"],
      "value" => scalar(Map.get(row, "value", "")),
      "enabled" => Map.get(row, "enabled", true)
    }

  defp scalar?(value), do: is_binary(value) or is_number(value) or is_boolean(value)

  defp scalar(value) when is_binary(value), do: value
  defp scalar(nil), do: ""
  defp scalar(value), do: to_string(value)

  defp absent("conditions"), do: []
  defp absent("response_headers"), do: []
  defp absent(field) when field in @maps, do: %{}
  defp absent(field), do: Map.get(@defaults, field)

  @doc """
  The document with the text's fields put in: `real` is the editor's
  document, `display` the same document as the text showed it (masked
  for this viewer). A value that reads as it was shown keeps `real`'s; an
  unchanged condition or response header row keeps its editing id (and a
  condition its stored key), a changed one the id of the one at its place.
  """
  @spec merge(map(), TestDocument.t(), TestDocument.t()) :: TestDocument.t()
  def merge(fields, real, display) do
    Enum.reduce(@text_fields, real, fn field, doc ->
      Map.put(doc, field, merge_field(field, fields[field], real[field], display[field]))
    end)
  end

  defp merge_field(field, [], real, _display)
       when field in ~w(conditions response_headers) and real in [nil, []],
       do: real

  defp merge_field("conditions", parsed, real, display),
    do: merge_rows(parsed, real || [], display || [], &without_ids/1, ["_eid", "_key"])

  defp merge_field("response_headers", parsed, real, display),
    do: merge_rows(parsed, real || [], display || [], &header_shown/1, ["id"])

  defp merge_field(field, parsed, real, _display)
       when field in @string_maps and parsed == %{} and real in [nil, %{}],
       do: real

  defp merge_field(field, parsed, real, display) when field in @string_maps do
    real = real || %{}
    display = display || %{}

    Map.new(parsed, fn {key, value} ->
      if Map.get(display, key) == value and Map.has_key?(real, key),
        do: {key, real[key]},
        else: {key, value}
    end)
  end

  defp merge_field(field, parsed, real, display) do
    if parsed == display or (parsed == absent(field) and left_out?(field, display)),
      do: real,
      else: parsed
  end

  defp header_shown(row),
    do: %{
      "name" => row["name"] || "",
      "value" => row["value"] || "",
      "enabled" => row["enabled"] != false
    }

  # Each parsed row: the stored row it reads as (unchanged as shown), else
  # a new one with the ids of the row at its place when that one was not
  # taken, else a new one.
  defp merge_rows(parsed, real, display, shown, ids) do
    display_shown = Enum.map(display, shown)

    {matches, _taken} =
      parsed
      |> Enum.with_index()
      |> Enum.map_reduce(MapSet.new(), fn {row, index}, taken ->
        found =
          display_shown
          |> Enum.with_index()
          |> Enum.find_value(fn {seen, at} ->
            if seen == shown.(row) and not MapSet.member?(taken, at) and at < length(real),
              do: at
          end)

        case found do
          nil -> {{:new, row, index}, taken}
          at -> {{:same, at}, MapSet.put(taken, at)}
        end
      end)

    taken = for {:same, at} <- matches, into: MapSet.new(), do: at

    Enum.map(matches, fn
      {:same, at} ->
        Enum.at(real, at)

      {:new, row, index} ->
        if index < length(real) and not MapSet.member?(taken, index),
          do: Map.merge(row, Map.take(Enum.at(real, index), ids)),
          else: row
    end)
  end

  @doc """
  The save's check of `doc` for `tenant_id`: the `Test` resource's
  validations, as its create runs them, without writing anything. A list of
  `%{field, message}`.
  """
  @spec check(TestDocument.t(), String.t() | nil, term()) :: [
          %{field: String.t() | nil, message: String.t()}
        ]
  def check(doc, tenant_id, actor) do
    attrs =
      doc
      |> TestDocument.to_stored()
      |> Map.reject(fn {_field, value} -> is_nil(value) end)
      |> Map.put(:tenant_id, tenant_id)

    Test
    |> Ash.Changeset.for_create(:create, attrs, actor: actor, tenant: tenant_id)
    |> Map.get(:errors)
    |> Enum.map(fn error ->
      %{field: error_field(error), message: error_message(error)}
    end)
  rescue
    error ->
      Logger.error("TestText: the save check raised: #{Exception.message(error)}")
      []
  end

  defp error_field(%{field: field}) when not is_nil(field), do: to_string(field)
  defp error_field(%{fields: [field | _]}), do: to_string(field)
  defp error_field(_error), do: nil

  defp error_message(%{message: message, vars: vars}) when is_binary(message) do
    Enum.reduce(vars || [], message, fn {key, value}, text ->
      String.replace(text, "%{#{key}}", to_string(value))
    end)
  end

  defp error_message(error), do: Exception.message(error)

  @doc """
  The line (1-based) of an editing session's place (`{node, field}`, as
  `Editing.Session.focus/4` names it), or nil where the text does not show it.
  """
  @spec place_line(String.t(), {String.t() | nil, String.t() | nil}) :: pos_integer() | nil
  def place_line(_text, {nil, _field}), do: nil
  def place_line(text, {"meta", nil}), do: YamlText.key_line(text, "name")
  def place_line(text, {"meta", field}), do: YamlText.key_line(text, field)
  def place_line(text, {"match", _field}), do: YamlText.key_line(text, "conditions")
  def place_line(text, {_eid, "condition"}), do: YamlText.key_line(text, "conditions")
  def place_line(text, {_id, "header"}), do: YamlText.key_line(text, "response_headers")
  def place_line(text, {node, _field}), do: YamlText.key_line(text, node)

  @doc "The save check's errors (`check/3`) on the lines of `text` they are about."
  @spec diagnostics(String.t(), [%{field: String.t() | nil, message: String.t()}]) ::
          [diagnostic()]
  def diagnostics(text, errors) do
    Enum.map(errors, fn
      %{field: field, message: message} when is_binary(field) ->
        YamlText.error(YamlText.key_line(text, field) || 1, "#{field}: #{message}")

      %{message: message} ->
        YamlText.error(1, message)
    end)
  end
end
