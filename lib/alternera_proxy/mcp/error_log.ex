defmodule AlterneraProxy.Mcp.ErrorLog do
  @moduledoc """
  Logs a failed MCP tool operation at a level that reflects *whose* fault it is.

  MCP tools are a caller-facing API, so most of what fails is the caller asking
  for something that isn't there or isn't allowed: a stale id, a validation the
  resource is supposed to enforce, a role that may not write. Those are the API
  working correctly, and logging them at `:error` filled `logs/error.log` with
  entries no operator can act on — which matters because the error handler drops
  messages under load, so avoidable noise costs real records.

  Ash already carries the distinction in the error's `class`:

    * `:invalid` — the request was bad (`NotFound`, changeset validations,
      resource-defined refusals like "cannot delete a proxy user that has been
      used"). The caller is told; we log at `:warning`.
    * `:forbidden` — policy denied it. Same: expected, `:warning`.
    * `:framework` / `:unknown` / anything else — a DB failure, a bug, an
      unhandled shape. Ours, so `:error`.

  Per the project hard rule the error is always logged; only the level moves.
  """

  require Logger

  @caller_fault_classes [:invalid, :forbidden]

  @doc """
  Log `error` from `operation` (a short description, e.g. `"get rule"`).

  Always returns `:ok` so it can sit in front of the tool's `{:error, _}` return.
  """
  @spec log(String.t(), term()) :: :ok
  def log(operation, error) do
    message = "Failed to #{operation}: #{inspect(error)}"

    if caller_fault?(error) do
      Logger.warning(message)
    else
      Logger.error(message)
    end

    :ok
  end

  defp caller_fault?(%{class: class}) when class in @caller_fault_classes, do: true
  defp caller_fault?(_error), do: false
end
