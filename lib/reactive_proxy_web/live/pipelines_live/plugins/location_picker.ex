defmodule ReactiveProxyWeb.PipelinesLive.Plugins.LocationPicker do
  @moduledoc """
  The From and To of a step editor (`TransformEditor`, `ScriptEditor`,
  `RequestEditor`): a
  place of the exchange (`ReactiveProxy.Plugins.Location`) picked as a
  kind (a select) and, for it, a name or a JSON path (a text field, with
  the source exchange's header and query names or body paths as
  suggestions, `hints/2`).

  A role (`"source"`, `"target"`) is stored in the step's settings as
  `%{"in" => kind, "name" | "path" => text}` (a variable may have both:
  its name and a path inside it, read or written, from a second field,
  the `-path` input), and left out when it is the
  default, the side's whole body, so a step that keeps it is stored as
  before. Only the kinds the step's side allows are offered
  (`Location.allowed/3`); one stored before a direction switch is shown,
  marked, and refused on save.

  The inputs are named `<prefix>-loc-<role>-in` and
  `<prefix>-loc-<role>-address` and report through the editor's own
  `location` event (or the one `event` names), which hands its params to
  `changed/4`. A caller that knows better than the side what fits (a row
  of a To list, `TargetList`) passes the `kinds` itself; the response
  status, one of them, takes no name. Changing the
  kind clears the field. A field reports alone (its own `phx-change`), so
  its kind is the one stored.
  """
  use ReactiveProxyWeb, :html

  @kinds [
    {"query", "Query parameter"},
    {"request_headers", "Request header"},
    {"request_body", "Request body"},
    {"response_headers", "Response header"},
    {"response_body", "Response body"},
    {"vars", "Variable"}
  ]

  @request_kinds ~w(query request_headers request_body vars)
  @bodies ["request_body", "response_body"]

  @doc """
  The kinds a role may name on a side, as `{value, label}`. `side` is the
  step's direction (`Runner.side_direction/2`): `"request"` in Before
  reads and writes the request only, `"response"` in After writes the
  response only, `"answer"` (the own Implementation steps, which make
  the response) reads and writes both (`Plugins.Location.allowed/3`).
  """
  @spec kinds(String.t(), String.t()) :: [{String.t(), String.t()}]
  def kinds("source", "response"), do: @kinds
  def kinds(_role, "answer"), do: @kinds
  def kinds(_role, "request"), do: only(@request_kinds)
  def kinds("target", "response"), do: only(~w(response_headers response_body vars))

  @doc """
  The kind a role names when nothing is stored: the side's whole body, and
  for an `answer` step the request body it reads and the response body it
  writes (`Plugins.Location.own_body/1`).
  """
  @spec default_body(String.t(), String.t()) :: String.t()
  def default_body("source", "answer"), do: "request_body"
  def default_body(_role, "answer"), do: "response_body"
  def default_body(_role, side), do: "#{side}_body"

  defp only(names), do: Enum.filter(@kinds, fn {kind, _label} -> kind in names end)

  @doc """
  The settings after a `location` event: `{:ok, settings}` with the role
  the changed input belongs to stored as typed (or dropped as the
  default), `:error` when the event is not a picker's.
  """
  @spec changed(map(), String.t(), map(), String.t()) :: {:ok, map()} | :error
  def changed(%{"_target" => [name]} = params, prefix, settings, side)
      when is_map_key(params, name) do
    with true <- String.starts_with?(name, "#{prefix}-loc-"),
         [role, part] <-
           name |> String.replace_prefix("#{prefix}-loc-", "") |> String.split("-", parts: 2),
         true <- role in ["source", "target"] and part in ["in", "address", "path"] do
      # A field's own change event carries the field alone: the kind is
      # then the one stored.
      kind =
        case Map.get(params, "#{prefix}-loc-#{role}-in") do
          kind when is_binary(kind) and kind != "" -> kind
          _absent -> stored_kind(settings, role, side)
        end

      # A field reports alone: the other field of a variable source keeps
      # what is stored.
      stored = Map.get(settings, role) || %{}

      {address, path} =
        case part do
          "in" ->
            {"", ""}

          "address" ->
            {Map.get(params, "#{prefix}-loc-#{role}-address", ""), stored_path(stored)}

          "path" ->
            {Map.get(stored, "name", ""), Map.get(params, "#{prefix}-loc-#{role}-path", "")}
        end

      {:ok, put(settings, role, kind, address, path, side)}
    else
      _ -> :error
    end
  end

  def changed(_params, _prefix, _settings, _side), do: :error

  defp stored_kind(settings, role, side) do
    case Map.get(settings, role) do
      %{"in" => kind} when is_binary(kind) -> kind
      _ -> default_body(role, side)
    end
  end

  defp stored_path(%{"in" => "vars", "path" => path}) when is_binary(path), do: path
  defp stored_path(_stored), do: ""

  defp put(settings, role, kind, address, path, side) do
    location =
      cond do
        kind in @bodies and address == "" ->
          %{"in" => kind}

        kind in @bodies ->
          %{"in" => kind, "path" => address}

        # The query or the headers without a name: all of them (a source).
        kind != "vars" and String.trim(address) == "" ->
          %{"in" => kind}

        kind == "vars" and String.trim(path) != "" ->
          %{"in" => kind, "name" => address, "path" => String.trim(path)}

        true ->
          %{"in" => kind, "name" => address}
      end

    if location == %{"in" => default_body(role, side)},
      do: Map.delete(settings, role),
      else: Map.put(settings, role, location)
  end

  @doc """
  The suggestions a field gets, by kind, as the `SuggestInput` hook reads
  them (JSON, or nil without any): the source exchange's header and query
  names (`PipelinesLive.NameHints`) and its bodies' JSON paths. Names
  only, never values.
  """
  @spec hints(map(), map()) :: %{String.t() => String.t() | nil}
  def hints(name_hints, json_paths) do
    encode = fn
      [] -> nil
      list -> Jason.encode!(list)
    end

    names = fn key -> name_hints |> Map.get(key, []) |> Enum.map(&elem(&1, 0)) end

    %{
      "query" => encode.(names.(:query)),
      "request_headers" => encode.(names.(:request_headers)),
      "response_headers" => encode.(names.(:response_headers)),
      "request_body" => encode.(Map.get(json_paths, :request, [])),
      "response_body" => encode.(Map.get(json_paths, :response, [])),
      "vars" => nil
    }
  end

  @doc """
  The role a save error is about (`"source"`, `"target"`), or nil: the
  plugins word a location's refusal as `Transform source: …`,
  `Script target: …`, or `Transform: a request step cannot read …` /
  `… cannot write …` for one its direction does not allow, and a Request
  step's as `Request: source: …` / `Request: target…`
  (`Plugins.Location.allowed/3`), and a row of its To list's as
  `Request: To row 2 (…): …` (`Pipelines.Targets`; a Validate's or a
  Script's row after `Validate: ` or `Script: `), a target shown at its
  row by `TargetList`. The pipeline editor leaves these out of
  the step's error box, since the picker shows them at its row.
  """
  @spec role_of_error(String.t()) :: String.t() | nil
  def role_of_error(message) when is_binary(message) do
    cond do
      String.starts_with?(message, ["Transform source:", "Script source:", "Request: source:"]) ->
        "source"

      String.starts_with?(message, [
        "Transform target:",
        "Script target:",
        "Request: target",
        "Request: To row",
        "Validate: To row",
        "Script: To row"
      ]) ->
        "target"

      not String.starts_with?(message, ["Transform: ", "Script: "]) ->
        nil

      String.contains?(message, "cannot read") ->
        "source"

      String.contains?(message, ["cannot write", "cannot be written"]) ->
        "target"

      true ->
        nil
    end
  end

  def role_of_error(_message), do: nil

  # At its row the error needs no "Transform target:" in front of it.
  defp shown_error(message) do
    case String.split(
           message,
           ~r/^(?:(?:Transform|Script)(?: source| target)?|Request: (?:source|target)): /,
           parts: 2
         ) do
      ["", <<first::utf8, rest::binary>>] -> String.upcase(<<first::utf8>>) <> rest
      _ -> message
    end
  end

  @doc "The first of `errors` about `role` (`role_of_error/1`), or nil."
  @spec error_for([String.t()], String.t()) :: String.t() | nil
  def error_for(errors, role), do: Enum.find(errors || [], &(role_of_error(&1) == role))

  # What the field asks for; a source may leave a query or header name
  # empty for all of them.
  defp placeholder("response_status", _role), do: nil
  defp placeholder(kind, _role) when kind in @bodies, do: "JSON path (empty: the whole body)"
  defp placeholder("vars", _role), do: "Variable name"
  defp placeholder("query", "source"), do: "Parameter name (empty: all of them)"
  defp placeholder("query", _role), do: "Parameter name"
  defp placeholder(_headers, "source"), do: "Header name (empty: all of them)"
  defp placeholder(_headers, _role), do: "Header name"

  # A symbol per kind, before the select.
  defp kind_icon("query"), do: "hero-link"
  defp kind_icon(kind) when kind in ["request_headers", "response_headers"], do: "hero-queue-list"
  defp kind_icon(kind) when kind in @bodies, do: "hero-document-text"
  defp kind_icon("vars"), do: "hero-variable"
  defp kind_icon("response_status"), do: "hero-hashtag"
  defp kind_icon(_kind), do: "hero-question-mark-circle"

  @doc """
  The grid the pickers sit in, one row each: label, symbol, kind and
  field in columns, so From and To line up and the field takes the rest of
  the width.
  """
  attr :id, :string, required: true
  slot :inner_block, required: true

  def grid(assigns) do
    ~H"""
    <div
      id={@id}
      class="mb-2 grid grid-cols-[auto_auto_auto_minmax(0,1fr)] items-center gap-x-1.5 gap-y-1.5"
    >
      {render_slot(@inner_block)}
    </div>
    """
  end

  attr :prefix, :string, required: true
  attr :role, :string, required: true
  attr :label, :string, required: true
  attr :side, :string, required: true
  attr :settings, :map, required: true
  attr :hints, :map, required: true
  attr :target, :any, required: true
  attr :input_class, :string, required: true

  attr :error, :string, default: nil, doc: "a save error about this role, shown under its row"

  attr :kinds, :list,
    default: nil,
    doc: "the kinds offered, as `{value, label}` (default: what the role may name on the side)"

  attr :event, :string, default: "location", doc: "the editor's event the inputs report through"

  attr :paths, :boolean,
    default: true,
    doc: "whether a body takes a JSON path (Transform) or is always whole (Script)"

  @doc "One role's picker: its label, the symbol of its kind, the kind select and the field."
  def picker(assigns) do
    location =
      case Map.get(assigns.settings, assigns.role) do
        %{"in" => _} = location -> location
        _ -> %{"in" => default_body(assigns.role, assigns.side)}
      end

    kind = location["in"]

    assigns =
      assign(assigns,
        kind: kind,
        body?: kind in @bodies,
        address:
          if(kind in @bodies,
            do: Map.get(location, "path", ""),
            else: Map.get(location, "name", "")
          ),
        kinds: assigns.kinds || kinds(assigns.role, assigns.side),
        custom_kinds?: assigns.kinds != nil,
        named?: kind != "response_status",
        var_path?: kind == "vars",
        var_path: Map.get(location, "path", ""),
        suggestions: Map.get(assigns.hints, kind),
        placeholder: placeholder(kind, assigns.role)
      )

    ~H"""
    <%!-- `contents`: the label, the symbol, the select and the field are
         cells of the grid around the pickers (`grid/1`), so the rows line up. --%>
    <div id={"#{@prefix}-loc-#{@role}"} class="contents">
      <span class="text-xs font-medium text-gray-700 dark:text-gray-300">
        {@label}
      </span>
      <.icon name={kind_icon(@kind)} class="h-4 w-4 shrink-0 text-gray-500 dark:text-gray-300" />
      <select
        id={"#{@prefix}-loc-#{@role}-in"}
        name={"#{@prefix}-loc-#{@role}-in"}
        phx-change={@event}
        phx-target={@target}
        aria-label={"#{@label}: kind"}
        aria-invalid={@error && "true"}
        aria-describedby={@error && "#{@prefix}-loc-#{@role}-error"}
        class={[
          "px-2 py-1 text-xs border rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:text-white",
          if(@error,
            do: "border-red-500 dark:border-red-500",
            else: "border-gray-300 dark:border-gray-600"
          )
        ]}
      >
        <option :for={{value, label} <- @kinds} value={value} selected={value == @kind}>
          {label}
        </option>
        <option :if={@kind not in Enum.map(@kinds, &elem(&1, 0))} value={@kind} selected>
          {@kind} {if(@custom_kinds?,
            do: "(does not fit here)",
            else: "(not allowed on the #{@side})"
          )}
        </option>
      </select>
      <span :if={@body? and not @paths} class="text-xs text-gray-500 dark:text-gray-300">
        the whole body
      </span>
      <span :if={not @named?} class="text-xs text-gray-500 dark:text-gray-300">
        the status code
      </span>
      <div :if={@named? and (not @body? or @paths)} class="relative min-w-0">
        <input
          type="text"
          id={"#{@prefix}-loc-#{@role}-address"}
          name={"#{@prefix}-loc-#{@role}-address"}
          value={@address}
          phx-change={@event}
          phx-debounce="300"
          phx-target={@target}
          phx-hook={@suggestions && "SuggestInput"}
          data-suggestions={@suggestions}
          autocomplete="off"
          aria-label={"#{@label}: name or path"}
          aria-invalid={@error && "true"}
          aria-describedby={@error && "#{@prefix}-loc-#{@role}-error"}
          placeholder={@placeholder}
          class={[@input_class, "font-mono", @error && "!border-red-500"]}
        />
        <div
          :if={@suggestions}
          id={"#{@prefix}-loc-#{@role}-address-suggestions"}
          phx-update="ignore"
          class="absolute left-0 top-full z-30 mt-1 min-w-full w-max max-w-[max(100%,24rem)]"
        >
        </div>
        <input
          :if={@var_path?}
          type="text"
          id={"#{@prefix}-loc-#{@role}-path"}
          name={"#{@prefix}-loc-#{@role}-path"}
          value={@var_path}
          phx-change={@event}
          phx-debounce="300"
          phx-target={@target}
          autocomplete="off"
          aria-label={"#{@label}: path inside the variable"}
          placeholder="path inside it, e.g. items.0 (optional)"
          class={[@input_class, "font-mono mt-1"]}
        />
      </div>
      <p
        :if={@error}
        id={"#{@prefix}-loc-#{@role}-error"}
        role="alert"
        class="col-span-full -mt-0.5 flex items-start gap-1 text-xs font-medium text-red-700 dark:text-red-300"
      >
        <.icon name="hero-exclamation-circle" class="mt-px h-3.5 w-3.5 shrink-0" />
        {shown_error(@error)}
      </p>
    </div>
    """
  end
end
