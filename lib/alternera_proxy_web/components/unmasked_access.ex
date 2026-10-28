defmodule AlterneraProxyWeb.Components.UnmaskedAccess do
  @moduledoc """
  The "May see masked values" control and list mark: the `view_unmasked` flag
  of a tenant membership or an API key, shown on the Tenant Members tab and
  on both API key tabs.

  The flag lets a member or key below Administrator see the recorded values
  the tenant's masking settings hide (`AlterneraProxy.MaskingAccess`). It
  belongs to the `:masking_access` gate: the callers render neither the
  control nor the mark while the gate is off, because a stored flag is
  ignored then.

  The control only reflects the rule, it does not enforce it. The
  `validate_view_unmasked` validations of
  `AlterneraProxy.Accounts.UserTenantMembership` and
  `AlterneraProxy.Accounts.ApiKey` refuse a grant the writer may not make;
  the forms pass on what was submitted and show the refusal (`errors`).

  ## What a form sends

  For a role that implies the permission the checkbox is rendered checked
  and disabled, so the browser sends nothing for it. `submitted/1` turns the
  parameter into `{:ok, boolean}` or `:unchanged`, and a form writes the
  flag only for the former: a member promoted to Administrator keeps the
  flag that was stored, and gets it back if demoted.
  """

  use Phoenix.Component

  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]
  import AlterneraProxyWeb.Components.InputField, only: [input: 1]

  alias AlterneraProxy.ErrorMessage

  @label "May see masked values"

  @doc "The label of the control, which is also the title of the mark."
  def label, do: @label

  @doc "Whether licensing covers the control at all."
  @spec gate_on?() :: boolean()
  def gate_on?, do: AlterneraProxy.Licensing.feature_enabled?(:masking_access)

  @doc """
  Whether `role` (an atom or its string) sees recorded values without the
  flag: Administrator and Super Admin.
  """
  @spec implied_by_role?(atom() | String.t() | nil) :: boolean()
  def implied_by_role?(role) when role in [:tenant_admin, :super_admin], do: true
  def implied_by_role?(role) when role in ["tenant_admin", "super_admin"], do: true
  def implied_by_role?(_role), do: false

  @doc """
  What a submitted form says about the flag: `{:ok, boolean}` when the
  checkbox was part of the submission, `:unchanged` when it was not (not
  rendered, or disabled because the role implies it).
  """
  @spec submitted(map()) :: {:ok, boolean()} | :unchanged
  def submitted(%{"view_unmasked" => "true"}), do: {:ok, true}
  def submitted(%{"view_unmasked" => "false"}), do: {:ok, false}
  def submitted(_params), do: :unchanged

  @doc "Adds the flag to `attrs` when the form submitted it."
  @spec put_submitted(map(), map()) :: map()
  def put_submitted(attrs, params) do
    case submitted(params) do
      {:ok, value} -> Map.put(attrs, :view_unmasked, value)
      :unchanged -> attrs
    end
  end

  @doc """
  The messages a refused save carries for the flag, for the control's
  `errors`. Anything that is not an Ash error with `view_unmasked` errors
  gives `[]`.
  """
  @spec errors(term()) :: [String.t()]
  def errors(%{errors: errors}) when is_list(errors) do
    for %{field: :view_unmasked} = error <- errors, do: ErrorMessage.field_message(error)
  end

  def errors(_error), do: []

  @doc """
  One sentence for a refused save. With `field_shown?` the flag's own errors
  are left out, since the control shows them, and `nil` means nothing else
  was wrong. Without the control on the page they are named by its label.
  """
  @spec general_message(term(), boolean()) :: String.t() | nil
  def general_message(%{errors: errors} = error, field_shown?) when is_list(errors) do
    {flag_errors, others} = Enum.split_with(errors, &match?(%{field: :view_unmasked}, &1))

    flag_part =
      if field_shown? do
        []
      else
        Enum.map(flag_errors, &"#{@label}: #{ErrorMessage.field_message(&1)}")
      end

    other_part =
      case others do
        [] -> []
        _ -> [ErrorMessage.human(%{error | errors: others})]
      end

    case flag_part ++ other_part do
      [] when flag_errors == [] -> ErrorMessage.human(error)
      [] -> nil
      parts -> Enum.join(parts, ", ")
    end
  end

  def general_message(error, _field_shown?), do: ErrorMessage.human(error)

  @doc """
  The checkbox with its helper text.

  `subject` picks the helper text (`:member` or `:key`). With `implied` the
  box is checked and disabled whatever `checked` says.
  """
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :checked, :boolean, default: false
  attr :implied, :boolean, default: false
  attr :subject, :atom, values: [:member, :key], default: :member
  attr :errors, :list, default: []
  attr :compact, :boolean, default: false, doc: "smaller helper text, for the inline row editor"

  def view_unmasked_field(assigns) do
    assigns = assign(assigns, :label, @label)

    ~H"""
    <div id={"#{@id}-field"} data-implied={to_string(@implied)}>
      <.input
        type="checkbox"
        id={@id}
        name={@name}
        label={@label}
        checked={@implied or @checked}
        disabled={@implied}
        errors={@errors}
        aria-describedby={"#{@id}-help"}
      />
      <p
        id={"#{@id}-help"}
        class={[
          "text-xs text-gray-500 dark:text-gray-300",
          if(@compact, do: "mt-0.5", else: "mt-1")
        ]}
      >
        {help_text(@subject)}
      </p>
    </div>
    """
  end

  defp help_text(:member),
    do: "Recorded values are shown unmasked to this member. Administrators always may."

  defp help_text(:key),
    do:
      "Recorded values are shown unmasked to this key. " <>
        "Administrator and Super Admin keys always may."

  @doc """
  The mark a list shows next to the role of a member or key that carries the
  flag. Nothing is rendered for a role that implies the permission, or
  without the flag.
  """
  attr :id, :string, required: true
  attr :role, :atom, required: true
  attr :view_unmasked, :boolean, default: false

  def view_unmasked_mark(assigns) do
    assigns = assign(assigns, :label, @label)

    ~H"""
    <span
      :if={@view_unmasked == true and not implied_by_role?(@role)}
      id={@id}
      title={@label}
      class="inline-flex items-center align-middle text-indigo-600 dark:text-indigo-400"
    >
      <.icon name="hero-eye" class="w-4 h-4" />
      <span class="sr-only">{@label}</span>
    </span>
    """
  end
end
