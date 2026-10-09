defmodule ReactiveProxy.Testing.Validations.HostPattern do
  @moduledoc """
  Refuses a test `host_pattern` that `ReactiveProxy.HostPattern` cannot
  parse, so a malformed pattern is caught when it is written instead of
  matching no host at request time.

  Every tier is accepted: an exact host, `*.suffix`, a glob or `^regex`
  pattern, each with an optional `:port` (any host is stored as `nil`).
  The pattern tier is allowed so a wildcard `host` condition can be lifted
  into the column as it is.

  Checked only when the write changes `host_pattern`: a test stored before
  this check existed can still be disabled, renamed or re-prioritised.
  """
  use Ash.Resource.Validation

  require Logger

  alias ReactiveProxy.HostPattern

  @impl true
  def validate(changeset, _opts, _context) do
    with {:ok, pattern} when is_binary(pattern) <-
           Ash.Changeset.fetch_change(changeset, :host_pattern),
         {:error, reason} <- HostPattern.validate(pattern) do
      Logger.warning("Refused test host pattern #{inspect(pattern)}: #{reason}")
      {:error, field: :host_pattern, message: message(pattern)}
    else
      _ -> :ok
    end
  end

  defp message(pattern) do
    "#{inspect(pattern)} is not a host pattern: use a host (api.example.com), " <>
      "*.example.com for every host below example.com, a glob such as " <>
      "api-*.example.com or a regular expression starting with ^, each " <>
      "optionally followed by :port; leave it empty for any host"
  end
end
