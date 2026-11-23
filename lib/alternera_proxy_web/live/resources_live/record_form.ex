defmodule AlterneraProxyWeb.ResourcesLive.RecordForm do
  @moduledoc """
  The record form of the Resources page (spec 069, T033): a control per
  attribute the resource's primary create or update action accepts, chosen
  by the attribute's Ash type.

  | type                                   | control                          |
  |----------------------------------------|----------------------------------|
  | `:string`, `:ci_string`                | text                             |
  | `:integer`, `:float`                   | number                           |
  | `:decimal`                             | text (a decimal keeps its digits)|
  | `:boolean`                             | checkbox                         |
  | `:date`                                | date                             |
  | `:atom` with `one_of`                  | select of the values             |
  | a `belongs_to`'s source attribute      | select of the target's records, by lookup key |
  | anything else (map, array, union, …)   | read-only, "edited through the API or MCP" |

  A new type wraps its subtype (`Ash.Type.NewType`) and gets the subtype's
  control. A read-only field is never submitted, so a save leaves it as it
  is. The form is a plain `to_form/2` of string params; a refused save's
  errors (`Resources.Records.field_errors/1`) go on the field they name, or
  the relationship of a reference field, and the rest are the record's.
  """

  use Phoenix.Component

  import AlterneraProxyWeb.Components.InputField, only: [input: 1]

  alias AlterneraProxy.Resource.Verifiers.Expose
  alias AlterneraProxy.Resources.Registry
  alias AlterneraProxyWeb.ResourcesLive.Grid
  alias Ash.Resource.Info
  alias Ash.Type.NewType

  @typedoc "A field of the form."
  @type field :: %{
          name: atom(),
          key: String.t(),
          label: String.t(),
          description: String.t() | nil,
          required?: boolean(),
          default: term(),
          kind:
            :text
            | :integer
            | :float
            | :decimal
            | :boolean
            | :date
            | :readonly
            | {:select, [atom()]}
            | {:reference, Registry.entry(), String.t()}
        }

  @doc "The fields of the form for `mode` (`:create` or `:update`), in the action's accept order."
  @spec fields(Registry.entry(), :create | :update) :: [field()]
  def fields(entry, mode) when mode in [:create, :update] do
    accept =
      case Expose.primary_action(entry.module, mode) do
        nil -> []
        action -> action.accept
      end

    for name <- accept,
        attr = Info.attribute(entry.module, name),
        attr != nil,
        do: field(entry, attr)
  end

  defp field(entry, attr) do
    kind =
      case Grid.reference(entry, attr.name) do
        {rel, target} -> {:reference, target, to_string(rel.name)}
        nil -> kind(attr.type, attr.constraints)
      end

    %{
      name: attr.name,
      key: to_string(attr.name),
      label: Grid.heading(attr.name),
      description: attr.description,
      required?: not attr.allow_nil?,
      default: attr.default,
      kind: kind
    }
  end

  @kinds %{
    Ash.Type.String => :text,
    Ash.Type.CiString => :text,
    Ash.Type.Integer => :integer,
    Ash.Type.Float => :float,
    Ash.Type.Decimal => :decimal,
    Ash.Type.Boolean => :boolean,
    Ash.Type.Date => :date
  }

  @doc "The control kind of an Ash attribute type with its constraints."
  @spec kind(term(), keyword()) :: term()
  def kind(type, constraints) do
    cond do
      Map.has_key?(@kinds, type) -> Map.fetch!(@kinds, type)
      type == Ash.Type.Atom and is_list(constraints[:one_of]) -> {:select, constraints[:one_of]}
      is_atom(type) and NewType.new_type?(type) -> new_type_kind(type, constraints)
      true -> :readonly
    end
  end

  defp new_type_kind(type, constraints) do
    kind(NewType.subtype_of(type), NewType.constraints(type, constraints))
  end

  @doc "Whether `field` is shown read-only and never submitted."
  @spec readonly?(field()) :: boolean()
  def readonly?(%{kind: :readonly}), do: true
  def readonly?(_field), do: false

  @doc """
  The form's params for `record`, or for a new record (`nil`) the static
  defaults of its attributes. Read-only fields are left out.
  """
  @spec params([field()], struct() | nil) :: %{String.t() => String.t()}
  def params(fields, record) do
    for field <- fields, not readonly?(field), into: %{} do
      value =
        case record do
          nil -> static_default(field.default)
          record -> Map.get(record, field.name)
        end

      {field.key, param(field.kind, value)}
    end
  end

  defp static_default(default) when is_function(default), do: nil
  defp static_default({_m, _f, _a}), do: nil
  defp static_default(default), do: default

  defp param(:boolean, value), do: to_string(value == true)
  defp param(_kind, nil), do: ""
  defp param(_kind, value), do: Grid.text(value)

  @doc """
  What a save sends for the submitted `params`: every editable field's
  value, an empty one as nil. For a create (`mode` `:create`) an empty
  field is left out instead, so the attribute's default applies.
  """
  @spec submit_params([field()], map(), :create | :update) :: map()
  def submit_params(fields, params, mode) do
    # Not one `for` with `value = …` among its filters: a nil value would be
    # filtered out with it, and an update could never clear a field.
    fields
    |> Enum.reject(&readonly?/1)
    |> Enum.filter(&Map.has_key?(params, &1.key))
    |> Enum.map(&{&1.key, blank_to_nil(params[&1.key])})
    |> Enum.reject(fn {_key, value} -> mode == :create and is_nil(value) end)
    |> Map.new()
  end

  defp blank_to_nil(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp blank_to_nil(value), do: value

  @doc """
  `errors` (`Resources.Records.field_errors/1`) split into the form's field
  errors, as `to_form/2` takes them, and the record-wide messages.
  """
  @spec split_errors([field()], [%{field: String.t() | nil, message: String.t()}]) ::
          {keyword(), [String.t()]}
  def split_errors(fields, errors) do
    Enum.reduce(errors, {[], []}, fn %{field: name, message: message}, {on_fields, base} ->
      case Enum.find(fields, &field_named?(&1, name)) do
        nil -> {on_fields, base ++ [base_message(name, message)]}
        field -> {on_fields ++ [{field.name, {message, []}}], base}
      end
    end)
  end

  defp field_named?(_field, nil), do: false
  defp field_named?(%{key: key}, key), do: true
  defp field_named?(%{kind: {:reference, _target, rel}}, rel), do: true
  defp field_named?(_field, _name), do: false

  defp base_message(nil, message), do: message
  defp base_message(name, message), do: "#{Grid.heading(name)}: #{message}"

  @doc "The form for `params` with `errors` on their fields."
  @spec to_record_form(map(), keyword()) :: Phoenix.HTML.Form.t()
  def to_record_form(params, errors \\ []), do: to_form(params, as: :record, errors: errors)

  @doc """
  The controls of `fields`. `options` holds a reference field's choices by
  its key (`[{label, id}]`), `record` the values a read-only field shows.
  """
  attr :form, Phoenix.HTML.Form, required: true
  attr :fields, :list, required: true
  attr :options, :map, default: %{}
  attr :record, :any, default: nil

  def record_fields(assigns) do
    assigns = assign(assigns, :readonly, Enum.filter(assigns.fields, &readonly?/1))

    ~H"""
    <div class="space-y-4">
      <div :for={field <- @fields} :if={not readonly?(field)} id={"record-field-#{field.key}"}>
        <.control field={field} form={@form} options={Map.get(@options, field.key, [])} />
        <p :if={field.description} class="mt-1 text-xs text-gray-500 dark:text-gray-300">
          {field.description}
        </p>
      </div>

      <div :if={@readonly != []} id="record-readonly-fields" class="space-y-3">
        <div :for={field <- @readonly} id={"record-readonly-#{field.key}"}>
          <div class="text-sm font-semibold leading-6 text-zinc-800 dark:text-zinc-200">
            {field.label}
          </div>
          <pre class="mt-1 whitespace-pre-wrap break-all rounded border border-gray-200 dark:border-gray-700 px-2 py-1 text-xs font-mono text-gray-700 dark:text-gray-200">{readonly_text(@record, field)}</pre>
          <p
            :for={{message, _opts} <- Keyword.get_values(@form.errors, field.name)}
            class="mt-1 text-sm text-red-600 dark:text-red-400"
          >
            {message}
          </p>
        </div>
        <p id="record-readonly-note" class="text-xs text-gray-500 dark:text-gray-300">
          {Enum.map_join(@readonly, ", ", & &1.label)}
          {if length(@readonly) == 1, do: "is", else: "are"} edited through the API or MCP.
        </p>
      </div>
    </div>
    """
  end

  defp readonly_text(nil, _field), do: "(not set)"

  defp readonly_text(record, field) do
    case Map.get(record, field.name) do
      nil -> "(not set)"
      value -> Grid.text(value)
    end
  end

  attr :field, :map, required: true
  attr :form, Phoenix.HTML.Form, required: true
  attr :options, :list, default: []

  defp control(%{field: %{kind: :boolean}} = assigns) do
    ~H"""
    <.input field={@form[@field.name]} type="checkbox" label={@field.label} />
    """
  end

  defp control(%{field: %{kind: {:select, values}}} = assigns) do
    assigns = assign(assigns, :values, Enum.map(values, &{to_string(&1), to_string(&1)}))

    ~H"""
    <.input
      field={@form[@field.name]}
      type="select"
      label={@field.label}
      options={@values}
      prompt={if not @field.required?, do: "(none)"}
      control_size="sm"
    />
    """
  end

  defp control(%{field: %{kind: {:reference, _target, _rel}}} = assigns) do
    ~H"""
    <.input
      field={@form[@field.name]}
      type="select"
      label={@field.label}
      options={@options}
      prompt={if @field.required?, do: "Choose a record", else: "(none)"}
      control_size="sm"
    />
    """
  end

  defp control(%{field: %{kind: kind}} = assigns) do
    assigns =
      assign(
        assigns,
        :input,
        case kind do
          :integer -> %{type: "number", step: "1", inputmode: nil}
          :float -> %{type: "number", step: "any", inputmode: nil}
          :decimal -> %{type: "text", step: nil, inputmode: "decimal"}
          :date -> %{type: "date", step: nil, inputmode: nil}
          :text -> %{type: "text", step: nil, inputmode: nil}
        end
      )

    ~H"""
    <.input
      field={@form[@field.name]}
      type={@input.type}
      label={@field.label}
      step={@input.step}
      inputmode={@input.inputmode}
      control_size="sm"
    />
    """
  end
end
