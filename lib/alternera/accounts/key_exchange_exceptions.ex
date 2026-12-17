defmodule Alternera.Accounts.KeyExchangeExceptions do
  @moduledoc """
  The shape of a tenant's key exchange exceptions
  (`Tenant.key_exchange_exceptions`), checked when they are saved. What an
  exception does on a TLS leg is `Alternera.SSL.KeyExchangePolicy`'s.
  """

  @directions ["upstream", "client"]
  @settings ["allow_classical", "classical_only", "require"]

  @doc "The directions an exception can name."
  @spec directions() :: [String.t()]
  def directions, do: @directions

  @doc "The settings an exception can have."
  @spec settings() :: [String.t()]
  def settings, do: @settings

  @doc """
  Validates a list of exceptions from a form: each needs a host pattern the
  verification skip list accepts, a direction, a setting and a reason.
  Returns the normalised list (patterns lower-cased, text trimmed) or the
  first problem as a sentence.
  """
  @spec validate([map()]) :: {:ok, [map()]} | {:error, String.t()}
  def validate(exceptions) when is_list(exceptions) do
    exceptions
    |> Enum.reduce_while({:ok, []}, fn exception, {:ok, acc} ->
      case validate_exception(exception) do
        {:ok, normalised} -> {:cont, {:ok, [normalised | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, list} -> check_duplicates(Enum.reverse(list))
      error -> error
    end
  end

  def validate(_), do: {:error, "Exceptions must be a list."}

  defp validate_exception(exception) when is_map(exception) do
    pattern = exception |> get("pattern", :pattern) |> trim() |> String.downcase()
    direction = exception |> get("direction", :direction) |> trim()
    setting = exception |> get("setting", :setting) |> trim()
    reason = exception |> get("reason", :reason) |> trim()

    cond do
      pattern == "" ->
        {:error, "An exception needs a host pattern."}

      not valid_pattern?(pattern) ->
        {:error, "#{pattern} is not a host or a *.domain pattern."}

      direction not in @directions ->
        {:error, "An exception's direction must be upstream or client."}

      setting not in @settings ->
        {:error, "An exception's setting must be one of: #{Enum.join(@settings, ", ")}."}

      reason == "" ->
        {:error, "Every exception needs a reason."}

      String.length(reason) > 500 ->
        {:error, "A reason can be at most 500 characters."}

      true ->
        {:ok,
         %{
           "pattern" => pattern,
           "direction" => direction,
           "setting" => setting,
           "reason" => reason
         }}
    end
  end

  defp validate_exception(_), do: {:error, "An exception must be a map."}

  defp check_duplicates(list) do
    case list
         |> Enum.frequencies_by(&{&1["pattern"], &1["direction"]})
         |> Enum.find(fn {_key, count} -> count > 1 end) do
      nil ->
        {:ok, list}

      {{pattern, direction}, _} ->
        {:error, "#{pattern} already has an exception for the #{direction} direction."}
    end
  end

  defp valid_pattern?(pattern) do
    Alternera.HostPattern.validate(pattern, tiers: [:exact, :suffix]) == :ok
  end

  # From a form or an import the keys are strings; from code, atoms.
  defp get(map, key, atom_key), do: Map.get(map, key) || Map.get(map, atom_key)
  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(_), do: ""
end
