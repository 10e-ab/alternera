defmodule Alternera.Intakes.Validations.Built do
  @moduledoc """
  `:confirm` is the requester's word about what was built, so it is taken
  only while the request is built: before that there is nothing to
  confirm, and a request being built again is confirmed when that build
  is done.
  """

  use Ash.Resource.Validation

  @impl true
  def validate(changeset, _opts, _context) do
    if changeset.data.status == :built,
      do: :ok,
      else: {:error, field: :status, message: "only a built request is confirmed"}
  end

  @impl true
  def describe(_opts), do: [message: "the request is not built", vars: []]
end
