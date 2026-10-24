defmodule ReactiveProxy.Testing.Validations.StatusCode do
  @moduledoc """
  Refuses a mock `status_code` outside 200..599, the final HTTP statuses.

  A mock's status is served as the final answer to the request. A 1xx is
  interim — the client reads it, then waits for the real response, which a
  mock never sends — and a value past 599 is no status at all. Both used to
  be stored and served, and the client hung or broke on them. A recorded
  WebSocket handshake (101) is the common way to reach one: creating a mock
  from it is refused before this check by `TestFromExchange.mockable_status?/1`,
  which says why.

  Only a mock is checked. A spy forwards to the upstream and a probe sends
  its own request, so neither serves the stored status; it is the recorded
  one, kept for the staleness diff.

  Checked when the write changes `status_code` or `type`, or enables the
  row: a mock stored before this check existed can still be disabled,
  renamed or re-prioritised.
  """
  use Ash.Resource.Validation

  require Logger

  @final 200..599

  @doc "The statuses a mock may answer with."
  @spec final_range() :: Range.t()
  def final_range, do: @final

  @doc "Whether `status` is a final HTTP status a mock may answer with."
  @spec final?(term()) :: boolean()
  def final?(status), do: is_integer(status) and status in @final

  @impl true
  def validate(changeset, _opts, _context) do
    status = Ash.Changeset.get_attribute(changeset, :status_code)

    if check?(changeset) and is_integer(status) and not final?(status) do
      Logger.warning("Refused mock status code #{status}: not a final status (200..599)")
      {:error, field: :status_code, message: "must be a final status, 200..599; got #{status}"}
    else
      :ok
    end
  end

  defp check?(changeset) do
    Ash.Changeset.get_attribute(changeset, :type) == :mock and
      (changeset.action_type == :create or
         changed?(changeset, :status_code) or
         changed?(changeset, :type) or
         enabling?(changeset))
  end

  # Against the stored value, not `changing_attribute?/2`: the editor sends
  # every field on save, so renaming an old 101 mock writes its 101 back.
  defp changed?(changeset, attribute) do
    case Ash.Changeset.fetch_change(changeset, attribute) do
      {:ok, value} -> value != Map.get(changeset.data, attribute)
      :error -> false
    end
  end

  defp enabling?(changeset) do
    Ash.Changeset.fetch_change(changeset, :enabled) == {:ok, true} and
      changeset.data.enabled != true
  end
end
