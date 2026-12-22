defmodule AlterneraWeb.Components.PictureSetting do
  @moduledoc """
  The Picture setting of a system or a person, in a modal (plan 072,
  `avatars-page.html` screens 2 and 3): what the picture is (Initials,
  Icon or Image for a system; Initials or Photo for a person), the
  letters, the icon, the colour and an upload, with a preview in the
  sizes the picture shows at. Nothing is stored until Save.

  Opened by `picture_button/1` (the picture beside a page's title), which
  pushes `open` to the component. Save runs `Landscape.Pictures.set/3`
  as `actor`, so the record's policy decides; the page then gets
  `{:picture_saved, record}` and puts the record back in its assigns.

  An upload is cropped to a square in the browser (the `PictureSetting`
  hook, which scales a PNG or JPEG to 256 px) and checked again here
  (`Landscape.PictureFile`) as soon as it arrives, so a refused file is
  said before Save.
  """

  use AlterneraWeb, :live_component

  require Logger

  alias Alternera.Landscape.{Avatar, ExternalSystem, PictureFile, Pictures}
  alias AlterneraWeb.Components.Avatar, as: AvatarComponent
  alias Phoenix.LiveView.JS

  @doc """
  The picture beside a page's title: a button that opens the setting
  (`target`, the component's id) when `editable`, else the picture alone.
  """
  attr :for, :map, required: true
  attr :target, :string, required: true
  attr :editable, :boolean, default: false
  attr :size, :string, default: "lg"
  attr :id, :string, default: nil

  def picture_button(assigns) do
    ~H"""
    <%= if @editable do %>
      <button
        type="button"
        id={@id}
        class="alternera-avatar-button"
        aria-label="Change the picture"
        title="Change the picture"
        phx-click={JS.push("open", target: "##{@target}")}
      >
        <.alternera_avatar for={@for} size={@size} />
        <span class="alternera-avatar-button-mark" aria-hidden="true">
          <.icon name="hero-pencil" class="w-3 h-3" />
        </span>
      </button>
    <% else %>
      <.alternera_avatar id={@id} for={@for} size={@size} />
    <% end %>
    """
  end

  @impl true
  def mount(socket),
    do: {:ok, assign(socket, open: false, error: nil, proposed_src: nil, from_assistant: false)}

  # A picture the assistant prepared (`AlterneraWeb.AssistantPictureFill`):
  # the dialog opens with its values. An attached image is named by its
  # address for the browser to fetch and crop (`proposed_src`); until that
  # arrives as an "image" event, the draft keeps the stored image and Save
  # is disabled, or it would save the old picture.
  @impl true
  def update(%{proposal: values}, socket) do
    draft =
      socket.assigns.record
      |> draft()
      |> Map.merge(Map.take(values, ["kind", "letters", "icon", "colour"]))

    src =
      case values["attachment_id"] do
        id when is_binary(id) -> ~p"/assistant/attachments/#{id}"
        nil -> nil
      end

    {:ok,
     assign(socket, open: true, error: nil, draft: draft, proposed_src: src, from_assistant: true)}
  end

  def update(assigns, socket) do
    {:ok, socket |> assign(assigns) |> assign_new(:draft, fn -> draft(assigns.record) end)}
  end

  @impl true
  def handle_event("open", _params, socket) do
    {:noreply,
     assign(socket,
       open: true,
       error: nil,
       draft: draft(socket.assigns.record),
       proposed_src: nil,
       from_assistant: false
     )}
  end

  def handle_event("close", _params, socket),
    do: {:noreply, assign(socket, open: false, proposed_src: nil)}

  def handle_event("kind", %{"kind" => kind}, socket), do: {:noreply, put(socket, "kind", kind)}
  def handle_event("icon", %{"icon" => icon}, socket), do: {:noreply, put(socket, "icon", icon)}

  def handle_event("colour", %{"colour" => colour}, socket),
    do: {:noreply, put(socket, "colour", colour)}

  def handle_event("letters", %{"letters" => letters}, socket),
    do: {:noreply, put(socket, "letters", letters |> String.upcase() |> String.slice(0, 3))}

  def handle_event("reset", _params, socket) do
    draft = %{socket.assigns.draft | "kind" => "initials", "letters" => "", "colour" => ""}

    {:noreply,
     assign(socket, draft: Map.merge(draft, %{"image" => nil, "src" => nil}), proposed_src: nil)}
  end

  def handle_event("image", %{"data" => base64}, socket) do
    owner = owner(socket.assigns.record)

    with {:ok, data} <- Base.decode64(base64, ignore: :whitespace),
         {:ok, checked} <- PictureFile.check(data, owner) do
      src = "data:#{checked.content_type};base64,#{Base.encode64(checked.data)}"

      draft =
        Map.merge(socket.assigns.draft, %{
          "kind" => "image",
          "image" => checked.data,
          "src" => src
        })

      {:noreply, assign(socket, draft: draft, error: nil, proposed_src: nil)}
    else
      {:error, reason} when is_binary(reason) ->
        Logger.warning("Picture setting: an upload was refused: the image #{reason}")
        {:noreply, assign(socket, error: "The image #{reason}.", proposed_src: nil)}

      :error ->
        Logger.warning("Picture setting: an upload did not arrive as base64")
        {:noreply, assign(socket, error: "The image could not be read.", proposed_src: nil)}
    end
  end

  def handle_event("image_refused", %{"reason" => reason}, socket) do
    Logger.warning("Picture setting: the browser refused a file: #{reason}")
    {:noreply, assign(socket, error: reason, proposed_src: nil)}
  end

  def handle_event("save", _params, socket) do
    %{record: record, actor: actor, draft: draft} = socket.assigns

    case Pictures.set(record, actor, draft) do
      {:ok, saved} ->
        send(self(), {:picture_saved, saved})
        {:noreply, assign(socket, record: saved, open: false, error: nil)}

      {:error, error} ->
        Logger.error(
          "Picture setting: saving the picture of #{record.id} failed: #{inspect(error)}"
        )

        {:noreply, assign(socket, error: "The picture could not be saved: #{message(error)}")}
    end
  end

  defp put(socket, key, value),
    do: assign(socket, draft: Map.put(socket.assigns.draft, key, value), error: nil)

  defp draft(record) do
    %{
      "kind" => to_string(Map.get(record, :picture_kind) || :initials),
      "letters" => Map.get(record, :picture_letters) || "",
      "icon" => to_string(Map.get(record, :picture_icon) || :database),
      "colour" => to_string(Map.get(record, :picture_colour) || ""),
      "image" => nil,
      "src" => nil
    }
  end

  # The picture the draft would make, for the preview.
  defp preview(record, draft) do
    system? = match?(%ExternalSystem{}, record)

    base =
      record
      |> Map.from_struct()
      |> Map.merge(%{
        picture_kind: atom(draft["kind"], kinds(record)),
        picture_letters: if(system?, do: blank(draft["letters"])),
        picture_icon: atom(draft["icon"], Avatar.icons()),
        picture_colour: atom(draft["colour"], Avatar.colours())
      })

    picture = Avatar.of(base, shape: if(system?, do: :square, else: :round))

    if draft["kind"] == "image" and draft["src"],
      do: %{picture | kind: :image, src: draft["src"]},
      else: picture
  end

  defp owner(%ExternalSystem{}), do: :system
  defp owner(_person), do: :person

  defp kinds(%ExternalSystem{}), do: Avatar.system_kinds()
  defp kinds(_person), do: Avatar.person_kinds()

  defp kind_label(:initials), do: "Initials"
  defp kind_label(:icon), do: "Icon"
  defp kind_label(:image), do: "Image"

  defp atom(value, allowed), do: Enum.find(allowed, &(Atom.to_string(&1) == value))

  defp blank(""), do: nil
  defp blank(value), do: value

  defp message(%{errors: [%{message: message} | _]}) when is_binary(message), do: message
  defp message(_error), do: "try again"

  @impl true
  def render(assigns) do
    system? = match?(%ExternalSystem{}, assigns.record)
    picture = preview(assigns.record, assigns.draft)

    current_image =
      cond do
        assigns.draft["src"] ->
          %{picture | kind: :image, src: assigns.draft["src"]}

        assigns.record.picture_digest ->
          %{
            Avatar.of(assigns.record)
            | kind: :image,
              src:
                Avatar.src(
                  assigns.record,
                  if(system?, do: :square, else: :round),
                  assigns.record.picture_digest
                )
          }

        true ->
          nil
      end

    assigns =
      assign(assigns,
        system?: system?,
        picture: picture,
        current_image: current_image,
        kind: assigns.draft["kind"],
        limit:
          div(if(system?, do: PictureFile.system_limit(), else: PictureFile.person_limit()), 1024)
      )

    ~H"""
    <div id={@id}>
      <.alternera_modal
        :if={@open}
        id={"#{@id}-modal"}
        show
        size="2xl"
        title={"Picture of #{@record.name}"}
        on_cancel="close"
        on_cancel_target={@myself}
      >
        <:body>
          <.callout :if={@from_assistant} id={"#{@id}-assistant"} kind={:info} class="mb-4">
            <:title>The assistant prepared this picture</:title>
            <p class="text-sm">
              {if @proposed_src && @kind == "image",
                do: "Your browser is cropping the image you attached to a square. ",
                else: ""}Check it, then save; nothing is saved until you do.
            </p>
          </.callout>
          <p class="alternera-page-note mb-4">
            {if @system?,
              do:
                "Pick an icon, upload an image, or keep the initials. The colour is the background for an icon or initials.",
              else: "A photo, or initials on a colour."}
          </p>
          <.callout :if={@error} id={"#{@id}-error"} kind={:error} class="mb-4">{@error}</.callout>
          <div class="alternera-pic-set">
            <div class="alternera-pic-set-preview" id={"#{@id}-preview"}>
              <.alternera_avatar picture={@picture} size="xl" />
              <div class="alternera-pic-set-sizes">
                <.alternera_avatar picture={@picture} size="md" />
                <.alternera_avatar picture={@picture} size="sm" />
                <.alternera_avatar picture={@picture} size="xs" class="m-0" />
              </div>
              <small>
                {if @system?,
                  do: "as it shows on the page, in a drawing and in a list",
                  else: "on the person page, a message, and a drawing"}
              </small>
            </div>
            <div>
              <div class="alternera-segmented" role="radiogroup" aria-label="What the picture is">
                <button
                  :for={kind <- kinds(@record)}
                  type="button"
                  role="radio"
                  id={"#{@id}-kind-#{kind}"}
                  class="alternera-segment px-3"
                  aria-checked={to_string(@kind == Atom.to_string(kind))}
                  phx-click="kind"
                  phx-value-kind={kind}
                  phx-target={@myself}
                >
                  {if not @system? and kind == :image, do: "Photo", else: kind_label(kind)}
                </button>
              </div>

              <div :if={@kind == "icon"}>
                <div class="alternera-pic-set-label" id={"#{@id}-icons-label"}>Icon</div>
                <div
                  class="alternera-pic-set-icons"
                  role="radiogroup"
                  aria-labelledby={"#{@id}-icons-label"}
                >
                  <button
                    :for={icon <- Avatar.icons()}
                    type="button"
                    role="radio"
                    id={"#{@id}-icon-#{icon}"}
                    class="alternera-pic-set-icon"
                    aria-checked={to_string(@draft["icon"] == Atom.to_string(icon))}
                    aria-label={AvatarComponent.icon_label(icon)}
                    title={AvatarComponent.icon_label(icon)}
                    phx-click="icon"
                    phx-value-icon={icon}
                    phx-target={@myself}
                  >
                    <svg
                      viewBox="0 0 24 24"
                      fill="none"
                      stroke="currentColor"
                      stroke-width="1.8"
                      stroke-linecap="round"
                      stroke-linejoin="round"
                      aria-hidden="true"
                    >
                      {AvatarComponent.icon_markup(icon)}
                    </svg>
                  </button>
                </div>
              </div>

              <form
                :if={@system? and @kind == "initials"}
                id={"#{@id}-letters-form"}
                phx-change="letters"
                phx-submit="letters"
                phx-target={@myself}
              >
                <label class="alternera-pic-set-label block" for={"#{@id}-letters"}>Letters</label>
                <input
                  id={"#{@id}-letters"}
                  name="letters"
                  class="alternera-input-sm w-24 font-mono uppercase"
                  value={@draft["letters"]}
                  maxlength="3"
                  placeholder={Avatar.initials(@record.name)}
                  autocomplete="off"
                />
                <p class="alternera-pic-set-hint">
                  Up to three letters. Left empty, the first letters of the name.
                </p>
              </form>

              <div :if={@kind in ["initials", "icon"]}>
                <div class="alternera-pic-set-label" id={"#{@id}-colours-label"}>Colour</div>
                <div
                  class="alternera-pic-set-swatches"
                  role="radiogroup"
                  aria-labelledby={"#{@id}-colours-label"}
                >
                  <button
                    :for={colour <- Avatar.colours()}
                    type="button"
                    role="radio"
                    id={"#{@id}-colour-#{colour}"}
                    class="alternera-pic-set-swatch"
                    data-tint={colour}
                    aria-checked={to_string(@picture.colour == colour)}
                    aria-label={colour |> Atom.to_string() |> String.capitalize()}
                    title={colour |> Atom.to_string() |> String.capitalize()}
                    phx-click="colour"
                    phx-value-colour={colour}
                    phx-target={@myself}
                  >
                    Aa
                  </button>
                </div>
                <p class="alternera-pic-set-hint">
                  Every colour keeps its letters{if @system?, do: " or icon"} readable in light and dark. {if @draft[
                                                                                                                "colour"
                                                                                                              ] ==
                                                                                                                "",
                                                                                                              do:
                                                                                                                "This one follows from the name; pick one to keep it.",
                                                                                                              else:
                                                                                                                "Without a choice, the colour follows from the name."}
                </p>
              </div>

              <div :if={@kind == "image"}>
                <div class="alternera-pic-set-label">{if @system?, do: "Image", else: "Photo"}</div>
                <div
                  id={"#{@id}-drop"}
                  class="alternera-pic-set-drop"
                  phx-hook="PictureSetting"
                  phx-target={@myself}
                  data-owner={if @system?, do: "system", else: "person"}
                  data-limit={@limit * 1024}
                  data-proposed-src={@proposed_src}
                >
                  <.alternera_avatar :if={@current_image} picture={@current_image} size="md" />
                  <div>
                    <b>Drop {if @system?, do: "an image", else: "a photo"} here</b>
                    or
                    <label class="alternera-link-btn cursor-pointer">
                      choose a file<input
                        type="file"
                        class="sr-only"
                        id={"#{@id}-file"}
                        accept={
                          if @system?,
                            do: "image/png,image/jpeg,image/svg+xml",
                            else: "image/png,image/jpeg"
                        }
                      />
                    </label>
                    <br />
                    {if @system?,
                      do:
                        "PNG, JPG or SVG, up to #{@limit} KB. A PNG or JPG is cropped to a square; an SVG is fitted into one and cleaned of scripts.",
                      else:
                        "PNG or JPG, up to #{div(@limit, 1024)} MB. It is cropped to a circle and stored small (256 px)."}
                  </div>
                </div>
                <p :if={@system?} class="alternera-pic-set-hint">
                  A logo of a product you run is fine here; it stays inside this installation.
                </p>
              </div>
            </div>
          </div>
        </:body>
        <:actions>
          <.alternera_button
            :if={@kind != "initials" or @draft["letters"] != "" or @draft["colour"] != ""}
            id={"#{@id}-reset"}
            variant="danger-outline"
            size="sm"
            phx-click="reset"
            phx-target={@myself}
          >
            Back to initials
          </.alternera_button>
          <.alternera_button variant="secondary" phx-click="close" phx-target={@myself}>
            Cancel
          </.alternera_button>
          <.alternera_button
            id={"#{@id}-save"}
            variant="primary"
            disabled={@proposed_src != nil and @kind == "image"}
            phx-click="save"
            phx-target={@myself}
          >
            Save
          </.alternera_button>
        </:actions>
      </.alternera_modal>
    </div>
    """
  end
end
