defmodule AlterneraProxy.CacheEntryFixtures.Unprintable do
  @moduledoc "A struct whose `String.Chars` implementation raises, for `Store.Readable`."

  defstruct [:n]

  defimpl String.Chars do
    def to_string(_struct), do: raise("no text form")
  end
end
