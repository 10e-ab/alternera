defmodule Alternera.Mcp.PictureProposal do
  @moduledoc """
  A picture for a system or a person that the assistant prepares for the
  user to check and save (`propose_picture`, beside `propose_form_values`).

  Nothing is saved here and no image is read here. The proposal is the
  picture setting's values (kind, letters, icon, colour) and, for an image,
  the id of a picture the user attached to this conversation. The
  conversation's server stores it as a `:proposal` row whose button opens
  the record's page with its picture dialog filled in
  (`AlterneraWeb.Components.PictureSetting`). There the browser crops and
  scales the attached image as it does an upload, the server checks the
  result (`Landscape.PictureFile`), and the user saves with the dialog's
  own Save, as themselves. So the image is only ever decoded by the
  user's browser, and the tool is offered only to the assistant's own key
  (`ToolScope.own_tools/0`): a client without a browser cannot use it.

  The record is read as the user, and a proposal the user could not save
  (`Pictures.can_set?/2`) is refused in the tool's answer.
  """

  require Ash.Query

  alias Alternera.Assistant.Attachment
  alias Alternera.Landscape.{Avatar, ExternalSystem, People, Pictures, Systems}

  @typedoc "A checked proposal, in the shape `ConversationServer.propose/2` stores."
  @type prepared :: %{
          form: String.t(),
          section: nil,
          label: String.t(),
          path: String.t(),
          values: map(),
          changes: [%{field: String.t(), old: String.t(), new: String.t()}]
        }

  @doc "The proposal's form name for a system's or a person's picture."
  @spec form(:system | :person) :: String.t()
  def form(:system), do: "picture.system"
  def form(:person), do: "picture.person"

  @doc "Whether a stored proposal is a picture proposal."
  @spec picture?(map()) :: boolean()
  def picture?(%{form: form}), do: form in [form(:system), form(:person)]
  def picture?(_proposal), do: false

  @doc """
  Checks `args` (string keys: `owner`, `record`, `kind`, `letters`, `icon`,
  `colour`, `image`) for the user `actor` in `tenant_id`, with the images
  attached to `conversation_id`.
  """
  @spec prepare(String.t(), String.t(), term(), map()) :: {:ok, prepared()} | {:error, String.t()}
  def prepare(conversation_id, tenant_id, actor, args) when is_map(args) do
    with {:ok, owner} <- owner(args["owner"]),
         {:ok, record} <- record(owner, tenant_id, actor, args["record"]),
         :ok <- may_set(record, actor),
         {:ok, attachment} <- image(conversation_id, actor, args["image"]),
         {:ok, values} <- values(owner, record, args, attachment) do
      {:ok,
       %{
         form: form(owner),
         section: nil,
         label: "Picture of #{record.name}",
         path: path(owner, record),
         values: values,
         changes: changes(owner, record, values, attachment)
       }}
    end
  end

  def prepare(_conversation_id, _tenant_id, _actor, _args),
    do: {:error, "the arguments must be an object"}

  defp owner("system"), do: {:ok, :system}
  defp owner("person"), do: {:ok, :person}
  defp owner(other), do: {:error, "owner must be system or person, not #{inspect(other)}"}

  defp record(owner, tenant_id, actor, ref) when is_binary(ref) and ref != "" do
    case lookup(owner, tenant_id, actor, ref) do
      {:ok, nil} ->
        {:error, "there is no #{owner} #{inspect(ref)}"}

      {:ok, record} ->
        {:ok, record}

      {:error, error} ->
        {:error, "the #{owner} #{inspect(ref)} could not be read: #{Exception.message(error)}"}
    end
  end

  defp record(owner, _tenant_id, _actor, _ref),
    do:
      {:error,
       "record must name the #{owner} (#{if owner == :system, do: "its key or id", else: "its id or exact name"})"}

  defp lookup(:system, tenant_id, actor, ref), do: Systems.get(tenant_id, actor, ref)
  defp lookup(:person, tenant_id, actor, ref), do: People.get(tenant_id, actor, ref)

  defp may_set(record, actor) do
    if Pictures.can_set?(record, actor),
      do: :ok,
      else: {:error, "the user may not change the picture of #{record.name}"}
  end

  # The image is one the user attached to this conversation: the newest
  # ("latest") or the one with this file name. Its bytes are not read.
  defp image(_conversation_id, _actor, nil), do: {:ok, nil}

  defp image(conversation_id, actor, wanted) when is_binary(wanted) do
    images =
      Attachment
      |> Ash.Query.filter(conversation_id == ^conversation_id and kind == :image)
      |> Ash.Query.select([:id, :name, :media_type, :inserted_at])
      |> Ash.Query.sort(inserted_at: :desc, id: :desc)
      |> Ash.read(actor: actor)

    case {images, wanted} do
      {{:ok, []}, _wanted} ->
        {:error,
         "no image is attached to this conversation: ask the user to attach the picture to a message"}

      {{:ok, [newest | _]}, "latest"} ->
        {:ok, newest}

      {{:ok, images}, name} ->
        case Enum.find(images, &(&1.name == name)) do
          nil ->
            {:error,
             "no attached image is named #{inspect(name)}; the attached images are " <>
               Enum.map_join(images, ", ", &inspect(&1.name))}

          image ->
            {:ok, image}
        end

      {{:error, error}, _wanted} ->
        {:error, "the attached images could not be read: #{Exception.message(error)}"}
    end
  end

  defp image(_conversation_id, _actor, other),
    do: {:error, "image must be \"latest\" or an attached file's name, not #{inspect(other)}"}

  defp values(owner, record, args, attachment) do
    kinds = if owner == :system, do: Avatar.system_kinds(), else: Avatar.person_kinds()
    current = current(record)

    with {:ok, kind} <- kind(args["kind"], attachment, kinds, current["kind"]),
         :ok <- image_for(kind, attachment),
         {:ok, letters} <- letters(owner, args["letters"], current["letters"]),
         {:ok, icon} <- choice(:icon, owner, args["icon"], Avatar.icons(), current["icon"]),
         {:ok, colour} <- colour(args["colour"], current["colour"]) do
      {:ok,
       %{
         "owner" => Atom.to_string(owner),
         "record_id" => record.id,
         "kind" => kind,
         "letters" => letters,
         "icon" => icon,
         "colour" => colour,
         "attachment_id" => attachment && attachment.id
       }}
    end
  end

  defp kind(nil, nil, _kinds, current), do: {:ok, current}
  defp kind(nil, _attachment, _kinds, _current), do: {:ok, "image"}

  defp kind(kind, _attachment, kinds, _current) when is_binary(kind) do
    if kind in Enum.map(kinds, &Atom.to_string/1),
      do: {:ok, kind},
      else: {:error, "kind must be one of #{Enum.join(kinds, ", ")}, not #{inspect(kind)}"}
  end

  defp kind(kind, _attachment, kinds, _current),
    do: {:error, "kind must be one of #{Enum.join(kinds, ", ")}, not #{inspect(kind)}"}

  defp image_for("image", nil),
    do:
      {:error,
       "an image picture needs image: \"latest\" or the name of an image the user attached"}

  defp image_for("image", _attachment), do: :ok
  defp image_for(_kind, nil), do: :ok

  defp image_for(kind, _attachment),
    do: {:error, "image goes with kind image, not with kind #{kind}"}

  defp letters(_owner, nil, current), do: {:ok, current}

  defp letters(:person, _letters, _current),
    do: {:error, "a person's initials follow from their name; letters is for a system"}

  defp letters(:system, letters, _current) when is_binary(letters) do
    case Pictures.letters(letters) do
      nil ->
        {:ok, ""}

      clean ->
        if String.length(clean) <= 3 and String.match?(clean, ~r/\A[\p{L}\p{N}]+\z/u),
          do: {:ok, clean},
          else:
            {:error, "letters must be one to three letters or digits, not #{inspect(letters)}"}
    end
  end

  defp letters(:system, letters, _current),
    do: {:error, "letters must be text, not #{inspect(letters)}"}

  defp choice(_field, _owner, nil, _allowed, current), do: {:ok, current}

  defp choice(field, :person, _value, _allowed, _current),
    do: {:error, "#{field} is for a system's picture"}

  defp choice(field, :system, value, allowed, _current) when is_binary(value) do
    if value in Enum.map(allowed, &Atom.to_string/1),
      do: {:ok, value},
      else: {:error, "#{field} must be one of #{Enum.join(allowed, ", ")}, not #{inspect(value)}"}
  end

  defp choice(field, _owner, value, allowed, _current),
    do: {:error, "#{field} must be one of #{Enum.join(allowed, ", ")}, not #{inspect(value)}"}

  defp colour(nil, current), do: {:ok, current}
  defp colour("", _current), do: {:ok, ""}

  defp colour(value, _current) when is_binary(value) do
    if value in Enum.map(Avatar.colours(), &Atom.to_string/1),
      do: {:ok, value},
      else:
        {:error,
         "colour must be one of #{Enum.join(Avatar.colours(), ", ")} " <>
           "(or empty for the one that follows from the name), not #{inspect(value)}"}
  end

  defp colour(value, _current),
    do:
      {:error,
       "colour must be one of #{Enum.join(Avatar.colours(), ", ")}, not #{inspect(value)}"}

  defp current(record) do
    %{
      "kind" => to_string(Map.get(record, :picture_kind) || :initials),
      "letters" => Map.get(record, :picture_letters) || "",
      "icon" => to_string(Map.get(record, :picture_icon) || :database),
      "colour" => to_string(Map.get(record, :picture_colour) || "")
    }
  end

  # The fields the dialog will show changed, old → new, as the card lists
  # them. An icon or letters that the chosen kind does not show are left out.
  defp changes(owner, record, values, attachment) do
    current = current(record)

    fields =
      case {owner, values["kind"]} do
        {:system, "initials"} -> ["kind", "letters", "colour"]
        {:system, "icon"} -> ["kind", "icon", "colour"]
        {_owner, "image"} -> ["kind"]
        {:person, _kind} -> ["kind", "colour"]
      end

    changed =
      for field <- fields, current[field] != values[field] do
        %{field: field, old: shown(field, current[field]), new: shown(field, values[field])}
      end

    image =
      if attachment,
        do: [
          %{
            field: "image",
            old: if(Map.get(record, :picture_digest), do: "the stored one", else: "(none)"),
            new: attachment.name <> " (cropped in your browser)"
          }
        ],
        else: []

    changed ++ image
  end

  defp shown("colour", ""), do: "from the name"
  defp shown("letters", ""), do: "from the name"
  defp shown(_field, value), do: value

  defp path(:system, %ExternalSystem{id: id}), do: "/systems/#{id}"
  defp path(:person, %{id: id}), do: "/people/#{id}"
end
