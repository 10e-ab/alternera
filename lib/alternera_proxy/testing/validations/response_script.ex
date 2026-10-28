defmodule AlterneraProxy.Testing.Validations.ResponseScript do
  @moduledoc """
  Refuses a mock `response_script` that does not parse as Lua or is over
  the size a Script step takes (`Plugins.Script.Settings.max_source_bytes/0`),
  so a broken script is caught when it is written rather than on the first
  request it answers (`Testing.MockScript`).

  Checked only when the write changes the script: a blank one is stored as
  nil and needs no check.
  """
  use Ash.Resource.Validation

  require Logger

  alias AlterneraProxy.Plugins.Script.Lua
  alias AlterneraProxy.Plugins.Script.Settings

  @impl true
  def validate(changeset, _opts, _context) do
    case Ash.Changeset.fetch_change(changeset, :response_script) do
      {:ok, source} when is_binary(source) -> check(source)
      _ -> :ok
    end
  end

  defp check(source) do
    max = Settings.max_source_bytes()

    cond do
      String.trim(source) == "" ->
        :ok

      byte_size(source) > max ->
        {:error,
         field: :response_script, message: "is #{byte_size(source)} bytes; at most #{max}"}

      true ->
        case Lua.check(source) do
          :ok ->
            :ok

          {:error, message} ->
            Logger.warning("Refused mock response script: #{message}")
            {:error, field: :response_script, message: "does not parse: #{message}"}
        end
    end
  end
end
