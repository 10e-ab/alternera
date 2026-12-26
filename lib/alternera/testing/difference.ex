defmodule Alternera.Testing.Difference do
  @moduledoc """
  One difference between two recorded messages or flows, as
  `RequestDiffer` and `FlowDiff` report it, and one *gap*: a part that
  could not be compared.

  `part` is what differs and `name` which one of it:

  | `part`    | `name`                                                    |
  |-----------|-----------------------------------------------------------|
  | `:method` | nil                                                       |
  | `:url`    | `"scheme"`, `"host"` or `"path"`                          |
  | `:query`  | the parameter                                             |
  | `:header` | the header, lower case                                    |
  | `:body`   | the JSON path (`$.lines[2].price`), nil for the whole body |
  | `:status` | nil                                                       |
  | `:call`   | the endpoint of a backend call only one side made         |
  | `:order`  | the endpoints whose calls changed places                  |

  `change` reads from the old side to the new one: `:removed` is on the old
  side only, `:added` on the new side only. `diff` is the line diff of a
  body compared as text. `ignored?` is true when the ignore rules cover the
  difference; it is kept so that a view can show it, and does not count in
  `result/2`.

  `key` names the difference without its values, so the same difference in
  two flows has the same key: array indexes are collapsed to `[]`, and
  `FlowDiff` puts the endpoint's template before it.

  `old`, `new` and `diff` hold recorded data. Whoever shows them masks them
  as it masks the exchange.
  """

  @enforce_keys [:part, :change, :key]
  defstruct [:part, :name, :change, :old, :new, :diff, :key, ignored?: false]

  @type part :: :method | :url | :query | :header | :body | :status | :call | :order
  @type change :: :added | :removed | :changed
  @type t :: %__MODULE__{
          part: part(),
          name: String.t() | nil,
          change: change(),
          old: term(),
          new: term(),
          diff: String.t() | nil,
          key: String.t(),
          ignored?: boolean()
        }

  @typedoc """
  A part that could not be compared, and why: `:redacted`, or a reason its
  body could not be read (`Proxy.RecordedBody`, `Proxy.RewrittenBodies`), or
  `:not_completed` for an answer that never reached the client whole.
  """
  @type gap :: %{part: part() | :answer, name: String.t() | nil, reason: term(), key: String.t()}

  @type result :: :same | :different | :not_comparable

  @doc "A difference with its key."
  @spec new(part(), String.t() | nil, change(), keyword()) :: t()
  def new(part, name, change, fields \\ []) do
    struct!(
      %__MODULE__{part: part, name: name, change: change, key: key([part, name, change])},
      fields
    )
  end

  @doc "A gap with its key."
  @spec gap(part() | :answer, String.t() | nil, term()) :: gap()
  def gap(part, name, reason),
    do: %{part: part, name: name, reason: reason, key: key([part, name, "not_comparable"])}

  @doc "`item` (a difference or a gap) with `scope` in front of its key."
  @spec scoped(t() | gap(), String.t()) :: t() | gap()
  def scoped(%{key: key} = item, scope), do: %{item | key: scope <> "|" <> key}

  @doc """
  What the differences and gaps add up to. A difference that is not ignored
  makes it `:different`, whatever else could not be compared; with a gap and
  no such difference it is `:not_comparable`, never `:same`.
  """
  @spec result([t()], [gap()]) :: result()
  def result(differences, gaps) do
    cond do
      Enum.any?(differences, &(not &1.ignored?)) -> :different
      gaps != [] -> :not_comparable
      true -> :same
    end
  end

  defp key(parts) do
    parts
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join("|", &to_string/1)
    |> String.replace(~r/\[\d+\]/, "[]")
  end
end
