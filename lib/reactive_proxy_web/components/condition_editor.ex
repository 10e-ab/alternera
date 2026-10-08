defmodule ReactiveProxyWeb.Components.ConditionEditor do
  @moduledoc """
  The pipeline editor's condition editor, for the pipeline's match
  conditions and for the conditions (**When**) of a choice's branches and
  a try's catches (`PipelinesLive.Editor`).

  Conditions are held as a map of key to condition; a key is unique across
  the editor, so every event names a condition by its key alone and the
  editor finds it wherever it sits. A row's DOM id is
  `pipeline-condition-<key>`.

  Events, all sent to `target`:

    * `update_condition` (`key`, `field`, `value` as `phx-value-*`, from a
      radio's click or a text field's blur; or the proxy user select's
      `proxy_user_condition[<key>]`);
    * `update_condition_operator` (a select named `operator_<key>`);
    * `update_condition_field` (an input named `condition[<key>][<field>]`,
      `_target` naming it: the fields of the `var`, `response_status` and
      `error` types);
    * `remove_condition` (`key`).

  The picker (`picker/1`) adds a condition: `add_condition` with
  `condition_type` for the match, `add_node_condition` with
  `node_condition_type[<owner>]` for a branch or catch (a change event
  carries only the input's name and value, so the owner is in the name).

  Body conditions are offered for the match only: a branch or catch is
  decided on the head (`Pipelines.SectionsCheck`). `response_status` is
  offered outside On receive only.
  """
  use Phoenix.Component

  import ReactiveProxyWeb.Components.Icon, only: [icon: 1]

  alias ReactiveProxy.Pipelines.Matcher
  alias ReactiveProxyWeb.Components.ProxyUserCondition

  @match_types [
    {"Path Pattern", "path"},
    {"Method", "method"},
    {"Protocol", "protocol"},
    {"Headers", "headers"},
    {"Query Parameters", "query"},
    {"Port", "port"},
    {"Client IP", "client_ip"},
    {"Proxy User", "proxy_user"}
  ]

  @body_types [
    {"Request Body", "request_body"},
    {"Request Body JSON", "request_body_json"},
    {"Request Body XML", "request_body_xml"}
  ]

  @node_types [
    {"Variable", "var"},
    {"Response Status", "response_status"},
    {"Error", "error"}
  ]

  @var_operators [
    {"Equals", "equals"},
    {"Not equals", "not_equals"},
    {"Exists", "exists"},
    {"Contains", "contains"},
    {"Regex", "regex"}
  ]

  @status_operators [
    {"Equals", "equals"},
    {"In list", "in_list"},
    {"Class (5xx)", "class"},
    {"Range (500-599)", "range"}
  ]

  @error_fields ~w(type message step_id status attempt)

  @input_class "w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"

  @doc "The types the match offers, `{label, type}`."
  @spec match_types() :: [{String.t(), String.t()}]
  def match_types, do: @match_types ++ @body_types

  @doc """
  The types a branch or catch offers in `section` (`"on_receive"`,
  `"on_send"`, `"on_error"`): the match's head types and
  `Matcher.node_condition_types/0`, `response_status` outside On receive.
  """
  @spec node_types(String.t() | nil) :: [{String.t(), String.t()}]
  def node_types(section) do
    known = Matcher.node_condition_types()

    @match_types ++
      Enum.filter(@node_types, fn {_label, type} ->
        type in known and not (type == "response_status" and section == "on_receive")
      end)
  end

  @doc "The label of a condition type."
  @spec type_label(String.t() | nil) :: String.t()
  def type_label(type) do
    case Enum.find(@match_types ++ @body_types ++ @node_types, &(elem(&1, 1) == type)) do
      {label, _type} -> label
      nil -> type || "Condition"
    end
  end

  # The label in a picker: the body types say what choosing them costs
  # before they are chosen, as in the tests editor.
  defp picker_label(label, type) do
    if Matcher.body_condition?(%{"type" => type}),
      do: label <> " (holds the body in memory)",
      else: label
  end

  @doc "The condition a new row of `type` starts as."
  @spec default_condition(String.t()) :: map()
  def default_condition("path"), do: %{"type" => "path", "pattern" => "", "operator" => "equals"}
  def default_condition("method"), do: %{"type" => "method", "value" => "GET"}
  def default_condition("protocol"), do: %{"type" => "protocol", "value" => "https"}

  # Presence checks: the single text input writes the name into "pattern";
  # a value can only be set through the API or import.
  def default_condition("headers"),
    do: %{"type" => "headers", "pattern" => "", "operator" => "exists"}

  def default_condition("query"),
    do: %{"type" => "query", "pattern" => "", "operator" => "exists"}

  def default_condition("port"), do: %{"type" => "port", "value" => ""}

  def default_condition("client_ip"),
    do: %{"type" => "client_ip", "pattern" => "", "operator" => "equals"}

  def default_condition("proxy_user"), do: %{"type" => "proxy_user", "value" => ""}

  # The body types take the shape the tests editor writes, which is the
  # shape `Pipelines.Matcher` reads.
  def default_condition("request_body"),
    do: %{"type" => "request_body", "operator" => "contains", "value" => ""}

  def default_condition("request_body_json"),
    do: %{"type" => "request_body_json", "json_path" => "", "expected_value" => ""}

  def default_condition("request_body_xml"),
    do: %{"type" => "request_body_xml", "xpath" => "", "expected_value" => ""}

  def default_condition("var"),
    do: %{"type" => "var", "name" => "", "operator" => "equals", "value" => ""}

  def default_condition("response_status"),
    do: %{"type" => "response_status", "operator" => "class", "value" => "5xx"}

  def default_condition("error"),
    do: %{"type" => "error", "name" => "type", "operator" => "equals", "value" => ""}

  def default_condition(type), do: %{"type" => type, "value" => ""}

  @doc """
  The "Add condition..." select. With `owner` nil it is the match's
  (`condition_type`, `add_condition`); otherwise a branch's or catch's
  (`node_condition_type[<owner>]`, `add_node_condition`).
  """
  attr :id, :string, required: true
  attr :owner, :string, default: nil
  attr :types, :list, required: true
  attr :target, :any, required: true
  attr :aria_label, :string, default: "Add condition"

  def picker(assigns) do
    ~H"""
    <select
      id={@id}
      phx-hook={@owner && "ResetPicker"}
      phx-change={if @owner, do: "add_node_condition", else: "add_condition"}
      phx-target={@target}
      name={if @owner, do: "node_condition_type[#{@owner}]", else: "condition_type"}
      aria-label={@aria_label}
      class="px-2 py-1 text-xs border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
    >
      <option value="" selected>Add condition...</option>
      <option :for={{label, value} <- @types} value={value}>
        {picker_label(label, value)}
      </option>
    </select>
    """
  end

  @doc "The condition rows, each with its type, its fields and a remove button."
  attr :conditions, :map, required: true
  attr :target, :any, required: true
  attr :proxy_user_options, :list, default: []
  attr :class, :string, default: "space-y-2"

  def rows(assigns) do
    assigns = assign(assigns, :entries, sorted(assigns.conditions))

    ~H"""
    <div class={@class}>
      <div
        :for={{key, condition} <- @entries}
        id={"pipeline-condition-#{key}"}
        data-condition-type={condition["type"]}
        class="p-2 bg-gray-50 dark:bg-gray-800 rounded"
      >
        <div class="flex items-center justify-between mb-2">
          <span class="text-xs font-medium text-gray-700 dark:text-gray-300">
            {type_label(condition["type"])}
          </span>
          <button
            id={"pipeline-condition-#{key}-remove"}
            aria-label="Remove condition"
            type="button"
            phx-click="remove_condition"
            phx-value-key={key}
            phx-target={@target}
            class="text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
          >
            <.icon name="hero-trash" class="h-3 w-3" />
          </button>
        </div>
        <.fields
          key={key}
          condition={condition}
          target={@target}
          proxy_user_options={@proxy_user_options}
        />
      </div>
    </div>
    """
  end

  defp sorted(conditions) when is_map(conditions) do
    Enum.sort_by(conditions, fn {key, _condition} ->
      case Regex.run(~r/^(.*?)(\d+)$/, to_string(key), capture: :all_but_first) do
        [prefix, number] -> {prefix, String.to_integer(number)}
        nil -> {to_string(key), 0}
      end
    end)
  end

  defp sorted(_conditions), do: []

  attr :key, :string, required: true
  attr :condition, :map, required: true
  attr :target, :any, required: true
  attr :proxy_user_options, :list, default: []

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
            phx-target={@target}
            class="mr-1"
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
          phx-target={@target}
          class="mr-1"
        /> {label}
      </label>
    </div>
    """
  end

  defp fields(%{condition: %{"type" => "path"}} = assigns) do
    assigns = assign(assigns, :input_class, @input_class)

    ~H"""
    <div>
      <div class="text-xs text-gray-600 dark:text-gray-300 mb-1">
        Pattern & Operator
      </div>
      <div class="flex space-x-2">
        <input
          type="text"
          id={"pipeline-condition-#{@key}-pattern"}
          phx-blur="update_condition"
          phx-value-key={@key}
          phx-value-field="pattern"
          phx-target={@target}
          value={Map.get(@condition, "pattern", "")}
          placeholder="e.g., /api/* or /orders-sapi/v1/ping"
          class={["flex-1", @input_class]}
        />
        <.operator_select
          key={@key}
          condition={@condition}
          target={@target}
          label="Path match operator"
          options={[
            {"Equals", "equals"},
            {"Starts with", "starts_with"},
            {"Contains", "contains"},
            {"Regex", "regex"}
          ]}
          default="equals"
        />
      </div>
    </div>
    """
  end

  defp fields(%{condition: %{"type" => "port"}} = assigns) do
    assigns = assign(assigns, :input_class, @input_class)

    ~H"""
    <input
      type="number"
      id={"pipeline-condition-#{@key}-value"}
      phx-blur="update_condition"
      phx-value-key={@key}
      phx-value-field="value"
      phx-target={@target}
      value={Map.get(@condition, "value", "")}
      placeholder="e.g., 8080, 443"
      class={@input_class}
    />
    """
  end

  defp fields(%{condition: %{"type" => "client_ip"}} = assigns) do
    assigns = assign(assigns, :input_class, @input_class)

    ~H"""
    <div class="grid grid-cols-2 gap-2">
      <.operator_select
        key={@key}
        condition={@condition}
        target={@target}
        label="Client IP match operator"
        options={[
          {"Equals", "equals"},
          {"Starts with", "starts_with"},
          {"Contains", "contains"},
          {"Regex", "regex"},
          {"In List", "in_list"}
        ]}
        default="equals"
      />
      <input
        type="text"
        id={"pipeline-condition-#{@key}-pattern"}
        phx-blur="update_condition"
        phx-value-key={@key}
        phx-value-field="pattern"
        phx-target={@target}
        value={Map.get(@condition, "pattern", "")}
        placeholder="e.g., 192.168.1.100"
        class={@input_class}
      />
    </div>
    """
  end

  defp fields(%{condition: %{"type" => "proxy_user"}} = assigns) do
    assigns = assign(assigns, :input_class, @input_class)

    ~H"""
    <ProxyUserCondition.select
      key={@key}
      value={Map.get(@condition, "value")}
      options={@proxy_user_options}
      target={@target}
      class={@input_class}
    />
    """
  end

  defp fields(%{condition: %{"type" => "request_body"}} = assigns) do
    assigns = assign(assigns, :input_class, @input_class)

    ~H"""
    <div class="flex space-x-2">
      <.operator_select
        key={@key}
        condition={@condition}
        target={@target}
        label="Request body match operator"
        options={[{"Contains", "contains"}, {"Equals (exact match)", "equals"}, {"Regex", "regex"}]}
        default="contains"
      />
      <input
        type="text"
        id={"pipeline-condition-#{@key}-value"}
        aria-label="Text to match in the request body"
        phx-blur="update_condition"
        phx-value-key={@key}
        phx-value-field="value"
        phx-target={@target}
        value={Map.get(@condition, "value", "")}
        placeholder="Text to match in request body"
        class={["flex-1", @input_class]}
      />
    </div>
    """
  end

  defp fields(%{condition: %{"type" => type}} = assigns)
       when type in ["request_body_json", "request_body_xml"] do
    assigns =
      assigns
      |> assign(:input_class, @input_class)
      |> assign(:path_field, if(type == "request_body_json", do: "json_path", else: "xpath"))
      |> assign(:json?, type == "request_body_json")

    ~H"""
    <div class="space-y-2">
      <input
        type="text"
        id={"pipeline-condition-#{@key}-#{@path_field}"}
        aria-label={if @json?, do: "JSON path", else: "XPath"}
        phx-blur="update_condition"
        phx-value-key={@key}
        phx-value-field={@path_field}
        phx-target={@target}
        value={Map.get(@condition, @path_field, "")}
        placeholder={
          if @json?,
            do: "JSON path (e.g., $.user.role)",
            else: "XPath (e.g., //user/@role or //*[local-name()='identifier'])"
        }
        class={@input_class}
      />
      <input
        type="text"
        id={"pipeline-condition-#{@key}-expected_value"}
        aria-label="Expected value"
        phx-blur="update_condition"
        phx-value-key={@key}
        phx-value-field="expected_value"
        phx-target={@target}
        value={Map.get(@condition, "expected_value", "")}
        placeholder="Expected value (leave empty to check existence)"
        class={[@input_class, "font-mono"]}
      />
    </div>
    """
  end

  defp fields(%{condition: %{"type" => "var"}} = assigns) do
    assigns =
      assigns
      |> assign(:input_class, @input_class)
      |> assign(:operators, @var_operators)

    ~H"""
    <div class="grid grid-cols-1 sm:grid-cols-3 gap-2">
      <.field_input
        key={@key}
        field="name"
        condition={@condition}
        target={@target}
        label="Variable"
        placeholder="name"
      />
      <.field_select
        key={@key}
        field="operator"
        condition={@condition}
        target={@target}
        label="Operator"
        options={@operators}
        default="equals"
      />
      <.field_input
        :if={Map.get(@condition, "operator", "equals") != "exists"}
        key={@key}
        field="value"
        condition={@condition}
        target={@target}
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
        target={@target}
        label="Operator"
        options={@operators}
        default="equals"
      />
      <.field_input
        key={@key}
        field="value"
        condition={@condition}
        target={@target}
        label="Status"
        placeholder="e.g. 404, 500|502, 5xx or 500-599"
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
        target={@target}
        label="Error field"
        options={@names}
        default="type"
      />
      <.field_select
        key={@key}
        field="operator"
        condition={@condition}
        target={@target}
        label="Operator"
        options={@operators}
        default="equals"
      />
      <.field_input
        :if={Map.get(@condition, "operator", "equals") != "exists"}
        key={@key}
        field="value"
        condition={@condition}
        target={@target}
        label="Value"
        placeholder="value"
      />
    </div>
    """
  end

  defp fields(assigns) do
    assigns =
      assigns
      |> assign(:input_class, @input_class)
      |> assign(
        :field,
        if(Map.get(assigns.condition, "type") == "port", do: "value", else: "pattern")
      )

    ~H"""
    <input
      type="text"
      id={"pipeline-condition-#{@key}-#{@field}"}
      phx-blur="update_condition"
      phx-value-key={@key}
      phx-value-field={@field}
      phx-target={@target}
      value={Map.get(@condition, @field, "")}
      placeholder={
        case Map.get(@condition, "type") do
          "headers" -> "e.g., Authorization"
          "query" -> "e.g., api_key"
          _ -> "Pattern"
        end
      }
      class={@input_class}
    />
    """
  end

  # A match type's operator: a select named after the condition
  # (`update_condition_operator`).
  attr :key, :string, required: true
  attr :condition, :map, required: true
  attr :target, :any, required: true
  attr :label, :string, required: true
  attr :options, :list, required: true
  attr :default, :string, required: true

  defp operator_select(assigns) do
    assigns = assign(assigns, :value, Map.get(assigns.condition, "operator", assigns.default))

    ~H"""
    <select
      id={"pipeline-condition-#{@key}-operator"}
      name={"operator_#{@key}"}
      aria-label={@label}
      phx-change="update_condition_operator"
      phx-target={@target}
      class="px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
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
  attr :target, :any, required: true
  attr :label, :string, required: true
  attr :placeholder, :string, default: nil

  defp field_input(assigns) do
    assigns = assign(assigns, :input_class, @input_class)

    ~H"""
    <input
      type="text"
      id={"pipeline-condition-#{@key}-#{@field}"}
      name={"condition[#{@key}][#{@field}]"}
      aria-label={@label}
      value={to_text(Map.get(@condition, @field))}
      placeholder={@placeholder}
      phx-change="update_condition_field"
      phx-debounce="300"
      phx-target={@target}
      autocomplete="off"
      class={@input_class}
    />
    """
  end

  attr :key, :string, required: true
  attr :field, :string, required: true
  attr :condition, :map, required: true
  attr :target, :any, required: true
  attr :label, :string, required: true
  attr :options, :list, required: true
  attr :default, :string, required: true

  defp field_select(assigns) do
    assigns = assign(assigns, :value, Map.get(assigns.condition, assigns.field, assigns.default))

    ~H"""
    <select
      id={"pipeline-condition-#{@key}-#{@field}"}
      name={"condition[#{@key}][#{@field}]"}
      aria-label={@label}
      phx-change="update_condition_field"
      phx-target={@target}
      class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
    >
      <option :for={{label, value} <- @options} value={value} selected={@value == value}>
        {label}
      </option>
    </select>
    """
  end

  defp to_text(nil), do: ""
  defp to_text(value) when is_binary(value), do: value
  defp to_text(value) when is_number(value) or is_atom(value), do: to_string(value)
  defp to_text(value), do: Jason.encode!(value)
end
