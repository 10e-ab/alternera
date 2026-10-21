defmodule ReactiveProxyWeb.PipelinesLive.Plugins.TargetList do
  @moduledoc """
  The **To** of a step whose plugin registers several outputs
  (`ReactiveProxy.Plugin`'s `outputs/0`, read by `Pipelines.Targets`): a
  list of rows, each one output written to one place. Mounted by the
  `RequestEditor`, the `ValidateEditor` and the `ScriptEditor`.

  Each row has:

    * an **output** select of the plugin's registered outputs, and only
      those;
    * a **key** field for a keyed output (one header by name, one name a
      script sets), with the names the editor knows as suggestions (a
      `<datalist>`: one for every keyed output, or one per output when
      the editor hands a map of output name to names); blank means the
      whole set;
    * a `LocationPicker` (role `target`) offering only the kinds that fit
      the output (`kinds/3`): a status goes to a variable or the response
      status, one header to a variable or one header of the side, the
      whole headers to a variable, a body or a value anywhere the side
      allows and, where the response is written, to the response status
      too (a body whole, never a JSON path in it, for the outputs the
      editor names in `whole_body`);
    * a remove button.

  **Add target** appends a row of the next output no row writes yet (all
  written: the first keyed output, which may repeat with another key,
  else the first), to a suggested variable (`suggested_name/2`); given
  keys per output (`add/3`), a keyed row starts with the first of them no
  row of that output has yet.

  A row is stored as `Targets` reads it, `%{"output" => name, "key" =>
  text, "to" => location}` (no `"key"` when blank), always with its `to`
  explicit. A step with the single `"target"` it had before shows as one
  row of the default output (`rows/2`).

  The inputs are named `<prefix>-to-<row>-output`, `<prefix>-to-<row>-key`
  and `<prefix>-to-<row>-loc-target-in|address` (rows from 0) and report
  through the editor's `targets` event, whose params go to `changed/5`;
  the buttons send `add_target` and `remove_target` (`phx-value-row`),
  for `add/3` and `remove/2`. A save error about a row (`To row N …`,
  rows from 1, after the plugin's `Request: `, `Validate: ` or
  `Script: `) shows under it; one about the list as a whole above the
  rows.
  """
  use ReactiveProxyWeb, :html

  alias ReactiveProxyWeb.PipelinesLive.Plugins.LocationPicker

  # A response's header names a key is most often one of, when the editor
  # knows none of the call's own.
  @common_headers ~w(content-type etag location cache-control last-modified retry-after x-request-id)

  @doc """
  The rows of `settings`: its `"targets"` (the maps in it), or the legacy
  `"target"` as one row of the default output, or none.
  """
  @spec rows(map(), [map()]) :: [map()]
  def rows(%{"targets" => rows}, _outputs) when is_list(rows), do: Enum.filter(rows, &is_map/1)
  def rows(%{"targets" => _not_a_list}, _outputs), do: []

  def rows(%{"target" => target}, outputs) do
    case Enum.find(outputs, & &1.default?) do
      nil -> []
      output -> [%{"output" => output.name, "to" => target}]
    end
  end

  def rows(_settings, _outputs), do: []

  @doc """
  The rows after a `targets` event: `{:ok, rows}` with the changed field
  of its row stored, `:error` when the event is not about a row.
  """
  @spec changed(map(), String.t(), [map()], String.t(), [map()]) :: {:ok, [map()]} | :error
  def changed(%{"_target" => [name]} = params, prefix, rows, side, outputs)
      when is_map_key(params, name) do
    with true <- String.starts_with?(name, "#{prefix}-to-"),
         {at, "-" <> field} <- Integer.parse(String.replace_prefix(name, "#{prefix}-to-", "")),
         true <- at >= 0 and at < length(rows),
         {:ok, row} <-
           change_row(field, Map.fetch!(params, name), params, prefix, at, rows, side, outputs) do
      {:ok, List.replace_at(rows, at, row)}
    else
      _ -> :error
    end
  end

  def changed(_params, _prefix, _rows, _side, _outputs), do: :error

  defp change_row("output", name, _params, _prefix, at, rows, side, outputs)
       when is_binary(name) do
    case Enum.find(outputs, &(&1.name == name)) do
      nil ->
        :error

      output ->
        old = Enum.at(rows, at)
        row = %{"output" => name, "to" => Map.get(old, "to")}
        row = if output.keyed? and is_binary(old["key"]), do: put_key(row, old["key"]), else: row
        {:ok, refit(row, old, List.delete_at(rows, at), side, outputs)}
    end
  end

  defp change_row("key", key, _params, _prefix, at, rows, side, outputs) when is_binary(key) do
    old = Enum.at(rows, at)

    case output_of(old, outputs) do
      %{keyed?: true} ->
        {:ok, old |> put_key(key) |> refit(old, List.delete_at(rows, at), side, outputs)}

      _not_keyed ->
        :error
    end
  end

  defp change_row("loc-" <> _part, _value, params, prefix, at, rows, side, _outputs) do
    row = Enum.at(rows, at)

    case LocationPicker.changed(params, "#{prefix}-to-#{at}", %{"target" => row["to"]}, side) do
      # The picker leaves out a location that is the side's whole body;
      # a row keeps it.
      {:ok, settings} ->
        {:ok,
         Map.put(
           row,
           "to",
           Map.get(settings, "target", %{"in" => LocationPicker.default_body("target", side)})
         )}

      :error ->
        :error
    end
  end

  defp change_row(_field, _value, _params, _prefix, _at, _rows, _side, _outputs), do: :error

  defp put_key(row, key) do
    case String.trim(key) do
      "" -> Map.delete(row, "key")
      _key -> Map.put(row, "key", key)
    end
  end

  # After a row's output or key changed: a location that no longer fits
  # it becomes a variable, and a variable still named as suggested for the
  # row as it was is renamed for the row as it is.
  defp refit(row, old, others, side, outputs) do
    allowed = row |> kinds(side, outputs) |> Enum.map(&elem(&1, 0))
    suggested = %{"in" => "vars", "name" => suggested_name(row, others)}

    case row["to"] do
      %{"in" => "vars", "name" => name} ->
        if name in ["", suggested_name(old, others)],
          do: Map.put(row, "to", suggested),
          else: row

      %{"in" => kind} ->
        if kind in allowed, do: row, else: Map.put(row, "to", suggested)

      _none ->
        Map.put(row, "to", suggested)
    end
  end

  @doc """
  The rows with one more: the next output no row writes, else the first
  keyed output, else the first, to a suggested variable. `keys` maps an
  output's name to the keys suggested for it: a keyed row starts with the
  first of them no row of that output has yet.
  """
  @spec add([map()], [map()], %{optional(String.t()) => [String.t()]}) :: [map()]
  def add(rows, outputs, keys \\ %{})

  def add(rows, [first | _] = outputs, keys) do
    used = MapSet.new(rows, & &1["output"])

    output =
      Enum.find(outputs, &(not MapSet.member?(used, &1.name))) ||
        Enum.find(outputs, & &1.keyed?) || first

    row = with_key(%{"output" => output.name}, output, rows, Map.get(keys, output.name, []))
    rows ++ [Map.put(row, "to", %{"in" => "vars", "name" => suggested_name(row, rows)})]
  end

  def add(rows, [], _keys), do: rows

  defp with_key(row, %{keyed?: true, name: name}, rows, suggested) do
    taken = for %{"output" => ^name, "key" => key} <- rows, do: key

    case Enum.find(suggested, &(&1 not in taken)) do
      nil -> row
      key -> Map.put(row, "key", key)
    end
  end

  defp with_key(row, _output, _rows, _suggested), do: row

  @doc "The rows without the one at `at` (from 0), or `:error`."
  @spec remove([map()], term()) :: {:ok, [map()]} | :error
  def remove(rows, at) do
    case Integer.parse(to_string(at)) do
      {at, ""} when at >= 0 and at < length(rows) -> {:ok, List.delete_at(rows, at)}
      _ -> :error
    end
  end

  @doc """
  The variable a row is suggested to write: `response` for a body,
  `request_status` for a status, `request_<key>` for one header (other
  than letters, digits and `_` becomes `_`), `request_headers` for all of
  them (a Request's outputs, the call's); for any other output its key
  when it has one, else its name (a Validate's `valid`, a Script's
  `order_id`); with `_2`, `_3`… when another of `rows` writes a variable
  of that name.
  """
  @spec suggested_name(map(), [map()]) :: String.t()
  def suggested_name(row, rows) do
    base = suggested_base(row)

    taken = for %{"to" => %{"in" => "vars", "name" => name}} <- rows, do: name

    2
    |> Stream.iterate(&(&1 + 1))
    |> Stream.map(&"#{base}_#{&1}")
    |> then(&Stream.concat([base], &1))
    |> Enum.find(&(&1 not in taken))
  end

  defp suggested_base(%{"output" => "body"}), do: "response"

  defp suggested_base(%{"output" => "headers", "key" => key}) when is_binary(key) and key != "",
    do: "request_" <> safe(key)

  defp suggested_base(%{"output" => output}) when output in ["headers", "status"],
    do: "request_" <> output

  defp suggested_base(%{"output" => output, "key" => key})
       when is_binary(output) and is_binary(key),
       do: if(String.trim(key) == "", do: safe(output), else: safe(key))

  defp suggested_base(%{"output" => output}) when is_binary(output), do: safe(output)
  defp suggested_base(_row), do: "response"

  defp safe(text),
    do: text |> String.trim() |> String.downcase() |> String.replace(~r/[^A-Za-z0-9_]/, "_")

  @doc """
  The kinds a row's location may take on `side`, as `{value, label}`:
  the response status and the response's headers in After and among the
  own Implementation steps (`"answer"`), never in Before.
  """
  @spec kinds(map(), String.t(), [map()]) :: [{String.t(), String.t()}]
  def kinds(row, side, outputs) do
    target_kinds = LocationPicker.kinds("target", side)
    only = fn names -> Enum.filter(target_kinds, &(elem(&1, 0) in names)) end

    # `Pipelines.Targets` lets every output but headers write the response
    # status where the response is written: a script's named value
    # (outputs.status) sets it as a Request step's status does.
    status =
      if side in ["response", "answer"],
        do: [{"response_status", "Response status"}],
        else: []

    case {output_of(row, outputs), row["key"]} do
      {%{kind: :status}, _key} ->
        only.(["vars", "outer", "context"]) ++ status

      {%{kind: :headers}, key} when is_binary(key) and key != "" ->
        only.(headers_kinds(side) ++ ["vars", "outer", "context"])

      {%{kind: :headers}, _no_key} ->
        only.(["vars", "outer", "context"])

      _body_or_value ->
        target_kinds ++ status
    end
  end

  defp output_of(row, outputs), do: Enum.find(outputs, &(&1.name == row["output"]))

  # The headers a keyed header output may go to on `side`.
  defp headers_kinds("answer"), do: ["request_headers", "response_headers"]
  defp headers_kinds(side), do: ["#{side}_headers"]

  # The datalist a row's key field offers: the one list, or its output's.
  defp key_list(prefix, suggestions, _output) when is_list(suggestions),
    do: "#{prefix}-to-key-options"

  defp key_list(prefix, suggestions, output) when is_map_key(suggestions, output),
    do: "#{prefix}-to-key-options-#{output}"

  defp key_list(_prefix, _suggestions, _output), do: nil

  @doc """
  The names a key is suggested from, lower-cased (an output's keys are):
  the headers of the step's played call or saved output (`played`), else
  the preview exchange's response headers (`PipelinesLive.NameHints`),
  else the common ones.
  """
  @spec key_suggestions([String.t()], map()) :: [String.t()]
  def key_suggestions(played, name_hints) do
    exchange = name_hints |> Map.get(:response_headers, []) |> Enum.map(&elem(&1, 0))

    [played, exchange, @common_headers]
    |> Enum.map(fn names -> names |> Enum.map(&String.downcase/1) |> Enum.uniq() end)
    |> Enum.find(&(&1 != []))
  end

  # A save error about one row: `To row N (…): …`, after the plugin's name.
  @row_error ~r/^(?:(?:Request|Validate|Script): )?To row (\d+)(?: \([^)]*\))?: (.*)$/s

  # The error about the row at `at` (from 0), without its "To row N (…):".
  defp row_error(errors, at) do
    Enum.find_value(errors || [], fn message ->
      case Regex.run(@row_error, message) do
        [_, index, text] -> if String.to_integer(index) == at + 1, do: capitalize(text)
        nil -> nil
      end
    end)
  end

  # An error about the To list as a whole: a target's that names no row.
  defp list_error(errors) do
    Enum.find(errors || [], fn message ->
      LocationPicker.role_of_error(message) == "target" and
        not Regex.match?(@row_error, message)
    end)
  end

  defp capitalize(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp capitalize(text), do: text

  attr :prefix, :string, required: true
  attr :rows, :list, required: true
  attr :outputs, :list, required: true, doc: "the plugin's registered outputs"
  attr :side, :string, required: true
  attr :errors, :list, default: []

  attr :hints, :map,
    required: true,
    doc: "the location fields' suggestions (`LocationPicker.hints/2`)"

  attr :key_suggestions, :any,
    default: [],
    doc:
      "the names a key is suggested from: a list for every keyed output, or a map of output name to its list"

  attr :whole_body, :list,
    default: [],
    doc: "the outputs whose body location is the whole body, never a JSON path in it"

  attr :target, :any, required: true
  attr :input_class, :string, required: true
  attr :select_class, :string, required: true

  attr :empty_note, :string,
    default: "Nothing is written: add a target.",
    doc: "what an empty To list means for this step"

  @doc "The To list: its rows, their errors and Add target."
  def list(assigns) do
    assigns =
      assign(assigns,
        list_error: list_error(assigns.errors),
        keyed?: Enum.any?(assigns.outputs, & &1.keyed?)
      )

    ~H"""
    <div id={"#{@prefix}-to"} class="space-y-1.5">
      <div class="flex items-center justify-between">
        <span class="block text-xs font-medium text-gray-700 dark:text-gray-300">To</span>
        <button
          type="button"
          id={"#{@prefix}-to-add"}
          phx-click="add_target"
          phx-target={@target}
          class="inline-flex items-center gap-1 px-2 py-0.5 text-xs font-medium rounded border border-gray-300 text-gray-700 hover:bg-gray-100 dark:border-gray-600 dark:text-gray-200 dark:hover:bg-gray-700"
        >
          <.icon name="hero-plus" class="w-3 h-3" /> Add target
        </button>
      </div>
      <p
        :if={@list_error}
        id={"#{@prefix}-to-error"}
        role="alert"
        class="flex items-start gap-1 text-xs font-medium text-red-700 dark:text-red-300"
      >
        <.icon name="hero-exclamation-circle" class="mt-px h-3.5 w-3.5 shrink-0" />
        {@list_error}
      </p>
      <p :if={@rows == []} id={"#{@prefix}-to-empty"} class="text-xs text-gray-500 dark:text-gray-300">
        {@empty_note}
      </p>
      <datalist :if={@keyed? and is_list(@key_suggestions)} id={"#{@prefix}-to-key-options"}>
        <option :for={name <- @key_suggestions} value={name} />
      </datalist>
      <datalist
        :for={{output, names} <- if(is_map(@key_suggestions), do: @key_suggestions, else: [])}
        id={"#{@prefix}-to-key-options-#{output}"}
      >
        <option :for={name <- names} value={name} />
      </datalist>
      <.row
        :for={{row, at} <- Enum.with_index(@rows)}
        prefix={@prefix}
        at={at}
        row={row}
        outputs={@outputs}
        side={@side}
        error={row_error(@errors, at)}
        hints={@hints}
        key_list={key_list(@prefix, @key_suggestions, row["output"])}
        paths={row["output"] not in @whole_body}
        target={@target}
        input_class={@input_class}
        select_class={@select_class}
      />
    </div>
    """
  end

  attr :prefix, :string, required: true
  attr :at, :integer, required: true
  attr :row, :map, required: true
  attr :outputs, :list, required: true
  attr :side, :string, required: true
  attr :error, :string, default: nil
  attr :hints, :map, required: true
  attr :key_list, :string, default: nil
  attr :paths, :boolean, default: true
  attr :target, :any, required: true
  attr :input_class, :string, required: true
  attr :select_class, :string, required: true

  defp row(assigns) do
    %{row: row, outputs: outputs, prefix: prefix, at: at} = assigns
    output = output_of(row, outputs)

    assigns =
      assign(assigns,
        dom: "#{prefix}-to-#{at}",
        output: output,
        keyed?: match?(%{keyed?: true}, output),
        kinds: kinds(row, assigns.side, outputs)
      )

    ~H"""
    <div
      id={@dom}
      data-output={@row["output"]}
      class={[
        "rounded border p-2 space-y-1.5",
        if(@error,
          do: "border-red-300 dark:border-red-700",
          else: "border-gray-200 dark:border-gray-700"
        )
      ]}
    >
      <div class="flex items-center gap-2">
        <select
          id={"#{@dom}-output"}
          name={"#{@dom}-output"}
          phx-change="targets"
          phx-target={@target}
          aria-label={"To row #{@at + 1}: output"}
          class={@select_class}
        >
          <option
            :for={output <- @outputs}
            value={output.name}
            title={output.description}
            selected={output.name == @row["output"]}
          >
            {output.label}
          </option>
          <option :if={is_nil(@output)} value={@row["output"]} selected>
            {@row["output"]} (not an output of this step)
          </option>
        </select>
        <input
          :if={@keyed?}
          type="text"
          id={"#{@dom}-key"}
          name={"#{@dom}-key"}
          value={@row["key"] || ""}
          list={@key_list}
          placeholder="Name (empty: all of them)"
          aria-label={"To row #{@at + 1}: name"}
          autocomplete="off"
          phx-change="targets"
          phx-debounce="300"
          phx-target={@target}
          class={[@input_class, "flex-1 min-w-0 font-mono"]}
        />
        <button
          type="button"
          id={"#{@dom}-remove"}
          phx-click="remove_target"
          phx-value-row={@at}
          phx-target={@target}
          aria-label={"Remove To row #{@at + 1}"}
          class="ml-auto p-1 text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
        >
          <.icon name="hero-trash" class="h-3 w-3" />
        </button>
      </div>
      <LocationPicker.grid id={"#{@dom}-locations"}>
        <LocationPicker.picker
          prefix={@dom}
          role="target"
          label="To"
          event="targets"
          kinds={@kinds}
          side={@side}
          settings={%{"target" => @row["to"]}}
          paths={@paths}
          hints={@hints}
          target={@target}
          input_class={@input_class}
        />
      </LocationPicker.grid>
      <p
        :if={@error}
        id={"#{@dom}-error"}
        role="alert"
        class="flex items-start gap-1 text-xs font-medium text-red-700 dark:text-red-300"
      >
        <.icon name="hero-exclamation-circle" class="mt-px h-3.5 w-3.5 shrink-0" />
        {@error}
      </p>
    </div>
    """
  end
end
