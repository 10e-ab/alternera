defmodule ReactiveProxy.Assistant.Validations.Available do
  @moduledoc """
  Refuses an action while `ReactiveProxy.Assistant.Availability.enabled?/0`
  is false: the installation is not licensed for the assistant, no coding
  agent was found, or the installation switch is off. The sidebar never
  offers the button then; this keeps a stale browser tab honest.
  """
  use Ash.Resource.Validation

  require Logger

  alias ReactiveProxy.Assistant.Availability

  @impl true
  def validate(_changeset, _opts, _context) do
    if Availability.enabled?() do
      :ok
    else
      Logger.warning(
        "[Assistant] refused: licensed=#{Availability.licensed?()} found=#{Availability.found?()} " <>
          "reason=#{inspect(Availability.reason())}"
      )

      {:error, message: "the assistant is not available on this installation"}
    end
  end
end
