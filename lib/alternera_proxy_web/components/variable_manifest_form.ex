defmodule AlterneraProxyWeb.Components.VariableManifestForm do
  @moduledoc """
  The tenant variables a release or an imported file needs
  (`Pipelines.VariableManifest`), as forms: the import's Variables step and
  the Releases tab's panel before Activate draw the same.

    * A **missing** variable is an editable field: a plain one pre-filled
      with the value where the pipelines came from, marked so; a secret one
      empty. A field left empty leaves the variable missing.
    * One of the **other kind** here counts as missing: filling it in makes
      it the kind the pipelines use.
    * An existing plain one whose **value differs** shows both values and an
      **Update** tick, unticked. Secrets are never compared.

  The form posts `variables[NAME][value]` and `variables[NAME][update]`,
  which `VariableManifest.writes/2` reads.
  """
  use Phoenix.Component

  import AlterneraProxyWeb.AlterneraCoreComponents, only: [alternera_badge: 1]
  import AlterneraProxyWeb.Components.Callout, only: [callout: 1]
  import AlterneraProxyWeb.Components.InputField, only: [input: 1]

  alias AlterneraProxy.Pipelines.VariableManifest

  attr :id, :string, required: true
  attr :items, :list, required: true, doc: "`VariableManifest.check/3`'s items"
  attr :unseen, :list, default: [], doc: "steps that may read other variables"
  attr :submit, :string, required: true, doc: "the phx-submit event"
  attr :target, :any, default: nil
  attr :intro, :string, default: nil
  slot :actions, required: true, doc: "the form's buttons"

  def variables_form(assigns) do
    assigns = assign(assigns, :shown, Enum.reject(assigns.items, &(&1.status == :present)))

    ~H"""
    <form id={@id} phx-submit={@submit} phx-target={@target} class="space-y-4">
      <p :if={@intro} class="text-sm text-gray-600 dark:text-gray-300">{@intro}</p>
      <p
        :if={@shown == []}
        id={"#{@id}-none"}
        class="text-sm text-gray-600 dark:text-gray-300"
      >
        Every variable the pipelines reference is defined here.
      </p>
      <div :if={@shown != []} class="divide-y divide-gray-200 dark:divide-gray-700">
        <div
          :for={item <- @shown}
          id={"#{@id}-var-#{item.name}"}
          class="py-3 grid gap-2 sm:grid-cols-[16rem_1fr]"
        >
          <div class="min-w-0">
            <div class="flex flex-wrap items-center gap-2">
              <code class="text-sm font-mono text-gray-900 dark:text-white break-all">
                {VariableManifest.reference(item)}
              </code>
              <.status_badge id={"#{@id}-status-#{item.name}"} status={item.status} />
            </div>
            <p class="mt-1 text-xs text-gray-500 dark:text-gray-400">
              {used_in_text(item.used_in)}
            </p>
          </div>
          <div class="min-w-0 space-y-1">
            <%= case item.status do %>
              <% :differs -> %>
                <p class="text-xs text-gray-600 dark:text-gray-300">
                  Here: <code class="font-mono break-all">{item.current}</code>
                </p>
                <.input
                  type="text"
                  id={"#{@id}-value-#{item.name}"}
                  name={"variables[#{item.name}][value]"}
                  value={item.suggestion}
                  control_size="sm"
                  class="w-full font-mono"
                  aria-label={"Value of #{item.name}"}
                  autocomplete="off"
                />
                <p class="text-xs text-gray-500 dark:text-gray-400">
                  Value in the source environment.
                </p>
                <.input
                  type="checkbox"
                  id={"#{@id}-update-#{item.name}"}
                  name={"variables[#{item.name}][update]"}
                  value={false}
                  label="Update the value here"
                />
              <% _missing -> %>
                <p :if={item.status == :wrong_kind} class="text-xs text-gray-600 dark:text-gray-300">
                  Defined here as a {other_kind(item.kind)} variable. Saving makes it {kind_word(
                    item.kind
                  )}, and every other use of the name follows.
                </p>
                <.input
                  type={if(item.kind == :secret, do: "password", else: "text")}
                  id={"#{@id}-value-#{item.name}"}
                  name={"variables[#{item.name}][value]"}
                  value={if(item.kind == :plain, do: item.suggestion)}
                  placeholder={placeholder(item)}
                  control_size="sm"
                  class="w-full font-mono"
                  aria-label={"Value of #{item.name}"}
                  autocomplete="off"
                />
                <p
                  :if={item.kind == :plain and item.suggestion != nil}
                  class="text-xs text-gray-500 dark:text-gray-400"
                >
                  Value in the source environment: keep, change or clear it.
                </p>
            <% end %>
          </div>
        </div>
      </div>
      <.callout :if={@unseen != []} id={"#{@id}-unseen"} kind={:warning} size={:sm}>
        <:title>May read other variables</:title>
        These steps read tenant variables by a name built while they run, so the list above cannot hold them:
        <ul class="mt-1 list-disc pl-5">
          <li :for={place <- @unseen}>{VariableManifest.place_text(place)}</li>
        </ul>
      </.callout>
      <div class="flex flex-wrap justify-end gap-2">
        {render_slot(@actions)}
      </div>
    </form>
    """
  end

  attr :id, :string, default: nil
  attr :status, :atom, required: true

  @doc "A variable's state in words: Missing, Other kind, Differs or Defined."
  def status_badge(assigns) do
    ~H"""
    <.alternera_badge id={@id} color={status_color(@status)} variant="small">
      {status_word(@status)}
    </.alternera_badge>
    """
  end

  @doc "The words of `status_badge/1`."
  def status_word(:missing), do: "Missing"
  def status_word(:wrong_kind), do: "Other kind"
  def status_word(:differs), do: "Differs"
  def status_word(:present), do: "Defined"

  # Colour-blind safe: the outcome is always in words; orange for what stops
  # an activation, blue for a difference, gray otherwise.
  defp status_color(status) when status in [:missing, :wrong_kind], do: "orange"
  defp status_color(:differs), do: "blue"
  defp status_color(_status), do: "gray"

  defp kind_word(:secret), do: "secret"
  defp kind_word(:plain), do: "plain"

  defp other_kind(:secret), do: "plain"
  defp other_kind(:plain), do: "secret"

  defp placeholder(%{kind: :secret}), do: "Secret value; leave empty to set it later"
  defp placeholder(_item), do: "Value; leave empty to set it later"

  @doc "Where a variable is used, shortened after three places."
  def used_in_text(places) do
    {shown, rest} = Enum.split(places, 3)
    text = Enum.map_join(shown, "; ", &VariableManifest.place_text/1)

    case length(rest) do
      0 -> "Used in " <> text
      n -> "Used in #{text} and #{n} more"
    end
  end
end
