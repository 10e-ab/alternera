defmodule AlterneraProxyWeb.Components.RecordedCallerFields do
  @moduledoc """
  Who a recorded exchange's caller was (`Proxy.RecordedCaller`), as detail
  rows: **Caller** (the name it had then, or its key when it had none),
  **Caller Key** (the key usage plans count it by) and **Usage Plan** (the
  plan's current name, `usage_plan_name`, which the loader puts on with
  `RecordedCaller.put_plan_name/2`; a plan that read found deleted
  since reads "(deleted plan)", one whose name could not be read "(plan
  unavailable)"). Shared by an HTTP exchange's details and a pipeline
  execution's, which copies its exchange's caller. A caller that did not
  sign in has no Caller rows, only the plan a site counted it against.
  """
  use Phoenix.Component

  import AlterneraProxyWeb.Components.AlterneraDetailsView, only: [details_field: 1]

  attr :record, :map, required: true, doc: "An exchange or execution with the caller fields."
  attr :id_prefix, :string, required: true, doc: "Makes the copy button's id unique."
  attr :show_filter_buttons, :boolean, default: false

  def caller_fields(assigns) do
    assigns =
      assigns
      |> assign(:key, Map.get(assigns.record, :caller_key))
      |> assign(:name, caller_label(assigns.record))
      |> assign(:plan, plan_label(assigns.record))

    ~H"""
    <.details_field
      :if={@name}
      label="Caller"
      value={@name}
      filter_field={if @show_filter_buttons, do: "caller"}
      show_filter_buttons={@show_filter_buttons}
    />

    <.details_field
      :if={@key}
      label="Caller Key"
      value={@key}
      id={"#{@id_prefix}-caller-key"}
      monospace
      break_all
      copy
    />

    <.details_field
      :if={@plan}
      label="Usage Plan"
      value={@plan}
      filter_field={if @show_filter_buttons && Map.get(@record, :usage_plan_name), do: "usage_plan"}
      show_filter_buttons={@show_filter_buttons}
    />
    """
  end

  @doc "The caller's recorded name, or its key when it had none; nil for no caller."
  @spec caller_label(map()) :: String.t() | nil
  def caller_label(record) do
    case {Map.get(record, :caller_name), Map.get(record, :caller_key)} do
      {name, _key} when is_binary(name) and name != "" -> name
      {_name, key} when is_binary(key) -> key
      _no_caller -> nil
    end
  end

  @doc """
  The usage plan's current name; "(deleted plan)" for one the loader found
  deleted since (`usage_plan_deleted`), "(plan unavailable)" when its name
  could not be read; nil for none.
  """
  @spec plan_label(map()) :: String.t() | nil
  def plan_label(record) do
    case {Map.get(record, :usage_plan_name), Map.get(record, :usage_plan_id)} do
      {name, _id} when is_binary(name) ->
        name

      {nil, id} when is_binary(id) ->
        if Map.get(record, :usage_plan_deleted), do: "(deleted plan)", else: "(plan unavailable)"

      _no_plan ->
        nil
    end
  end
end
