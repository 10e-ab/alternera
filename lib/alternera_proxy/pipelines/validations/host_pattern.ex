defmodule AlterneraProxy.Pipelines.Validations.HostPattern do
  @moduledoc """
  Refuses a pipeline `host_pattern` that is not an exact host, `*.suffix`
  or any host (`*`), so a malformed or unsupported pattern is caught when
  it is written (`AlterneraProxy.HostPattern.validate_match_host/1`). Globs,
  regular expressions and a `:port` are refused: the port is matched by a
  Port condition. `[private]` (`Pipelines.Private`) is accepted: a private
  pipeline matches no request and runs only when another pipeline calls it.

  Checked when the write changes `host_pattern`, or enables the row, like
  `Pipelines.Changes.ValidateConditions`: a pipeline stored before this
  check existed can still be disabled, renamed or re-prioritised.
  """
  use Ash.Resource.Validation

  require Logger

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.Pipelines.Private

  @impl true
  def validate(changeset, _opts, _context) do
    with {:ok, pattern} when is_binary(pattern) <- pattern_to_check(changeset),
         false <- Private.private?(pattern),
         {:error, reason} <- HostPattern.validate_match_host(pattern) do
      Logger.warning("Refused pipeline host pattern #{inspect(pattern)}: #{reason}")

      {:error,
       field: :host_pattern,
       message:
         HostPattern.match_host_message(pattern, reason) <>
           ", or #{Private.host()} for a pipeline only other pipelines call"}
    else
      _ -> :ok
    end
  end

  # The pattern this write sets, else the stored one when the write enables
  # the row: a row the restriction disabled (`HostPattern.Upgrade` could not
  # rewrite its host) is enabled again only with a host the field accepts.
  defp pattern_to_check(changeset) do
    case Ash.Changeset.fetch_change(changeset, :host_pattern) do
      {:ok, pattern} -> {:ok, pattern}
      :error -> if enabling?(changeset), do: {:ok, stored(changeset)}, else: :skip
    end
  end

  defp enabling?(changeset) do
    changeset.action_type == :update and
      Ash.Changeset.fetch_change(changeset, :enabled) == {:ok, true} and
      changeset.data.enabled != true
  end

  defp stored(changeset), do: Ash.Changeset.get_attribute(changeset, :host_pattern)
end
