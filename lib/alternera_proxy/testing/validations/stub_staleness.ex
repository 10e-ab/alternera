defmodule AlterneraProxy.Testing.Validations.StubStaleness do
  @moduledoc """
  Refuses a pipeline test's `staleness` that is not the setting
  `Testing.StubStaleness` reads (an unknown key, a comparison other than
  `structure` or `full`, headers that are not lists of names), saying why.
  """
  use Ash.Resource.Validation

  require Logger

  alias AlterneraProxy.Testing.StubStaleness

  @impl true
  def validate(changeset, _opts, _context) do
    with {:ok, setting} <- Ash.Changeset.fetch_change(changeset, :staleness),
         {:error, reason} <- StubStaleness.validate(setting) do
      Logger.warning("Refused a pipeline test's staleness setting: #{reason}")
      {:error, field: :staleness, message: reason}
    else
      _valid_or_unchanged -> :ok
    end
  end
end
