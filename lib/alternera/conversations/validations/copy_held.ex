defmodule Alternera.Conversations.Validations.CopyHeld do
  @moduledoc """
  A message whose copy was mailed in the last hour is kept until the hour
  is over. The hourly copy limit (`Threads`) counts these messages, so
  deleting them through `:delete` would let a member send more copies
  than the limit. It guards that action only: a message removed with its
  request, system or person (the database's cascade) still leaves the
  count, which only a tenant admin can do.
  """

  use Ash.Resource.Validation

  @hour 3600

  @impl true
  def validate(changeset, _opts, _context) do
    case changeset.data do
      %{copy_sent_at: %DateTime{} = sent} ->
        left = @hour - DateTime.diff(DateTime.utc_now(), sent, :second)

        # Said as minutes from now, so it reads the same in every zone.
        if left > 0,
          do:
            {:error,
             field: :copy_sent_at,
             message:
               "a copy of it was mailed less than an hour ago; it can be deleted in #{div(left + 59, 60)} min"},
          else: :ok

      _not_copied ->
        :ok
    end
  end
end
