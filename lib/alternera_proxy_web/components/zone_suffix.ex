defmodule AlterneraProxyWeb.Components.ZoneSuffix do
  @moduledoc """
  The user's time zone after a time column's heading, `(CET)`: the tables'
  `datetime` columns (`AlterneraExpandableTable`, `AlterneraCoreComponents`)
  draw it, and a hand-written table heading that holds times does too, so
  every time heading names its zone the same way.
  """
  use Phoenix.Component

  @doc "A zone's abbreviation now (`CET`, `JST`), or its city when it has none."
  @spec abbreviation(String.t()) :: String.t()
  def abbreviation(timezone) do
    case DateTime.now(timezone) do
      {:ok, datetime} ->
        Calendar.strftime(datetime, "%Z")

      {:error, _reason} ->
        timezone
        |> String.split("/")
        |> List.last()
        |> String.replace("_", " ")
    end
  end

  attr :timezone, :string, required: true

  @doc "The zone in parentheses, small and in its own case beside an uppercase heading."
  def zone_suffix(assigns) do
    ~H"""
    <span class="text-[10px] text-gray-600 dark:text-gray-300 normal-case">
      ({abbreviation(@timezone)})
    </span>
    """
  end
end
