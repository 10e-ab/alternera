defmodule Alternera.Intakes.Estimate do
  @moduledoc """
  The builder's estimate of a request (`Intake.estimate`), read: whether
  one is given, what it says, and what differs between two.

  The map holds `"until"` (how long until it runs in production, as it was
  written), `"agent"` and `"people"` (minutes of working time) and, beside
  each of those two, the text it was written as (`"agent_text"`,
  `"people_text"`). An estimate is given once any of the three has a
  value. It is the first estimate until it is changed: every write of it
  is kept in the request's history (`Changes.RecordEvent`, kinds
  `:estimated` and `:estimate_changed`), and a change asks nobody for a
  new yes.
  """

  @fields ~w(until agent people)

  @labels %{
    "until" => "in production in",
    "agent" => "agent time",
    "people" => "people's time"
  }

  @doc "The estimate's three fields, in the order they are said."
  @spec fields() :: [String.t()]
  def fields, do: @fields

  @doc "Whether the estimate says anything."
  @spec given?(map() | nil) :: boolean()
  def given?(estimate), do: values(estimate) != %{}

  @doc "The estimate's values, field to value, without the empty ones."
  @spec values(map() | nil) :: map()
  def values(estimate) do
    estimate = estimate || %{}

    for field <- @fields, value = estimate[field], value not in [nil, ""], into: %{} do
      {field, value}
    end
  end

  @doc """
  A field's value in words: the text it was written as, else its minutes
  said (`"4 h"`, `"1 h 30 min"`); nil when it has none.
  """
  @spec words(map() | nil, String.t()) :: String.t() | nil
  def words(estimate, field) do
    estimate = estimate || %{}

    case {estimate["#{field}_text"], estimate[field]} do
      {text, value} when is_binary(text) and text != "" and value not in [nil, ""] -> text
      {_text, minutes} when is_integer(minutes) -> minutes(minutes)
      {_text, text} when is_binary(text) and text != "" -> text
      _none -> nil
    end
  end

  @doc ~s[The whole estimate in words: "in production in 5 working days, 4 hours of agent time".]
  @spec said(map() | nil) :: String.t()
  def said(estimate) do
    [
      {"until", &"in production in #{&1}"},
      {"agent", &"#{&1} of agent time"},
      {"people", &"#{&1} of people's time"}
    ]
    |> Enum.flat_map(fn {field, say} ->
      case words(estimate, field) do
        nil -> []
        words -> [say.(words)]
      end
    end)
    |> Enum.join(", ")
  end

  @doc """
  What differs between two estimates, naming only the fields that changed:
  "in production in 8 working days (was 5 working days)". Empty when
  nothing differs.
  """
  @spec changed(map() | nil, map() | nil) :: String.t()
  def changed(from, to) do
    before = values(from)
    now = values(to)

    @fields
    |> Enum.reject(&(before[&1] == now[&1]))
    |> Enum.map_join(", ", fn field ->
      label = @labels[field]

      case {words(from, field), words(to, field)} do
        {nil, new} -> "#{label} set to #{new}"
        {old, nil} -> "#{label} no longer #{old}"
        {old, new} -> "#{label} #{new} (was #{old})"
      end
    end)
  end

  defp minutes(minutes) when minutes < 60, do: "#{minutes} min"
  defp minutes(minutes) when rem(minutes, 60) == 0, do: "#{div(minutes, 60)} h"
  defp minutes(minutes), do: "#{div(minutes, 60)} h #{rem(minutes, 60)} min"
end
