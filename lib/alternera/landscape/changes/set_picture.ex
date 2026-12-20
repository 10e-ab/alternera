defmodule Alternera.Landscape.Changes.SetPicture do
  @moduledoc """
  Stores a system's or a person's uploaded image with the record, in its
  action's transaction (`Landscape.Avatar`, `Landscape.PictureImage`).

  The action takes a `picture_image` argument: `%{"data" => bytes}` (an
  upload, checked by `Landscape.PictureFile`), or nil to keep what is
  stored. When the record's `picture_kind` is then not `:image`, the
  stored image is removed, so no image lingers that nothing shows. The
  record's `picture_digest` follows the stored image.

  `owner:` is `:system` or `:person`.
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Alternera.Landscape.PictureFile
  alias Alternera.Landscape.PictureImage
  alias Alternera.SystemActor

  @impl true
  def change(changeset, opts, _context) do
    owner = Keyword.fetch!(opts, :owner)

    case Ash.Changeset.get_argument(changeset, :picture_image) do
      nil ->
        if Ash.Changeset.get_attribute(changeset, :picture_kind) == :image and
             is_nil(Ash.Changeset.get_attribute(changeset, :picture_digest)) do
          Ash.Changeset.add_error(changeset,
            field: :picture_image,
            message: "choose an image first"
          )
        else
          maybe_remove(changeset, owner)
        end

      upload ->
        store(changeset, owner, upload)
    end
  end

  defp store(changeset, owner, upload) do
    data = Map.get(upload, "data") || Map.get(upload, :data)

    case PictureFile.check(data, owner) do
      {:ok, checked} ->
        changeset
        |> Ash.Changeset.force_change_attribute(:picture_kind, :image)
        |> Ash.Changeset.force_change_attribute(:picture_digest, checked.digest)
        |> Ash.Changeset.after_action(fn _changeset, record ->
          with :ok <- delete_image(record, owner),
               {:ok, _image} <- create_image(record, owner, checked) do
            {:ok, record}
          end
        end)

      {:error, reason} ->
        Ash.Changeset.add_error(changeset, field: :picture_image, message: "the image #{reason}")
    end
  end

  defp maybe_remove(changeset, owner) do
    if Ash.Changeset.get_attribute(changeset, :picture_kind) != :image and
         not is_nil(changeset.data.picture_digest) do
      changeset
      |> Ash.Changeset.force_change_attribute(:picture_digest, nil)
      |> Ash.Changeset.after_action(fn _changeset, record ->
        with :ok <- delete_image(record, owner), do: {:ok, record}
      end)
    else
      changeset
    end
  end

  defp create_image(record, owner, checked) do
    PictureImage
    |> Ash.Changeset.for_create(
      :store,
      Map.merge(Map.take(checked, [:content_type, :data, :digest]), %{
        owner_key(owner) => record.id
      }),
      tenant: record.tenant_id,
      actor: SystemActor.new(),
      authorize?: false
    )
    |> Ash.create()
    |> case do
      {:ok, image} ->
        {:ok, image}

      {:error, error} ->
        Logger.error("Could not store the picture of #{owner} #{record.id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete_image(record, owner) do
    key = owner_key(owner)

    PictureImage
    |> Ash.Query.filter(^ref(key) == ^record.id)
    |> Ash.bulk_destroy(:destroy, %{},
      tenant: record.tenant_id,
      actor: SystemActor.new(),
      authorize?: false,
      strategy: [:atomic, :stream],
      return_errors?: true
    )
    |> case do
      %Ash.BulkResult{status: :success} ->
        :ok

      %Ash.BulkResult{errors: errors} ->
        Logger.error("Could not remove the picture of #{owner} #{record.id}: #{inspect(errors)}")
        {:error, "the old image could not be removed"}
    end
  end

  defp owner_key(:system), do: :external_system_id
  defp owner_key(:person), do: :person_id
end
