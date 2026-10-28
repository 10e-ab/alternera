defmodule AlterneraProxy.SandboxError do
  @moduledoc """
  Recognises a `DBConnection.OwnershipError` — a database call made from a
  process that owns no Ecto SQL sandbox connection.

  This failure can only happen under `Ecto.Adapters.SQL.Sandbox`, i.e. in the
  test suite, and it says nothing about the code under test: a long-lived
  singleton (the settings cache, a compiler) reads the database in ITS OWN
  process, and that process is neither the test nor one the test allowed. The
  read fails identically every time and no production deployment can produce
  it.

  Call sites that must shout about a genuine database failure use this to stay
  quiet about that one artifact — *without* widening the silence to any other
  error, which is the whole reason it is a named predicate rather than a
  `rescue` at each site.

  Ash wraps the exception and then STRINGIFIES it into
  `Ash.Error.Unknown.UnknownError.error`, so the struct is gone by the time an
  `{:error, error}` tuple reaches a caller — hence the string check on the
  rendered error alongside the struct match.
  """

  @marker "DBConnection.OwnershipError"

  @doc """
  Whether `error` is (or wraps) a sandbox ownership failure.

  Accepts anything a failed call hands back: the exception itself, an Ash
  error struct, or any term that renders it.
  """
  @spec ownership?(term()) :: boolean()
  def ownership?(%DBConnection.OwnershipError{}), do: true
  def ownership?(error), do: String.contains?(inspect(error), @marker)
end
