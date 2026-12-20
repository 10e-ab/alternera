defmodule Alternera.Landscape.Pictures do
  @moduledoc """
  Setting and reading the pictures of systems and people
  (`Landscape.Avatar`, `Landscape.PictureImage`).

  `set/3` runs the record's `:set_picture` action, so its policy decides:
  whoever may edit a system sets its picture; a person sets their own
  (a guest's login included), and a tenant admin anyone's.
  """

  import Ash.Expr
  require Ash.Query
  require Logger

  alias Alternera.Landscape.Avatar
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Landscape.Person
  alias Alternera.Landscape.PictureImage
  alias Alternera.SystemActor

  @type owner :: ExternalSystem.t() | Person.t()

  @doc """
  Sets `record`'s picture from `params`: `"kind"` (`initials`, `icon` or
  `image`), `"letters"` (a system's, up to three), `"icon"`, `"colour"`
  (empty for the one that follows from the name) and `"image"`, the bytes
  of a new upload (absent to keep the stored one).
  """
  @spec set(owner(), term(), map()) :: {:ok, owner()} | {:error, term()}
  def set(record, actor, params) do
    attrs =
      %{
        picture_kind: atom(params["kind"], kinds(record)) || :initials,
        picture_colour: atom(params["colour"], Avatar.colours())
      }
      |> then(fn attrs ->
        case record do
          %ExternalSystem{} ->
            Map.merge(attrs, %{
              picture_letters: letters(params["letters"]),
              picture_icon: atom(params["icon"], Avatar.icons())
            })

          %Person{} ->
            attrs
        end
      end)

    attrs =
      case params["image"] do
        data when is_binary(data) and data != "" ->
          Map.put(attrs, :picture_image, %{"data" => data})

        _ ->
          attrs
      end

    Ash.update(record, attrs, action: :set_picture, actor: actor, tenant: record.tenant_id)
  end

  @doc "May `actor` set `record`'s picture?"
  @spec can_set?(owner(), term()) :: boolean()
  def can_set?(record, actor) do
    record
    |> Ash.Changeset.for_update(:set_picture, %{}, actor: actor, tenant: record.tenant_id)
    |> Ash.can?(actor, maybe_is: false)
  end

  @doc """
  The stored image of the system (`:systems`) or the person (`:people`)
  with `id`, read without policies: the caller decides who may see it.
  """
  @spec image(:systems | :people, String.t()) :: {:ok, PictureImage.t()} | :none
  def image(owner, id) do
    key = if owner == :systems, do: :external_system_id, else: :person_id

    with {:ok, _} <- Ecto.UUID.cast(id),
         {:ok, [image | _]} <-
           PictureImage
           |> Ash.Query.filter(^ref(key) == ^id)
           |> Ash.read(actor: SystemActor.new(), authorize?: false) do
      {:ok, image}
    else
      {:ok, []} ->
        :none

      :error ->
        :none

      {:error, error} ->
        Logger.error("Could not read the picture of #{owner} #{id}: #{inspect(error)}")
        :none
    end
  end

  @doc """
  The stored images of the records with `ids` as data URIs, by record id:
  what a drawing's export and a mail embed in place of a link.
  """
  @spec data_uris(:systems | :people, [String.t()]) :: %{String.t() => String.t()}
  def data_uris(_owner, []), do: %{}

  def data_uris(owner, ids) do
    key = if owner == :systems, do: :external_system_id, else: :person_id

    PictureImage
    |> Ash.Query.filter(^ref(key) in ^ids)
    |> Ash.read(actor: SystemActor.new(), authorize?: false)
    |> case do
      {:ok, images} ->
        Map.new(images, &{Map.get(&1, key), data_uri(&1)})

      {:error, error} ->
        Logger.error("Could not read pictures of #{owner}: #{inspect(error)}")
        %{}
    end
  end

  @doc """
  Every stored image of the tenant as a data URI, by the id of its system
  or person: what an export writes.
  """
  @spec tenant_data_uris(String.t()) :: {:ok, %{String.t() => String.t()}} | {:error, term()}
  def tenant_data_uris(tenant_id) do
    PictureImage
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.read(actor: SystemActor.new(), authorize?: false)
    |> case do
      {:ok, images} ->
        {:ok, Map.new(images, &{&1.external_system_id || &1.person_id, data_uri(&1)})}

      {:error, error} ->
        Logger.error("Could not read the pictures of tenant #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc "The bytes of a data URI an export wrote, or `:error`."
  @spec from_data_uri(term()) :: {:ok, binary()} | :error
  def from_data_uri("data:" <> rest) do
    case String.split(rest, ";base64,", parts: 2) do
      [_type, data] -> Base.decode64(data, ignore: :whitespace)
      _other -> :error
    end
  end

  def from_data_uri(_value), do: :error

  @doc "An image as a data URI."
  @spec data_uri(PictureImage.t()) :: String.t()
  def data_uri(%PictureImage{content_type: type, data: data}),
    do: "data:#{type};base64,#{Base.encode64(data)}"

  defp kinds(%ExternalSystem{}), do: Avatar.system_kinds()
  defp kinds(%Person{}), do: Avatar.person_kinds()

  defp atom(value, allowed) when is_binary(value),
    do: Enum.find(allowed, &(Atom.to_string(&1) == value))

  defp atom(value, allowed) when is_atom(value), do: if(value in allowed, do: value)
  defp atom(_value, _allowed), do: nil

  @doc """
  A system's picture letters as they are stored: trimmed and upper-cased,
  nil for none. The dialog and an import both go through it.
  """
  @spec letters(term()) :: String.t() | nil
  def letters(value) when is_binary(value) do
    case value |> String.trim() |> String.upcase() do
      "" -> nil
      letters -> letters
    end
  end

  def letters(_value), do: nil
end
