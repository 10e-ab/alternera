defmodule AlterneraWeb.Components.MailChoices do
  @moduledoc """
  What a person in People is sent by mail, and when (`stakeholder-login-page.html`
  screen 10): three cards, "About what waits for you", "About your
  systems" and "Always sent", each kind of mail with At once / In the
  morning summary / Not by mail, and the three-day reminder as a switch.

  The guest's own page (`GuestLive.Mail`, said to "you") and the admin's
  "What Sam sees and is sent" tab (said of the person by first name) draw
  the same cards. Changing a select sends `set_mail` with
  `%{"mail" => %{field => when}}`; the switch sends `toggle_mail_reminder`.
  The settings are `Landscape.Person`'s, and `Landscape.PersonMail` sends
  by them.
  """

  use Phoenix.Component

  alias Alternera.Landscape.Person

  import AlterneraWeb.AlterneraCoreComponents, only: [alternera_section: 1]
  import AlterneraWeb.Components.EnabledSwitch, only: [switch_button: 1]

  @whens [{"at_once", "At once"}, {"summary", "In the morning summary"}, {"off", "Not by mail"}]

  attr :id, :string, required: true

  attr :person, :map,
    required: true,
    doc: "the `Landscape.Person`, with its roles and their systems"

  attr :who, :string, default: nil, doc: "the person's first name; nil says \"you\""
  attr :disabled, :boolean, default: false
  attr :saved, :boolean, default: false, doc: "shows \"Saved\" after a change"

  def mail_choices(assigns) do
    assigns =
      assigns
      |> assign(:whens, @whens)
      |> assign(:decided, names(assigns.person, [:decides, :looks_after]))
      |> assign(:told, names(assigns.person, [:is_told]))
      |> assign(:looks_after?, Enum.any?(assigns.person.roles, &(&1.part == :looks_after)))

    ~H"""
    <form id={@id} phx-change="set_mail" class="grid gap-5">
      <.alternera_section title={"About what waits for #{you(@who)}"} padding="compact">
        <table class="alternera-table alternera-table-plain text-sm">
          <tbody>
            <.when_row
              field={:mail_waiting}
              person={@person}
              whens={@whens}
              disabled={@disabled}
              id={@id}
              label={
                if(@who,
                  do: "Something waits for #{@who}'s yes or answer",
                  else: "Something waits for your yes or your answer"
                )
              }
              under={@decided != [] && "A request about #{words(@decided)}"}
            />
            <tr>
              <td>A reminder when it has waited three days</td>
              <td class="w-60">
                <.switch_button
                  id={"#{@id}-mail_reminder"}
                  checked={@person.mail_reminder}
                  disabled={@disabled}
                  phx-click="toggle_mail_reminder"
                  aria-label="A reminder when it has waited three days"
                />
              </td>
            </tr>
            <.when_row
              field={:mail_conversation}
              person={@person}
              whens={@whens}
              disabled={@disabled}
              id={@id}
              label={"Someone writes in a conversation #{you(@who)} #{are(@who)} in"}
            />
          </tbody>
        </table>
      </.alternera_section>

      <.alternera_section
        title={"About #{your(@who)} systems"}
        description={systems_words(@person, @who)}
        padding="compact"
      >
        <table class="alternera-table alternera-table-plain text-sm">
          <tbody>
            <.when_row
              field={:mail_alert_decided}
              person={@person}
              whens={@whens}
              disabled={@disabled}
              id={@id}
              label={
                "An alert opens on a system #{you(@who)} #{decide(@who)} about" <>
                  if(@looks_after?, do: " or #{look(@who)} after", else: "")
              }
              under={@decided != [] && words(@decided)}
            />
            <.when_row
              field={:mail_alert_told}
              person={@person}
              whens={@whens}
              disabled={@disabled}
              id={@id}
              label={"An alert opens on a system #{you(@who)} #{are(@who)} told about"}
              under={@told != [] && words(@told)}
            />
            <.when_row
              field={:mail_alert_over}
              person={@person}
              whens={@whens}
              disabled={@disabled}
              id={@id}
              label="An alert is over"
            />
            <.when_row
              field={:mail_request_done}
              person={@person}
              whens={@whens}
              disabled={@disabled}
              id={@id}
              label={"A request about one of #{your(@who)} systems is done"}
            />
          </tbody>
        </table>
      </.alternera_section>

      <.alternera_section
        title="Always sent"
        description="These cannot be turned off."
        padding="compact"
      >
        <table class="alternera-table alternera-table-plain text-sm">
          <tbody>
            <tr>
              <td>The link {you(@who)} {sign(@who)} in with</td>
              <td class="w-60 text-gray-500 dark:text-gray-300">
                When {you(@who)} {ask(@who)} for it
              </td>
            </tr>
            <tr>
              <td>
                {String.capitalize(your(@who))} login is taken away, or {your(@who)} part in a system changes
              </td>
              <td class="text-gray-500 dark:text-gray-300">At once</td>
            </tr>
          </tbody>
        </table>
        <div class="flex items-center gap-3 mt-3 text-xs text-gray-500 dark:text-gray-300">
          <span>
            The morning summary comes at 07:00 on working days, and only when there is something in it.
          </span>
          <span class="grow"></span>
          <span :if={@saved} id={"#{@id}-saved"} class="font-medium text-gray-700 dark:text-gray-200">
            Saved
          </span>
        </div>
      </.alternera_section>
    </form>
    """
  end

  attr :id, :string, required: true
  attr :field, :atom, required: true
  attr :person, :map, required: true
  attr :whens, :list, required: true
  attr :disabled, :boolean, required: true
  attr :label, :string, required: true
  attr :under, :any, default: nil

  defp when_row(assigns) do
    assigns = assign(assigns, :value, to_string(Map.fetch!(assigns.person, assigns.field)))

    ~H"""
    <tr>
      <td>
        <label for={"#{@id}-#{@field}"}>{@label}</label>
        <div :if={@under} class="text-xs text-gray-500 dark:text-gray-300 mt-0.5">{@under}</div>
      </td>
      <td class="w-60">
        <select
          id={"#{@id}-#{@field}"}
          name={"mail[#{@field}]"}
          class="alternera-input-sm w-full"
          disabled={@disabled}
        >
          <option :for={{value, label} <- @whens} value={value} selected={value == @value}>
            {label}
          </option>
        </select>
      </td>
    </tr>
    """
  end

  defp names(person, parts) do
    person.roles
    |> Enum.filter(&(&1.part in parts and &1.external_system != nil))
    |> Enum.map(& &1.external_system.name)
    |> Enum.sort()
  end

  defp words([one]), do: one
  defp words(names), do: Enum.join(Enum.drop(names, -1), ", ") <> " and " <> List.last(names)

  # "The ERP, which you decide about, the Weather service, which you look
  # after, and Payments, which you are told about." Each part says only the
  # systems the person has that part in.
  defp systems_words(person, who) do
    parts =
      for {part, verb} <- [
            decides: "#{decide(who)} about",
            looks_after: "#{look(who)} after",
            is_told: "#{are(who)} told about"
          ],
          names = names(person, [part]),
          names != [] do
        "#{words(names)}, which #{you(who)} #{verb}"
      end

    case parts do
      [] -> "#{String.capitalize(you(who))} #{have(who)} no part in a system yet."
      [one] -> one <> "."
      many -> Enum.join(Enum.drop(many, -1), ", ") <> ", and " <> List.last(many) <> "."
    end
  end

  defp you(nil), do: "you"
  defp you(name), do: name
  defp your(nil), do: "your"
  defp your(name), do: name <> "'s"
  defp are(nil), do: "are"
  defp are(_name), do: "is"
  defp have(nil), do: "have"
  defp have(_name), do: "has"
  defp decide(nil), do: "decide"
  defp decide(_name), do: "decides"
  defp look(nil), do: "look"
  defp look(_name), do: "looks"
  defp sign(nil), do: "sign"
  defp sign(_name), do: "signs"
  defp ask(nil), do: "ask"
  defp ask(_name), do: "asks"

  @doc """
  The settings a `set_mail` event's `params["mail"]` names, as atoms; an
  unknown field or value is left out.
  """
  def parse(params) when is_map(params) do
    fields = Person.mail_fields() -- [:mail_reminder]
    whens = Map.new(Person.mail_whens(), &{to_string(&1), &1})

    for field <- fields,
        value = Map.get(whens, params[to_string(field)]),
        value != nil,
        into: %{},
        do: {field, value}
  end

  def parse(_params), do: %{}
end
