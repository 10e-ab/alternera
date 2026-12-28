defmodule Alternera.Plugins.Request.Statuses do
  @moduledoc """
  The statuses a Request step's settings name (`success_statuses`,
  `retry.on`): a class (`2xx`), one status (`201`, as text or a number) or
  a range (`200-204`).
  """

  @doc "The statuses `entry` stands for, or `:error` when it names none."
  @spec range(term()) :: {:ok, Range.t()} | :error
  def range(entry) when is_integer(entry) and entry in 100..599, do: {:ok, entry..entry}

  def range(entry) when is_binary(entry) do
    entry = String.trim(entry)

    cond do
      Regex.match?(~r/\A[1-5]xx\z/i, entry) ->
        first = String.to_integer(String.first(entry)) * 100
        {:ok, first..(first + 99)}

      match = Regex.run(~r/\A(\d{3})\s*-\s*(\d{3})\z/, entry) ->
        [_, a, b] = match
        {a, b} = {String.to_integer(a), String.to_integer(b)}
        if a in 100..599 and b in a..599, do: {:ok, a..b}, else: :error

      Regex.match?(~r/\A\d{3}\z/, entry) ->
        range(String.to_integer(entry))

      true ->
        :error
    end
  end

  def range(_entry), do: :error
end
