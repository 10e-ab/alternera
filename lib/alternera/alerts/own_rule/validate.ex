defmodule Alternera.Alerts.OwnRule.Validate do
  @moduledoc """
  An own rule's fields that depend on each other: a status for `status`, a
  time for `slower`, at most 100 for a percent; what the calls go to (a
  system for `:system`, a ref for a host, API, client or pipeline, neither
  for all traffic); and its conditions, each a map of a type
  `OwnRule.condition_types/0` names.
  """

  alias Alternera.Alerts.OwnRule

  use Ash.Resource.Validation

  @impl true
  def validate(changeset, _opts, _context) do
    get = &Ash.Changeset.get_attribute(changeset, &1)

    with :ok <- answer_needs(get.(:answer), get),
         :ok <- share(get.(:unit), get.(:amount), get.(:answer)),
         :ok <- scope(get.(:scope), get.(:system_id), get.(:ref)),
         :ok <- made_by(get.(:scope), get.(:made_by)),
         do: conditions(get.(:conditions) || [])
  end

  defp scope(:system, nil, _ref), do: {:error, field: :system_id, message: "pick the system"}
  defp scope(:system, _system, _ref), do: :ok
  defp scope(:all, nil, _ref), do: :ok

  defp scope(:all, _system, _ref),
    do: {:error, field: :system_id, message: "all traffic is no one system"}

  defp scope(_kind, system, ref) when is_binary(ref) and ref != "" and is_nil(system), do: :ok

  defp scope(kind, _system, _ref),
    do: {:error, field: :ref, message: "say which #{kind} the calls go to or come from"}

  defp made_by(:pipeline, made_by) when not is_nil(made_by),
    do:
      {:error,
       field: :made_by, message: "a rule on a pipeline's calls is already about the calls it made"}

  defp made_by(_scope, _made_by), do: :ok

  defp conditions(conditions) do
    case Enum.find(conditions, &(not (is_map(&1) and &1["type"] in OwnRule.condition_types()))) do
      nil ->
        :ok

      %{"type" => type} when is_binary(type) ->
        {:error, field: :conditions, message: "an own rule cannot match on #{type}"}

      _other ->
        {:error, field: :conditions, message: "each condition is a map with a type"}
    end
  end

  defp answer_needs(:status, get) do
    if is_nil(get.(:status)),
      do: {:error, field: :status, message: "say which status counts"},
      else: :ok
  end

  defp answer_needs(:slower, get) do
    if is_nil(get.(:slower_ms)),
      do: {:error, field: :slower_ms, message: "say how many milliseconds is too slow"},
      else: :ok
  end

  defp answer_needs(_answer, _get), do: :ok

  defp share(:percent, amount, _answer) when is_integer(amount) and amount > 100,
    do: {:error, field: :amount, message: "a share is at most 100%"}

  defp share(:percent, _amount, :any),
    do: {:error, field: :unit, message: "a share needs answers to count, not every call"}

  defp share(_unit, _amount, _answer), do: :ok
end
