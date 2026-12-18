defmodule AlterneraWeb.Components.ConditionEditor do
  @moduledoc """
  The condition editor shared by the pipeline editor (`PipelinesLive.Editor`:
  the pipeline's match conditions and the conditions, **When**, of a
  choice's branches and a try's catches) and the tests editor
  (`TestsLive.Editor`: a test's match conditions).

  Conditions are held as a map of key to condition; a key is unique across
  the editor, so every event names a condition by its key alone and the
  editor finds it wherever it sits. Rows sort by the number a key ends in
  (`"0"`, `"item_3"`, `"cond_12"`), then by the key. A row's DOM id is
  `<id_prefix><key>` (`pipeline-condition-` by default, `condition-` in the
  tests editor), and each input's is the row's id, a dash and the
  condition field it edits.

  What differs between the owners is set by attributes of `rows/1`, never
  by the owner's name:

    * `name_key`: where a header or query condition keeps the name it is
      about, `"pattern"` (pipelines) or `"field"` (tests). `Matching` reads
      both.
    * `enabled_toggle?`: a per-row checkbox (`toggle_condition`, `key`); a
      condition without `"enabled"` is enabled.
    * `text_event`: text inputs report on `"blur"` or, debounced and on blur, on
      `"keyup"`.
    * `masking`/`value_states`: a header or query value the tenant's masking
      hides renders as `MaskedValue` (ref `condition:<key>`).
    * the `status` slot, given `{key, condition}`: whatever the owner shows
      beside the type (the tests editor's linked-exchange match badge).
    * `editing_field` and the `presence` slot: in a shared editing session
      a row is one field (`data-editing-node` its condition's `"_eid"`,
      `data-editing-field` this name), and the slot, given
      `{key, condition}`, draws who else is in it over the row (which is
      `relative`).

  Events, all sent to `target`:

    * `update_condition` (`key`, `field`, `value` as `phx-value-*`, from a
      radio's click or a text field's blur or keyup; or the client
      select's `client_condition[<key>]`);
    * `update_condition_operator` (a select named `operator_<key>`);
    * `update_condition_field` (an input named `condition[<key>][<field>]`,
      `_target` naming it: the fields of the `var` (with its `path`), `step`
      (`id`, `output`, `key`, `path`), `response_status`, `response_header`,
      `key_exchange` (`field`, `negate` as `"true"`/`"false"`, `value`)
      and `error` types);
    * `toggle_condition` (`key`), with `enabled_toggle?`;
    * `remove_condition` (`key`).

  The picker (`picker/1`) adds a condition: `add_condition` with
  `condition_type` for the match, `add_node_condition` with
  `node_condition_type[<owner>]` for a branch or catch (a change event
  carries only the input's name and value, so the owner is in the name).

  The operators each type offers are the ones `Alternera.Matching`
  evaluates (`Matching.Conditions`). A stored `"matches"` selects the
  operator `Matching.canonical_operator/2` reads it as.

  `host` is not offered: the host is the owner's own field. A stored host
  condition still renders, so it can be read, edited and removed. Body
  conditions are offered for the match only: a branch or catch is decided
  on the head (`Pipelines.FlowCheck`). `response_status` and
  `response_header` are offered in After, around the pivot and in On error only. The match's
  header type is labelled **Request Headers**, which tells it apart from
  **Response Header** in a branch.
  """
  use Phoenix.Component

  import AlterneraWeb.Components.Icon, only: [icon: 1]
  import Alternera.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias Alternera.Matching
  alias Alternera.Pipelines.Matcher
  alias Alternera.Plugin.Editor.HeaderSuggestions
  alias AlterneraWeb.Components.ClientCondition
  alias AlterneraWeb.Components.MaskedValue

  @match_types [
    {"URL Pattern", "url"},
    {"Path Pattern", "path"},
    {"Method", "method"},
    {"Protocol", "protocol"},
    {"Request Headers", "headers"},
    {"Query Parameters", "query"},
    {"Port", "port"},
    {"Client IP", "client_ip"},
    {"Client", "client"},
    {"Client Group", "client_group"},
    {"Client Scope", "client_scope"},
    {"Key Exchange", "key_exchange"}
  ]

  # A key exchange condition's connections and values, in the words the
  # Monitor and Quantum readiness use. The upstream connection is made
  # after the request side, so it is offered there too but refused on a
  # save (`Pipelines.FlowCheck`, the pipeline match), saying why.
  @key_exchange_fields [
    {"Client", "client"},
    {"Upstream (response side)", "upstream"}
  ]

  @key_exchange_values [
    {"Post-quantum", "post_quantum"},
    {"Classical (TLS 1.3)", "classical"},
    {"TLS 1.2", "tls12"},
    {"Not TLS", "none"}
  ]

  @body_types [
    {"Request Body", "request_body"},
    {"Request Body JSON", "request_body_json"},
    {"Request Body XML", "request_body_xml"}
  ]

  @node_types [
    {"Variable", "var"},
    {"Step Output", "step"},
    {"Input", "input"},
    {"Context", "context"},
    {"Response Status", "response_status"},
    {"Response Header", "response_header"},
    {"Error", "error"}
  ]

  # The node types that read the response, which the request side has not
  # got. A wrapper reads its inner parameters with the Input type.
  @response_types ~w(response_status response_header)

  # Types a stored condition can carry that no picker offers under this
  # name: the tests' spelling of headers, and the host condition the host
  # field replaced.
  @other_types [
    {"Header", "header"},
    {"Host Pattern", "host"}
  ]

  @var_operators [
    {"Equals", "equals"},
    {"Not equals", "not_equals"},
    {"Exists", "exists"},
    {"Not empty", "not_empty"},
    {"Contains", "contains"},
    {"Regex", "regex"}
  ]

  @status_operators [
    {"Equals", "equals"},
    {"In list", "in_list"},
    {"Class (5xx)", "class"},
    {"Range (500-599)", "range"}
  ]

  # Per type, the operators `Matching.Conditions` evaluates, in the order
  # the select lists them; the first is the default.
  @operators %{
    "url" => [
      {"Equals (exact match)", "equals"},
      {"Equals without query params", "equals_without_query"},
      {"Starts with", "starts_with"},
      {"Contains", "contains"},
      {"Wildcard (use *)", "wildcard"},
      {"Regex", "regex"}
    ],
    "host" => [
      {"Equals", "equals"},
      {"Wildcard (use *)", "wildcard"},
      {"Starts with", "starts_with"},
      {"Contains", "contains"},
      {"Regex", "regex"}
    ],
    "path" => [
      {"Equals without query params", "equals"},
      {"Equals with query params", "equals_with_query"},
      {"Starts with", "starts_with"},
      {"Contains", "contains"},
      {"Wildcard (use *)", "wildcard"},
      {"Regex", "regex"},
      {"Template (use {name})", "template"}
    ],
    "header" => [
      {"Equals", "equals"},
      {"Exists", "exists"},
      {"Contains", "contains"},
      {"Starts with", "starts_with"},
      {"Matches regex", "regex"},
      {"Wildcard (use *)", "wildcard"}
    ],
    "client_ip" => [
      {"Equals", "equals"},
      {"Starts with", "starts_with"},
      {"Contains", "contains"},
      {"Regex", "regex"},
      {"Wildcard (use *)", "wildcard"},
      {"In List", "in_list"}
    ],
    "request_body" => [
      {"Contains", "contains"},
      {"Equals (exact match)", "equals"},
      {"Regex", "regex"}
    ]
  }

  @error_fields ~w(type message step_id status target attempt outputs step request response cause)

  @input_class "alternera-input-sm w-full"
  # A condition field's caption (`captioned/1`), as the pipeline's
  # parameters caption theirs.
  @caption_class "truncate text-xs text-gray-600 dark:text-gray-300"

  @doc """
  The types the match offers, `{label, type}`. `header_type:` names the
  type a header condition is stored as (`"headers"` by default; the tests
  editor stores `"header"`, which its masking reads). `client_group: false`,
  `client_scope: false` and `key_exchange: false` leave those types out.
  """
  @spec match_types(keyword()) :: [{String.t(), String.t()}]
  def match_types(opts \\ []) do
    header_type = Keyword.get(opts, :header_type, "headers")
    client_group? = Keyword.get(opts, :client_group, true)
    client_scope? = Keyword.get(opts, :client_scope, true)
    key_exchange? = Keyword.get(opts, :key_exchange, true)

    (@match_types ++ @body_types)
    |> Enum.reject(fn {_label, type} ->
      (type == "client_group" and not client_group?) or
        (type == "client_scope" and not client_scope?) or
        (type == "key_exchange" and not key_exchange?)
    end)
    |> Enum.map(fn
      {_label, "headers"} when header_type == "header" -> {"Header", "header"}
      type -> type
    end)
  end

  @doc """
  The types a branch or catch offers on `side` (`"request"`, `"answer"`,
  `"response"`, `"on_error"`, `PipelinesLive.EditorTree.side_of/2`): the
  match's head types and `Matcher.node_condition_types/0`, the response
  types in After, around the pivot and in On error only
  (`Pipelines.FlowCheck` refuses them in Before and among the own
  Implementation steps).
  """
  @spec node_types(String.t() | nil) :: [{String.t(), String.t()}]
  def node_types(side) do
    known = Matcher.node_condition_types()

    @match_types ++
      Enum.filter(@node_types, fn {_label, type} ->
        type in known and not (type in @response_types and side in ["request", "answer"])
      end)
  end

  @doc "The operators a condition type offers, `{label, operator}`, the default first."
  @spec operators(String.t() | nil) :: [{String.t(), String.t()}]
  def operators(type) when type in ["headers", "query"], do: @operators["header"]
  def operators(type), do: Map.get(@operators, type, [])

  @doc "The label of a condition type."
  @spec type_label(String.t() | nil) :: String.t()
  def type_label(type) do
    case Enum.find(
           @match_types ++ @body_types ++ @node_types ++ @other_types,
           &(elem(&1, 1) == type)
         ) do
      {label, _type} -> label
      nil -> type || "Condition"
    end
  end

  # The label in a picker: the body types say what choosing them costs
  # before they are chosen.
  defp picker_label(label, type) do
    if Matcher.body_condition?(%{"type" => type}),
      do: label <> " (holds the body in memory)",
      else: label
  end

  @doc """
  The condition a new row of `type` starts as. `name_key` is where a header
  or query condition keeps its name (see `rows/1`): with `"pattern"` it
  starts as a presence check, with `"field"` as an `equals` with an empty
  value, which the tests editor fills from the linked exchange once a name
  is typed (an empty value is a presence check too).
  """
  @spec default_condition(String.t(), String.t()) :: map()
  def default_condition(type, name_key \\ "pattern")

  def default_condition("url", _name_key),
    do: %{"type" => "url", "pattern" => "", "operator" => "equals_without_query"}

  def default_condition("path", _name_key),
    do: %{"type" => "path", "pattern" => "", "operator" => "equals"}

  def default_condition("host", _name_key),
    do: %{"type" => "host", "pattern" => "", "operator" => "equals"}

  def default_condition("method", _name_key), do: %{"type" => "method", "value" => "GET"}
  def default_condition("protocol", _name_key), do: %{"type" => "protocol", "value" => "https"}

  def default_condition(type, "field") when type in ["header", "headers", "query"],
    do: %{"type" => type, "field" => "", "operator" => "equals", "value" => ""}

  def default_condition(type, name_key) when type in ["header", "headers", "query"],
    do: %{"type" => type, name_key => "", "operator" => "exists"}

  def default_condition("port", _name_key), do: %{"type" => "port", "value" => ""}

  def default_condition("client_ip", _name_key),
    do: %{"type" => "client_ip", "pattern" => "", "operator" => "equals"}

  def default_condition("client", _name_key), do: %{"type" => "client", "value" => ""}

  def default_condition("client_group", _name_key),
    do: %{"type" => "client_group", "value" => ""}

  def default_condition("client_scope", _name_key),
    do: %{"type" => "client_scope", "value" => ""}

  def default_condition("key_exchange", _name_key),
    do: %{"type" => "key_exchange", "field" => "client", "value" => "post_quantum"}

  # The body types take the shape `Matching.Body` reads.
  def default_condition("request_body", _name_key),
    do: %{"type" => "request_body", "operator" => "contains", "value" => ""}

  def default_condition("request_body_json", _name_key),
    do: %{"type" => "request_body_json", "json_path" => "", "expected_value" => ""}

  def default_condition("request_body_xml", _name_key),
    do: %{"type" => "request_body_xml", "xpath" => "", "expected_value" => ""}

  def default_condition("var", _name_key),
    do: %{"type" => "var", "name" => "", "operator" => "equals", "value" => ""}

  def default_condition("step", _name_key),
    do: %{"type" => "step", "id" => "", "output" => "", "operator" => "equals", "value" => ""}

  def default_condition("input", _name_key),
    do: %{"type" => "input", "name" => "", "operator" => "equals", "value" => ""}

  def default_condition("context", _name_key),
    do: %{"type" => "context", "name" => "", "operator" => "equals", "value" => ""}

  def default_condition("response_status", _name_key),
    do: %{"type" => "response_status", "operator" => "class", "value" => "5xx"}

  def default_condition("response_header", _name_key),
    do: %{"type" => "response_header", "name" => "", "operator" => "equals", "value" => ""}

  def default_condition("error", _name_key),
    do: %{"type" => "error", "name" => "type", "operator" => "equals", "value" => ""}

  def default_condition(type, _name_key), do: %{"type" => type, "value" => ""}

  @doc """
  The number a condition key ends in (`"0"`, `"item_3"`, `"cond_12"`), or 0
  for a key without one. For an owner that numbers its next key.
  """
  @spec key_number(term()) :: non_neg_integer()
  def key_number(key) do
    case Regex.run(~r/(\d+)$/, to_string(key), capture: :all_but_first) do
      [number] -> String.to_integer(number)
      nil -> 0
    end
  end

  @doc """
  The "Add condition..." select. With `owner` nil it is the match's
  (`condition_type`, `add_condition`); otherwise a branch's or catch's
  (`node_condition_type[<owner>]`, `add_node_condition`). `hook` overrides
  the client hook that returns the select to its placeholder after a pick.
  """
  attr :id, :string, required: true
  attr :owner, :string, default: nil
  attr :types, :list, required: true
  attr :target, :any, required: true
  attr :aria_label, :string, default: "Add condition"
  attr :hook, :string, default: nil

  def picker(assigns) do
    ~H"""
    <select
      id={@id}
      phx-hook={@hook || (@owner && "ResetPicker")}
      phx-change={if @owner, do: "add_node_condition", else: "add_condition"}
      phx-target={@target}
      name={if @owner, do: "node_condition_type[#{@owner}]", else: "condition_type"}
      aria-label={@aria_label}
      class="alternera-input-xs"
    >
      <option value="" selected>Add condition...</option>
      <option :for={{label, value} <- @types} value={value}>
        {picker_label(label, value)}
      </option>
    </select>
    """
  end

  @doc """
  The condition rows, each with its type, its fields and a remove button.

  See the module documentation for what `id_prefix`, `name_key`,
  `enabled_toggle`, `text_event`, `masking`/`value_states` and the
  `status` slot change. `numbered_labels` names each row's controls for a
  screen reader by position and type ("Remove condition 2: Method"), which
  is what tells two conditions of the same type apart. `name_suggestions`
  maps a header or query type to names offered under its name field; `errors`
  maps a key to a message shown under a body condition's path.
  `editing_field` marks each row as one field of an editing session, and
  `presence` draws who is in it.
  """
  attr :conditions, :map, required: true
  attr :target, :any, required: true
  attr :client_options, :list, default: []
  attr :class, :string, default: "space-y-2"
  attr :id_prefix, :string, default: "pipeline-condition-"
  attr :name_key, :string, default: "pattern", values: ~w(pattern field)
  attr :enabled_toggle, :boolean, default: false
  attr :text_event, :string, default: "blur", values: ~w(blur keyup)
  attr :numbered_labels, :boolean, default: false
  attr :masking, :map, default: nil
  attr :value_states, :map, default: %{}
  attr :name_suggestions, :map, default: %{}
  attr :errors, :map, default: %{}
  attr :editing_field, :string, default: nil

  attr :steps_before, :list,
    default: [],
    doc:
      "the earlier steps a `step` condition may read, `%{id, outputs}` (`EditorTree.steps_before/2`)"

  slot :status, doc: "rendered beside a row's type with `{key, condition}`"
  slot :presence, doc: "rendered over a row with `{key, condition}`, with `editing_field`"

  def rows(assigns) do
    assigns =
      assigns
      |> assign(:entries, assigns.conditions |> sorted() |> Enum.with_index(1))
      |> assign(:opts, %{
        prefix: assigns.id_prefix,
        name_key: assigns.name_key,
        text_event: assigns.text_event,
        numbered: assigns.numbered_labels,
        masking: assigns.masking,
        value_states: assigns.value_states,
        name_suggestions: assigns.name_suggestions,
        errors: assigns.errors,
        target: assigns.target,
        client_options: assigns.client_options,
        steps_before: assigns.steps_before
      })

    ~H"""
    <div class={@class}>
      <div
        :for={{{key, condition}, index} <- @entries}
        id={"#{@id_prefix}#{key}"}
        data-condition-type={condition["type"]}
        data-palette-scope={"condition #{index}: #{type_label(condition["type"])}"}
        data-editing-node={@editing_field && condition["_eid"]}
        data-editing-field={@editing_field && condition["_eid"] && @editing_field}
        class={[
          "alternera-field-group relative",
          (@enabled_toggle and not enabled?(condition)) && "opacity-50"
        ]}
      >
        <div class="flex items-center justify-between mb-2">
          <div class="flex items-center gap-2 min-w-0">
            <input
              :if={@enabled_toggle}
              type="checkbox"
              id={"#{@id_prefix}#{key}-enabled"}
              checked={enabled?(condition)}
              phx-click="toggle_condition"
              phx-value-key={key}
              phx-target={@target}
              aria-label={control_label("Enable condition", index, condition, @numbered_labels)}
              class="alternera-check"
            />
            <span class={[
              "text-xs font-medium",
              if(@enabled_toggle and not enabled?(condition),
                do: "text-gray-600 dark:text-gray-300 line-through",
                else: "text-gray-700 dark:text-gray-300"
              )
            ]}>
              {type_label(condition["type"])}
            </span>
            {render_slot(@status, {key, condition})}
          </div>
          <button
            id={"#{@id_prefix}#{key}-remove"}
            aria-label={control_label("Remove condition", index, condition, @numbered_labels)}
            type="button"
            phx-click="remove_condition"
            phx-value-key={key}
            phx-target={@target}
            class="text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
          >
            <.icon name="hero-trash" class="h-3 w-3" />
          </button>
        </div>
        <.fields key={key} index={index} condition={condition} opts={@opts} />
        {render_slot(@presence, {key, condition})}
      </div>
    </div>
    """
  end

  defp enabled?(condition), do: Map.get(condition, "enabled", true) not in [false, "false"]

  defp control_label(text, _index, _condition, false), do: text

  defp control_label(text, index, condition, true),
    do: "#{text} #{index}: #{type_label(condition["type"])}"

  defp sorted(conditions) when is_map(conditions) do
    Enum.sort_by(conditions, fn {key, _condition} -> {key_number(key), to_string(key)} end)
  end

  defp sorted(_conditions), do: []

  defp text_event_attrs("keyup"),
    do: [
      {"phx-keyup", "update_condition"},
      {"phx-blur", "update_condition"},
      {"phx-debounce", "300"}
    ]

  defp text_event_attrs(_blur), do: [{"phx-blur", "update_condition"}]

  # Operators that compare with no value: the value field is hidden.
  defp valueless?(operator), do: operator in ["exists", "not_empty"]

  # The operator a select shows: the stored one as `Matching` reads it, else
  # the type's default.
  defp selected_operator(condition, options) do
    type = Map.get(condition, "type")

    case Map.get(condition, "operator") || Map.get(condition, "comparison") do
      nil -> options |> List.first({nil, nil}) |> elem(1)
      operator -> Matching.canonical_operator(type, operator)
    end
  end

  attr :key, :string, required: true
  attr :index, :integer, required: true
  attr :condition, :map, required: true
  attr :opts, :map, required: true

  defp fields(%{condition: %{"type" => "method"}} = assigns) do
    ~H"""
    <div class="flex flex-wrap gap-2">
      <div
        :for={method <- ~w(GET POST PUT PATCH DELETE HEAD OPTIONS)}
        class="flex items-center"
      >
        <label class="flex items-center cursor-pointer">
          <input
            type="radio"
            name={"method_condition_#{@key}"}
            value={method}
            checked={Map.get(@condition, "value") == method}
            phx-click="update_condition"
            phx-value-key={@key}
            phx-value-field="value"
            phx-value-value={method}
            phx-target={@opts.target}
            class="alternera-radio mr-1"
          />
          <span class="text-sm text-gray-700 dark:text-gray-300">{method}</span>
        </label>
      </div>
    </div>
    """
  end

  defp fields(%{condition: %{"type" => "protocol"}} = assigns) do
    ~H"""
    <div class="flex items-center space-x-2">
      <label :for={{value, label} <- [{"http", "HTTP"}, {"https", "HTTPS"}]} class="flex items-center">
        <input
          type="radio"
          name={"protocol_condition_#{@key}"}
          value={value}
          checked={Map.get(@condition, "value") == value}
          phx-click="update_condition"
          phx-value-key={@key}
          phx-value-field="value"
          phx-value-value={value}
          phx-target={@opts.target}
          class="alternera-radio mr-1"
        /> {label}
      </label>
    </div>
    """
  end

  defp fields(%{condition: %{"type" => "url"}} = assigns) do
    ~H"""
    <div class="space-y-2">
      <.operator_select
        key={@key}
        index={@index}
        condition={@condition}
        opts={@opts}
        label="URL match operator"
        caption="Operator"
      />
      <.text_input
        key={@key}
        field="pattern"
        condition={@condition}
        opts={@opts}
        aria_label="URL"
        caption="URL"
        placeholder="e.g., https://api.example.com/v1/users"
      />
    </div>
    """
  end

  defp fields(%{condition: %{"type" => type}} = assigns) when type in ["path", "host"] do
    assigns =
      assign(assigns,
        placeholder:
          if(type == "path",
            do: "e.g., /api/* or /orders-sapi/v1/ping",
            else: "e.g., *.example.com or api.example.com"
          ),
        noun: if(type == "path", do: "Path", else: "Host")
      )

    ~H"""
    <div>
      <%!-- The operator goes under the pattern where the two do not fit
           side by side, rather than squeezing it. --%>
      <div class="flex flex-wrap gap-2">
        <.text_input
          key={@key}
          field="pattern"
          condition={@condition}
          opts={@opts}
          aria_label={"#{@noun} pattern"}
          caption="Pattern"
          placeholder={@placeholder}
          wrapper_class="grow basis-48"
        />
        <.operator_select
          key={@key}
          index={@index}
          condition={@condition}
          opts={@opts}
          label={"#{@noun} match operator"}
          caption="Operator"
        />
      </div>
      <p
        :if={@noun == "Path" and Map.get(@condition, "operator") == "template"}
        class="mt-1 text-xs text-gray-500 dark:text-gray-400"
      >
        Literal segments and parameters, e.g. <code>/orders/&lbrace;id&rbrace;</code>.
        A parameter matches one segment; case counts and a trailing slash does not.
        Steps read its value as <code>$&lbrace;path.id&rbrace;</code>, the location
        Path parameter, or <code>req.path_params.id</code> in a script.
      </p>
    </div>
    """
  end

  defp fields(%{condition: %{"type" => type}} = assigns)
       when type in ["header", "headers", "query"] do
    name_key = assigns.opts.name_key
    recorded = Map.get(assigns.opts.name_suggestions, type, [])
    operator = selected_operator(assigns.condition, operators(type))

    # A header condition offers the recorded names, then the common
    # request headers, and the typical values of the header it names.
    {names, values} =
      if type == "query",
        do: {recorded, nil},
        else:
          {HeaderSuggestions.names(:request, recorded),
           HeaderSuggestions.values(:request, to_text(Map.get(assigns.condition, name_key)))}

    assigns =
      assign(assigns,
        name_key: name_key,
        names: names,
        values: values,
        noun: if(type == "query", do: "Parameter name", else: "Header name"),
        exists?: operator == "exists",
        value_state: value_state(assigns.opts, assigns.key),
        caption_class: @caption_class
      )

    ~H"""
    <div class="grid grid-cols-1 sm:grid-cols-3 gap-2">
      <.text_input
        key={@key}
        field={@name_key}
        condition={@condition}
        opts={@opts}
        aria_label={@noun}
        caption={@noun}
        placeholder={@noun}
        suggestions={@names}
      />
      <.operator_select
        key={@key}
        index={@index}
        condition={@condition}
        opts={@opts}
        label={"#{@noun |> String.replace(" name", "")} match operator"}
        caption="Operator"
      />
      <div :if={not @exists? and @value_state == :masked} class="flex flex-col gap-0.5 min-w-0">
        <span class={@caption_class}>Value</span>
        <MaskedValue.masked_value
          id={"#{@opts.prefix}#{@key}-value"}
          ref={"condition:#{@key}"}
          masking={@opts.masking}
          target={@opts.target}
        />
      </div>
      <div :if={not @exists? and @value_state != :masked} class="flex flex-col gap-0.5 min-w-0">
        <label for={"#{@opts.prefix}#{@key}-value"} class={@caption_class}>Value</label>
        <div class="flex items-center gap-1 min-w-0">
          <.text_input
            key={@key}
            field="value"
            condition={@condition}
            opts={@opts}
            aria_label="Value"
            suggestions={@values}
            placeholder={
              if(@value_state == :open and not @opts.masking.permitted,
                do: "Enter a new value (stored value hidden)",
                else: "Value"
              )
            }
            class={["min-w-0", @value_state == :open && "border-amber-400 dark:border-amber-500"]}
          />
          <MaskedValue.open_control
            :if={@value_state == :open}
            id={"#{@opts.prefix}#{@key}-value"}
            ref={"condition:#{@key}"}
            masking={@opts.masking}
            target={@opts.target}
          />
        </div>
      </div>
    </div>
    """
  end

  defp fields(%{condition: %{"type" => "port"}} = assigns) do
    ~H"""
    <.text_input
      key={@key}
      field="value"
      type="number"
      condition={@condition}
      opts={@opts}
      aria_label="Port"
      caption="Port"
      placeholder="e.g., 8080, 443"
    />
    """
  end

  defp fields(%{condition: %{"type" => "client_ip"}} = assigns) do
    ~H"""
    <div class="grid grid-cols-2 gap-2">
      <.operator_select
        key={@key}
        index={@index}
        condition={@condition}
        opts={@opts}
        label="Client IP match operator"
        caption="Operator"
      />
      <.text_input
        key={@key}
        field="pattern"
        condition={@condition}
        opts={@opts}
        aria_label="Client IP"
        caption="Client IP"
        placeholder="e.g., 192.168.1.100 or 192.168.*"
      />
    </div>
    """
  end

  defp fields(%{condition: %{"type" => "client"}} = assigns) do
    assigns = assign(assigns, :input_class, @input_class)

    ~H"""
    <ClientCondition.select
      key={@key}
      value={Map.get(@condition, "value")}
      options={@opts.client_options}
      target={@opts.target}
      label={if(@opts.numbered, do: "Client for condition #{@index}", else: "Client")}
      class={@input_class}
    />
    """
  end

  defp fields(%{condition: %{"type" => "client_group"}} = assigns) do
    ~H"""
    <.text_input
      key={@key}
      field="value"
      condition={@condition}
      opts={@opts}
      aria_label={
        if(@opts.numbered, do: "Client group for condition #{@index}", else: "Client group")
      }
      caption="Client group"
      placeholder="e.g., partners"
    />
    """
  end

  defp fields(%{condition: %{"type" => "client_scope"}} = assigns) do
    ~H"""
    <.text_input
      key={@key}
      field="value"
      condition={@condition}
      opts={@opts}
      aria_label={
        if(@opts.numbered, do: "Client scope for condition #{@index}", else: "Client scope")
      }
      caption="Client scope"
      placeholder="e.g., orders:write"
    />
    """
  end

  defp fields(%{condition: %{"type" => "key_exchange"}} = assigns) do
    assigns =
      assign(assigns, fields: @key_exchange_fields, values: @key_exchange_values)

    # Reads as a sentence: Client · is not · Post-quantum. `negate` is
    # posted as "true"/"false"; the owners store it as a boolean.
    assigns =
      assign(assigns, negate: if(Matching.negated?(assigns.condition), do: "true", else: "false"))

    ~H"""
    <div class="grid grid-cols-1 sm:grid-cols-[1fr_auto_1fr] gap-2">
      <.field_select
        key={@key}
        field="field"
        condition={@condition}
        opts={@opts}
        label="Connection"
        options={@fields}
        default="client"
      />
      <.field_select
        key={@key}
        field="negate"
        condition={Map.put(@condition, "negate", @negate)}
        opts={@opts}
        label="Is"
        options={[{"is", "false"}, {"is not", "true"}]}
        default="false"
      />
      <.field_select
        key={@key}
        field="value"
        condition={@condition}
        opts={@opts}
        label="Key exchange"
        options={@values}
        default="post_quantum"
      />
    </div>
    """
  end

  defp fields(%{condition: %{"type" => "request_body"}} = assigns) do
    ~H"""
    <div class="flex space-x-2">
      <.operator_select
        key={@key}
        index={@index}
        condition={@condition}
        opts={@opts}
        label="Request body match operator"
        caption="Operator"
      />
      <.text_input
        key={@key}
        field="value"
        condition={@condition}
        opts={@opts}
        aria_label="Text to match in the request body"
        caption="Text"
        placeholder="Text to match in request body"
        wrapper_class="flex-1"
      />
    </div>
    """
  end

  defp fields(%{condition: %{"type" => type}} = assigns)
       when type in ["request_body_json", "request_body_xml"] do
    json? = type == "request_body_json"

    assigns =
      assign(assigns,
        path_field: if(json?, do: "json_path", else: "xpath"),
        json?: json?,
        error: Map.get(assigns.opts.errors, assigns.key)
      )

    ~H"""
    <div class="space-y-2">
      <div>
        <.text_input
          key={@key}
          field={@path_field}
          condition={@condition}
          opts={@opts}
          aria_label={if @json?, do: "JSON path", else: "XPath"}
          caption={if @json?, do: "JSON path", else: "XPath"}
          placeholder={
            if @json?,
              do: "JSON path (e.g., $.user.role)",
              else: "XPath (e.g., //user/@role or //*[local-name()='identifier'])"
          }
          class={@error && "alternera-input-error"}
        />
        <p
          :if={@error}
          id={"#{@opts.prefix}#{@key}-#{@path_field}-error"}
          class="mt-1 text-xs text-red-600 dark:text-red-400"
        >
          <.icon name="hero-exclamation-circle" class="h-3 w-3 inline" />
          {@error}
        </p>
      </div>
      <.text_input
        key={@key}
        field="expected_value"
        condition={@condition}
        opts={@opts}
        aria_label="Expected value"
        caption="Expected value"
        placeholder="Expected value (leave empty to check existence)"
        class="font-mono"
      />
    </div>
    """
  end

  # An input of the call the pipeline runs in (`Pipelines.CallInputs`), or
  # a context value a pipeline around it wrote (spec 063): read as a
  # variable is.
  defp fields(%{condition: %{"type" => type}} = assigns) when type in ["input", "context"] do
    assigns =
      assign(assigns,
        operators: @var_operators,
        name_label: if(type == "context", do: "Context", else: "Input"),
        path_label:
          if(type == "context", do: "Path inside the value", else: "Path inside the input")
      )

    valueless? = valueless?(Map.get(assigns.condition, "operator", "equals"))
    assigns = assign(assigns, :valueless?, valueless?)

    # Name, path and operator on one line (and the value when the operator
    # takes one), not wrapped over two.
    ~H"""
    <div class={[
      "grid grid-cols-1 gap-2",
      if(@valueless?, do: "sm:grid-cols-3", else: "sm:grid-cols-4")
    ]}>
      <.field_input
        key={@key}
        field="name"
        condition={@condition}
        opts={@opts}
        label={@name_label}
        placeholder="name"
      />
      <.field_input
        key={@key}
        field="path"
        condition={@condition}
        opts={@opts}
        label={@path_label}
        placeholder="path, e.g. items.0.sku (optional)"
      />
      <.field_select
        key={@key}
        field="operator"
        condition={@condition}
        opts={@opts}
        label="Operator"
        options={@operators}
        default="equals"
      />
      <.field_input
        :if={not valueless?(Map.get(@condition, "operator", "equals"))}
        key={@key}
        field="value"
        condition={@condition}
        opts={@opts}
        label="Value"
        placeholder="value"
      />
    </div>
    """
  end

  defp fields(%{condition: %{"type" => "var"}} = assigns) do
    assigns = assign(assigns, :operators, @var_operators)
    valueless? = valueless?(Map.get(assigns.condition, "operator", "equals"))
    assigns = assign(assigns, :valueless?, valueless?)

    # Name, path and operator on one line (and the value when the operator
    # takes one), not wrapped over two.
    ~H"""
    <div class={[
      "grid grid-cols-1 gap-2",
      if(@valueless?, do: "sm:grid-cols-3", else: "sm:grid-cols-4")
    ]}>
      <.field_input
        key={@key}
        field="name"
        condition={@condition}
        opts={@opts}
        label="Variable"
        placeholder="name"
      />
      <.field_input
        key={@key}
        field="path"
        condition={@condition}
        opts={@opts}
        label="Path inside the variable"
        placeholder="path, e.g. items.0.sku (optional)"
      />
      <.field_select
        key={@key}
        field="operator"
        condition={@condition}
        opts={@opts}
        label="Operator"
        options={@operators}
        default="equals"
      />
      <.field_input
        :if={not valueless?(Map.get(@condition, "operator", "equals"))}
        key={@key}
        field="value"
        condition={@condition}
        opts={@opts}
        label="Value"
        placeholder="value"
      />
    </div>
    """
  end

  # An earlier step's output (`Plugin.StepOutputs`): the step and the
  # output picked from `steps_before`, a key for an output that takes one
  # (a header, a named output), a path inside it, then as a variable.
  defp fields(%{condition: %{"type" => "step"}} = assigns) do
    steps = assigns.opts.steps_before
    id = to_text(Map.get(assigns.condition, "id"))
    output = to_text(Map.get(assigns.condition, "output"))
    outputs = Enum.find_value(steps, [], &(&1.id == id && &1.outputs))
    meta = Enum.find(outputs, &(&1.name == output))

    assigns =
      assign(assigns,
        operators: @var_operators,
        step_options:
          choices(
            Enum.map(steps, &{&1.id, &1.id}),
            id,
            "Pick a step",
            "not a step before this one"
          ),
        output_options:
          choices(
            Enum.map(outputs, &{&1.label, &1.name}),
            output,
            "Pick an output",
            "not an output of this step"
          ),
        keyed?: if(meta, do: meta.keyed?, else: is_binary(Map.get(assigns.condition, "key"))),
        key_label: if(output == "headers", do: "Header name", else: "Output name"),
        keys: if(meta, do: Map.get(meta, :keys, []), else: []),
        no_steps?: steps == [] and id == ""
      )

    ~H"""
    <p
      :if={@no_steps?}
      id={"#{@opts.prefix}#{@key}-no-steps"}
      class="mb-2 text-xs text-gray-500 dark:text-gray-300"
    >
      No step before this one leaves an output to read.
    </p>
    <div class="grid grid-cols-1 sm:grid-cols-2 gap-2">
      <.field_select
        key={@key}
        field="id"
        condition={@condition}
        opts={@opts}
        label="Step"
        options={@step_options}
        default=""
      />
      <.field_select
        key={@key}
        field="output"
        condition={@condition}
        opts={@opts}
        label="Output"
        options={@output_options}
        default=""
      />
      <.field_input
        :if={@keyed?}
        key={@key}
        field="key"
        condition={@condition}
        opts={@opts}
        label={@key_label}
        placeholder={if @key_label == "Header name", do: "e.g. etag", else: "name"}
        suggestions={@keys}
      />
      <.field_input
        key={@key}
        field="path"
        condition={@condition}
        opts={@opts}
        label="Path inside it"
        placeholder="path, e.g. items.0.sku (optional)"
      />
      <.field_select
        key={@key}
        field="operator"
        condition={@condition}
        opts={@opts}
        label="Operator"
        options={@operators}
        default="equals"
      />
      <.field_input
        :if={not valueless?(Map.get(@condition, "operator", "equals"))}
        key={@key}
        field="value"
        condition={@condition}
        opts={@opts}
        label="Value"
        placeholder="value"
      />
    </div>
    """
  end

  defp fields(%{condition: %{"type" => "response_status"}} = assigns) do
    assigns = assign(assigns, :operators, @status_operators)

    ~H"""
    <div class="grid grid-cols-1 sm:grid-cols-2 gap-2">
      <.field_select
        key={@key}
        field="operator"
        condition={@condition}
        opts={@opts}
        label="Operator"
        options={@operators}
        default="equals"
      />
      <.field_input
        key={@key}
        field="value"
        condition={@condition}
        opts={@opts}
        label="Status"
        placeholder="e.g. 404, 500|502, 5xx or 500-599"
      />
    </div>
    """
  end

  defp fields(%{condition: %{"type" => "response_header"}} = assigns) do
    assigns =
      assign(assigns,
        operators: @var_operators,
        names: HeaderSuggestions.names(:response),
        values: HeaderSuggestions.values(:response, to_text(Map.get(assigns.condition, "name")))
      )

    ~H"""
    <div class="grid grid-cols-1 sm:grid-cols-3 gap-2">
      <.field_input
        key={@key}
        field="name"
        condition={@condition}
        opts={@opts}
        label="Header name"
        placeholder="e.g. content-type"
        suggestions={@names}
      />
      <.field_select
        key={@key}
        field="operator"
        condition={@condition}
        opts={@opts}
        label="Operator"
        options={@operators}
        default="equals"
      />
      <.field_input
        :if={not valueless?(Map.get(@condition, "operator", "equals"))}
        key={@key}
        field="value"
        condition={@condition}
        opts={@opts}
        label="Value"
        suggestions={@values}
        placeholder="value"
      />
    </div>
    """
  end

  defp fields(%{condition: %{"type" => "error"}} = assigns) do
    assigns =
      assigns
      |> assign(:operators, @var_operators)
      |> assign(:names, Enum.map(@error_fields, &{&1, &1}))

    ~H"""
    <div class="grid grid-cols-1 sm:grid-cols-3 gap-2">
      <.field_select
        key={@key}
        field="name"
        condition={@condition}
        opts={@opts}
        label="Error field"
        options={@names}
        default="type"
      />
      <.field_input
        :if={Map.get(@condition, "name") == "outputs"}
        key={@key}
        field="key"
        condition={@condition}
        opts={@opts}
        label="Output"
        placeholder="a variable a To row writes"
      />
      <.field_input
        :if={Map.get(@condition, "name") in ~w(step request response cause)}
        key={@key}
        field="path"
        condition={@condition}
        opts={@opts}
        label="Path"
        placeholder={
          if Map.get(@condition, "name") == "cause",
            do: "path, e.g. type or response.status",
            else: "path, e.g. status or body.error.code (optional)"
        }
      />
      <.field_select
        key={@key}
        field="operator"
        condition={@condition}
        opts={@opts}
        label="Operator"
        options={@operators}
        default="equals"
      />
      <.field_input
        :if={not valueless?(Map.get(@condition, "operator", "equals"))}
        key={@key}
        field="value"
        condition={@condition}
        opts={@opts}
        label="Value"
        placeholder="value"
      />
    </div>
    """
  end

  # A type this editor has no fields for: its pattern as text, so the row
  # can still be read and removed.
  defp fields(assigns) do
    ~H"""
    <.text_input
      key={@key}
      field="pattern"
      condition={@condition}
      opts={@opts}
      aria_label="Pattern"
      placeholder="Pattern"
    />
    """
  end

  defp value_state(%{masking: nil}, _key), do: :plain
  defp value_state(%{value_states: states}, key), do: Map.get(states, key, :plain)

  # A text field of a match type, reporting `update_condition` with the
  # condition's key and the field it edits.
  attr :key, :string, required: true
  attr :field, :string, required: true
  attr :condition, :map, required: true
  attr :opts, :map, required: true
  attr :type, :string, default: "text"
  attr :aria_label, :string, default: nil
  attr :placeholder, :string, default: nil
  attr :suggestions, :list, default: []
  attr :class, :any, default: nil
  attr :wrapper_class, :any, default: nil
  attr :caption, :string, default: nil, doc: "the field's caption, above it (`captioned/1`)"

  defp text_input(assigns) do
    assigns =
      assign(assigns,
        input_class: @input_class,
        event_attrs: text_event_attrs(assigns.opts.text_event)
      )

    ~H"""
    <.captioned
      :if={@caption}
      for={"#{@opts.prefix}#{@key}-#{@field}"}
      caption={@caption}
      class={@wrapper_class}
    >
      <.text_input {assigns_to_attributes(assigns, [:caption, :wrapper_class])} />
    </.captioned>
    <.suggest_input
      :if={!@caption}
      type={@type}
      id={"#{@opts.prefix}#{@key}-#{@field}"}
      value={to_text(Map.get(@condition, @field))}
      suggestions={@suggestions}
      phx-value-key={@key}
      phx-value-field={@field}
      phx-target={@opts.target}
      aria-label={@aria_label}
      placeholder={@placeholder}
      class={[@input_class, @class]}
      wrapper_class={@wrapper_class}
      {@event_attrs}
    />
    """
  end

  # A match type's operator: a select named after the condition
  # (`update_condition_operator`) offering `operators/1` of its type.
  attr :key, :string, required: true
  attr :index, :integer, required: true
  attr :condition, :map, required: true
  attr :opts, :map, required: true
  attr :label, :string, required: true
  attr :caption, :string, default: nil, doc: "the select's caption, above it (`captioned/1`)"

  defp operator_select(%{caption: caption} = assigns) when is_binary(caption) do
    ~H"""
    <.captioned for={"#{@opts.prefix}#{@key}-operator"} caption={@caption}>
      <.operator_select {assigns_to_attributes(assigns, [:caption])} />
    </.captioned>
    """
  end

  defp operator_select(assigns) do
    options = operators(Map.get(assigns.condition, "type"))

    assigns =
      assign(assigns,
        options: options,
        value: selected_operator(assigns.condition, options),
        aria_label:
          if(assigns.opts.numbered,
            do: control_label("Operator for condition", assigns.index, assigns.condition, true),
            else: assigns.label
          )
      )

    ~H"""
    <select
      id={"#{@opts.prefix}#{@key}-operator"}
      name={"operator_#{@key}"}
      aria-label={@aria_label}
      phx-change="update_condition_operator"
      phx-target={@opts.target}
      class="alternera-input-sm"
    >
      <option :for={{label, value} <- @options} value={value} selected={@value == value}>
        {label}
      </option>
    </select>
    """
  end

  # A field of a branch or catch condition type: `condition[<key>][<field>]`,
  # reported as it is typed (`update_condition_field`).
  attr :key, :string, required: true
  attr :field, :string, required: true
  attr :condition, :map, required: true
  attr :opts, :map, required: true
  attr :label, :string, required: true
  attr :placeholder, :string, default: nil
  attr :suggestions, :list, default: nil, doc: "values offered in a dropdown as it is typed"

  # The label is the field's caption, above it, as the pipeline's
  # parameters and a Call step's inputs caption theirs.
  defp field_input(assigns) do
    assigns = assign(assigns, input_class: @input_class)

    ~H"""
    <.captioned for={"#{@opts.prefix}#{@key}-#{@field}"} caption={@label}>
      <.suggest_input
        id={"#{@opts.prefix}#{@key}-#{@field}"}
        name={"condition[#{@key}][#{@field}]"}
        aria-label={@label}
        value={to_text(Map.get(@condition, @field))}
        suggestions={@suggestions}
        placeholder={@placeholder}
        phx-change="update_condition_field"
        phx-debounce="300"
        phx-target={@opts.target}
        class={@input_class}
      />
    </.captioned>
    """
  end

  attr :key, :string, required: true
  attr :field, :string, required: true
  attr :condition, :map, required: true
  attr :opts, :map, required: true
  attr :label, :string, required: true
  attr :options, :list, required: true
  attr :default, :string, required: true

  defp field_select(assigns) do
    assigns = assign(assigns, value: Map.get(assigns.condition, assigns.field, assigns.default))

    ~H"""
    <.captioned for={"#{@opts.prefix}#{@key}-#{@field}"} caption={@label}>
      <select
        id={"#{@opts.prefix}#{@key}-#{@field}"}
        name={"condition[#{@key}][#{@field}]"}
        aria-label={@label}
        phx-change="update_condition_field"
        phx-target={@opts.target}
        class="alternera-input-sm w-full"
      >
        <option :for={{label, value} <- @options} value={value} selected={@value == value}>
          {label}
        </option>
      </select>
    </.captioned>
    """
  end

  # A field with its caption above it, as the pipeline's parameters and a
  # Call step's inputs caption theirs. The caption is a `<label for>` beside
  # the field rather than around it: a label around a suggestion input
  # would take a click on a suggestion for one on the input, and open the
  # list again.
  attr :for, :string, required: true
  attr :caption, :string, required: true
  attr :class, :any, default: nil
  slot :inner_block, required: true

  defp captioned(assigns) do
    assigns = assign(assigns, :caption_class, @caption_class)

    ~H"""
    <div class={["flex flex-col gap-0.5 min-w-0", @class]}>
      <label id={"#{@for}-caption"} for={@for} class={@caption_class}>{@caption}</label>
      {render_slot(@inner_block)}
    </div>
    """
  end

  # A select's options with what is stored: a placeholder while nothing
  # is picked, the stored value marked when it is not one of them.
  defp choices(options, "", placeholder, _unoffered), do: [{placeholder, ""} | options]

  defp choices(options, stored, _placeholder, unoffered) do
    if Enum.any?(options, &(elem(&1, 1) == stored)),
      do: options,
      else: options ++ [{"#{stored} (#{unoffered})", stored}]
  end

  defp to_text(nil), do: ""
  defp to_text(value) when is_binary(value), do: value
  defp to_text(value) when is_number(value) or is_atom(value), do: to_string(value)
  defp to_text(value), do: Jason.encode!(value)
end
