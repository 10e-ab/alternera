defmodule AlterneraWeb.PeopleLive.Components do
  @moduledoc """
  What the People pages and the system page share about a person: the line
  under a name, what they have a say about, the access pill, the parts as
  menu options, and the dates on the page.
  """

  use AlterneraWeb, :html

  alias Alternera.Landscape.People
  alias Alternera.Landscape.SystemRole

  @doc "The line under a person's name in a list: their title, or what kind of contact a team or an outsider is."
  def sub_line(person) do
    parts =
      case person do
        %{outside: true} ->
          ["Outside", person.organisation, person.shared_mailbox && "shared mailbox"]

        %{kind: :team} ->
          [
            "Team",
            person.team_size && "#{person.team_size} people",
            person.shared_mailbox && "shared mailbox"
          ]

        _ ->
          [person.title]
      end

    parts |> Enum.filter(&is_binary/1) |> Enum.reject(&(&1 == "")) |> Enum.join(" · ")
  end

  @doc "What the person has a say about: \"ERP: decides · Payments: is told\"."
  def says(person, access) do
    roles = person.roles || []

    cond do
      roles != [] ->
        Enum.map_join(roles, " · ", fn role ->
          "#{role.external_system.name}: #{String.downcase(People.part_label(role.part))}"
        end)

      access == :admin ->
        "Builds for every system"

      true ->
        "Nothing yet"
    end
  end

  @doc "The access pill's colour and words."
  def access_pill(:admin, _person), do: {"green", "Admin"}

  def access_pill(:invited, _person), do: {"amber", "Invited"}

  def access_pill(access, person) when access in [:member, :guest] do
    n = length(person.roles || [])
    {"blue", "Logs in · sees #{n} #{if n == 1, do: "system", else: "systems"}"}
  end

  def access_pill(_none, _person), do: {"gray", "No login"}

  @doc "The four parts as `inline_pick` options, with what each means."
  def part_options do
    Enum.map(SystemRole.parts(), &{&1, People.part_label(&1), People.part_summary(&1)})
  end

  @doc "A person's first name, for \"Write to Sam\"; a team's whole name."
  def first_name(%{kind: :team, name: name}), do: name
  def first_name(%{name: name}), do: name |> String.split(" ", trim: true) |> List.first() || name

  @doc ~s[Where the person works: "In the company · Finance" or "Outside · the supplier".]
  def works_at(person) do
    side = if person.outside, do: "Outside", else: "In the company"
    {side, person.organisation}
  end

  @doc "\"Away 20 Dec to 7 Jan\" while an absence is ahead or under way, else nil."
  def away_text(%{away_until: %Date{} = until} = person) do
    if Date.compare(until, Date.utc_today()) != :lt do
      from = person.away_from
      if from, do: "Away #{day(from)} to #{day(until)}", else: "Away until #{day(until)}"
    end
  end

  def away_text(%{away_from: %Date{} = from}) do
    if Date.compare(from, Date.utc_today()) != :lt, do: "Away from #{day(from)}"
  end

  def away_text(_person), do: nil

  @doc "A date as \"20 Dec\", with the year when it is not this year."
  def day(nil), do: "-"

  def day(%DateTime{} = at), do: at |> DateTime.to_date() |> day()
  def day(%NaiveDateTime{} = at), do: at |> NaiveDateTime.to_date() |> day()

  def day(%Date{} = date) do
    text = Calendar.strftime(date, "%-d %b")
    if date.year == Date.utc_today().year, do: text, else: "#{text} #{date.year}"
  end

  @doc "A month as \"May 2026\", for Since."
  def month(%DateTime{} = at), do: Calendar.strftime(at, "%b %Y")
  def month(_), do: "-"
end
