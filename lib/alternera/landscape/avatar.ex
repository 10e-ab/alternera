defmodule Alternera.Landscape.Avatar do
  @moduledoc """
  The picture of a system or a person (plan 072, "Pictures for systems and
  people"): what it is made of, and how one is read from a record.

  A system's picture is its initials (up to three letters), one of a fixed
  set of generic icons, or an uploaded image; a person's is their initials
  or an uploaded photo. Initials and icons sit on one of eight colours.
  Without a chosen colour the colour follows from the name, so a record
  never needs a choice to get one. A colour means nothing (not status, not
  risk): the drawings' blue (planned) and orange (to look at) stay theirs.

  The stored image lives in `Landscape.PictureImage`, one per record; the
  record keeps its `picture_digest`, which says that there is one and
  names the version a browser may cache. `of/1` turns a record (or a plain
  map with the same keys) into what a component draws.
  """

  @colours [:blue, :teal, :violet, :amber, :rose, :slate, :green, :sky]

  @icons [
    :database,
    :cart,
    :bank,
    :truck,
    :mail,
    :server,
    :cloud,
    :document,
    :chart,
    :lock,
    :globe,
    :factory,
    :users,
    :box,
    :calendar,
    :card,
    :gear,
    :phone,
    :key,
    :bell
  ]

  @system_kinds [:initials, :icon, :image]
  @person_kinds [:initials, :image]

  @typedoc "What a component draws: the shape, what fills it and the colour behind it."
  @type t :: %{
          shape: :square | :round,
          kind: :initials | :icon | :image,
          letters: String.t(),
          icon: atom() | nil,
          colour: atom(),
          src: String.t() | nil,
          name: String.t()
        }

  @doc "The eight colours a picture's initials or icon sit on."
  @spec colours() :: [atom()]
  def colours, do: @colours

  @doc "The generic icons a system's picture may show."
  @spec icons() :: [atom()]
  def icons, do: @icons

  @doc "What a system's picture may be."
  @spec system_kinds() :: [atom()]
  def system_kinds, do: @system_kinds

  @doc "What a person's picture may be."
  @spec person_kinds() :: [atom()]
  def person_kinds, do: @person_kinds

  @doc "The colour a name gets when none was chosen: the same name, the same colour."
  @spec colour_for(String.t() | nil) :: atom()
  def colour_for(name), do: Enum.at(@colours, :erlang.phash2(String.downcase(name || ""), 8))

  @doc """
  Initials of a name: the first letters of the first two words, or the
  first two letters of a single word for a system (`ERP` stays `ER`).
  """
  @spec initials(String.t() | nil) :: String.t()
  def initials(name) do
    name
    |> to_string()
    |> String.split(~r/[\s._@-]+/u, trim: true)
    |> case do
      [] -> "?"
      [one] -> one |> String.slice(0, 2) |> String.upcase()
      [a, b | _] -> String.upcase(String.first(a) <> String.first(b))
    end
  end

  @doc """
  The picture of `record`: an `ExternalSystem`, a `Person`, or a plain map
  with `:name` and the `picture_*` keys. `shape` is `:square` for a
  system and `:round` for a person; a struct says which by itself.
  """
  @spec of(map(), keyword()) :: t()
  def of(record, opts \\ []) do
    shape = Keyword.get_lazy(opts, :shape, fn -> shape_of(record) end)
    name = Map.get(record, :name) || ""
    digest = Map.get(record, :picture_digest)
    kind = drawable_kind(Map.get(record, :picture_kind) || :initials, record, shape)

    %{
      shape: shape,
      kind: kind,
      letters: letters_of(Map.get(record, :picture_letters), name, shape),
      icon: Map.get(record, :picture_icon),
      colour: Map.get(record, :picture_colour) || colour_for(name),
      src: if(kind == :image, do: src(record, shape, digest)),
      name: name
    }
  end

  # A kind that cannot be drawn falls back to initials: an image with no
  # stored bytes, an icon on a round picture or with no icon chosen.
  defp drawable_kind(:image, %{picture_digest: digest}, _shape) when is_binary(digest), do: :image
  defp drawable_kind(:image, _record, _shape), do: :initials
  defp drawable_kind(:icon, _record, :round), do: :initials

  defp drawable_kind(:icon, record, _shape),
    do: if(Map.get(record, :picture_icon), do: :icon, else: :initials)

  defp drawable_kind(kind, _record, _shape), do: kind

  defp letters_of(letters, _name, :square) when is_binary(letters) and letters != "", do: letters
  defp letters_of(_letters, name, _shape), do: initials(name)

  @doc "The path an uploaded picture is served at, with its digest for caching."
  @spec src(map(), :square | :round, String.t()) :: String.t()
  def src(%{id: id}, :square, digest), do: "/pictures/systems/#{id}/#{digest}"
  def src(%{id: id}, :round, digest), do: "/pictures/people/#{id}/#{digest}"

  # By `__struct__`, not `%ExternalSystem{}`: the records read this
  # module's lists at compile time, and a struct pattern here would close
  # a compile cycle with them.
  defp shape_of(%{__struct__: Alternera.Landscape.ExternalSystem}), do: :square
  defp shape_of(_other), do: :round
end
