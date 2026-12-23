defmodule Alternera.Intakes.Validations.ChecksShape do
  @moduledoc """
  Refuses `checks` that are not the shape Hand over reads: a list of maps
  with exactly the keys `"line"` (text, not blank), `"test_ids"` (a list
  of UUIDs), `"note"` and `"verdict"` (text or nil) and `"holds"` (a
  boolean), and `"version"`, the request version it was checked against
  (a whole number, or nil), and optionally `"by"`, `"assistant"` when the
  assistant set it, one check per line. `Intakes.Built.put_check/4` writes this
  shape; the validation keeps an MCP or import payload that went around it
  from being stored as it came.
  """

  use Ash.Resource.Validation

  require Logger

  @keys ~w(holds line note test_ids verdict version)

  @impl true
  def validate(changeset, _opts, _context) do
    with {:ok, checks} <- Ash.Changeset.fetch_change(changeset, :checks),
         {:error, message} <- check_all(checks || []) do
      Logger.warning("Intakes: checks refused: #{message}")
      {:error, field: :checks, message: message}
    else
      _ -> :ok
    end
  end

  # The shape is checked on the value given, in Elixir: an action that uses
  # this validation runs it before the write, not as an atomic expression.
  @impl true
  def atomic(_changeset, _opts, _context),
    do: {:not_atomic, "the shape of checks is validated on the value given"}

  defp check_all(checks) do
    lines = Enum.map(checks, &(is_map(&1) && &1["line"]))

    cond do
      bad = Enum.find(checks, &(problem(&1) != nil)) ->
        {:error, problem(bad)}

      length(Enum.uniq(lines)) != length(lines) ->
        {:error, "each line of What should happen has one check"}

      true ->
        :ok
    end
  end

  defp problem(check) when not is_map(check), do: "a check is not a map"

  defp problem(check) do
    keys = Enum.sort(Map.keys(check) -- ["by"])

    cond do
      keys not in [@keys, @keys -- ["version"]] ->
        "a check has the keys #{Enum.join(@keys, ", ")} (and by)"

      Map.has_key?(check, "by") and check["by"] != "assistant" ->
        "a check's by is \"assistant\""

      true ->
        value_problem(check) || version_problem(check)
    end
  end

  defp value_problem(check) do
    cond do
      not (is_binary(check["line"]) and String.trim(check["line"]) != "") ->
        "a check needs the line it is for"

      not (is_list(check["test_ids"]) and Enum.all?(check["test_ids"], &uuid?/1)) ->
        "a check's test_ids are test ids"

      not Enum.all?([check["note"], check["verdict"]], &(is_nil(&1) or is_binary(&1))) ->
        "a check's note and verdict are text"

      not is_boolean(check["holds"]) ->
        "a check's holds is true or false"

      true ->
        nil
    end
  end

  defp version_problem(%{"version" => version})
       when not is_nil(version) and not is_integer(version),
       do: "a check's version is a whole number"

  defp version_problem(_check), do: nil

  defp uuid?(id), do: is_binary(id) and match?({:ok, _}, Ecto.UUID.cast(id))
end
