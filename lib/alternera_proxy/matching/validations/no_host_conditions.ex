defmodule AlterneraProxy.Matching.Validations.NoHostConditions do
  @moduledoc """
  Refuses a `host` condition on a pipeline or a test: the Host field is the
  one place a host is named (an exact host or `*.suffix`,
  `HostPattern.validate_match_host/1`). Imports and the stored rows were
  rewritten by `HostPattern.Upgrade`, which moves such a condition into the
  Host field where it can.

  Checked when the write changes `conditions`, or enables the row, so a
  row stored before this check existed can still be disabled, renamed or
  re-prioritised.
  """
  use Ash.Resource.Validation

  require Logger

  @impl true
  def validate(changeset, _opts, _context) do
    with {:ok, conditions} <- conditions_to_check(changeset),
         true <- Enum.any?(entries(conditions), &host_condition?/1) do
      Logger.warning("Refused a host condition on #{inspect(changeset.resource)}")

      {:error,
       field: :conditions,
       message:
         "host conditions are no longer supported: put the host in the Host field " <>
           "(api.example.com or *.example.com) and match a port with a Port condition"}
    else
      _ -> :ok
    end
  end

  # The conditions this write sets, else the stored ones when the write
  # enables the row (one `HostPattern.Upgrade` could not rewrite is
  # disabled until its host condition is gone).
  defp conditions_to_check(changeset) do
    case Ash.Changeset.fetch_change(changeset, :conditions) do
      {:ok, conditions} ->
        {:ok, conditions}

      :error ->
        if changeset.action_type == :update and
             Ash.Changeset.fetch_change(changeset, :enabled) == {:ok, true} and
             changeset.data.enabled != true,
           do: {:ok, Ash.Changeset.get_attribute(changeset, :conditions)},
           else: :skip
    end
  end

  defp entries(list) when is_list(list), do: list
  defp entries(map) when is_map(map), do: Map.values(map)
  defp entries(_other), do: []

  defp host_condition?(condition), do: is_map(condition) and Map.get(condition, "type") == "host"
end
