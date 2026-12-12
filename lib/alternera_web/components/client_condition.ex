defmodule AlterneraWeb.Components.ClientCondition do
  @moduledoc """
  The value editor of a `client` match condition, shared by the pipeline
  editor and the test editor: a select of the tenant's clients whose
  value is the user's id, the thing both matchers compare against the
  request's `auth_info.client_id`.

  The roster is read through the `Client` resource so its read policy
  applies: a member who may not see clients gets an empty list, and a
  stored condition then shows its id rather than a name.
  """
  use Phoenix.Component

  require Logger

  alias Alternera.Accounts.Client

  @doc """
  `{label, id}` options for the tenant's clients, inactive ones included:
  a condition keeps naming a user after it is deactivated.
  """
  def options(nil, _current_user), do: []
  def options(_tenant_id, nil), do: []

  def options(tenant_id, current_user) do
    case Client.read(actor: current_user, tenant: tenant_id) do
      {:ok, users} ->
        users
        |> Enum.sort_by(&String.downcase(&1.display_name))
        |> Enum.map(&{option_label(&1), &1.id})

      {:error, error} ->
        Logger.error("Failed to load clients for a match condition: #{inspect(error)}")
        []
    end
  end

  defp option_label(%{active: false} = user), do: "#{user.display_name} (inactive)"
  defp option_label(user), do: user.display_name

  @doc """
  `{condition_key, client_id}` from the change event of `select/1`.

  The select is named `client_condition[<key>]` because a change event
  carries only the input's name and value, never its `phx-value-*`
  attributes. Inside a form the event serialises every such select, so
  `_target` says which one changed.
  """
  def changed(%{"client_condition" => by_key} = params) do
    key =
      case params["_target"] do
        ["client_condition", key] -> key
        _ -> by_key |> Map.keys() |> List.first()
      end

    {key, Map.get(by_key, key, "")}
  end

  attr :key, :string, required: true, doc: "the condition's key in the conditions map"
  attr :value, :any, required: true, doc: "the stored client id"
  attr :options, :list, required: true
  attr :target, :any, required: true
  attr :disabled, :boolean, default: false
  attr :label, :string, default: "Client"
  attr :class, :string, default: nil

  @doc """
  The select, sending `update_condition` to `target`; read the event with
  `changed/1`.
  """
  def select(assigns) do
    assigns =
      assign(
        assigns,
        :unknown?,
        assigns.value not in [nil, ""] and
          not Enum.any?(assigns.options, fn {_, id} -> id == assigns.value end)
      )

    ~H"""
    <div>
      <select
        id={"condition-#{@key}-client"}
        name={"client_condition[#{@key}]"}
        phx-change="update_condition"
        phx-target={@target}
        disabled={@disabled}
        aria-label={@label}
        class={@class}
      >
        <option value="" selected={@value in [nil, ""]}>Select a client…</option>
        <option :if={@unknown?} value={@value} selected>Unknown client ({@value})</option>
        <option :for={{label, id} <- @options} value={id} selected={id == @value}>{label}</option>
      </select>
      <p :if={@options == [] and !@unknown?} class="mt-1 text-xs text-gray-500 dark:text-gray-400">
        This tenant has no clients you can see.
      </p>
      <p class="mt-1 text-xs text-gray-500 dark:text-gray-400">
        Matches requests authenticated as this client. Reverse-proxy requests have none and never match.
      </p>
    </div>
    """
  end
end
