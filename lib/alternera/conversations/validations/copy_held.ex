defmodule Alternera.Conversations.Validations.CopyHeld do
  @moduledoc """
  A message whose copy was mailed in the last hour is kept until the hour
  is over. The hourly copy limit (`Threads`) counts these messages, so
  deleting them would let a member send more copies than the limit.
  """

  use Ash.Resource.Validation

  @hour 3600

  @impl true
  def validate(changeset, _opts, _context) do
    case changeset.data do
      %{copy_sent_at: %DateTime{} = sent} ->
        until = DateTime.add(sent, @hour, :second)

        if DateTime.compare(DateTime.utc_now(), until) == :lt,
          do:
            {:error,
             field: :copy_sent_at,
             message:
               "a copy of it was mailed less than an hour ago; it can be deleted after #{Calendar.strftime(until, "%H:%M")} UTC"},
          else: :ok

      _not_copied ->
        :ok
    end
  end
end
