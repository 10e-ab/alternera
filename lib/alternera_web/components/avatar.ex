defmodule AlterneraWeb.Components.Avatar do
  @moduledoc """
  The picture of a system or a person (`Alternera.Landscape.Avatar`),
  wherever one is named: lists, record pages, requests, alerts,
  conversations, tasks and the guest view. A system's is a rounded square,
  a person's round, so the two never mix up.

    * `alternera_avatar/1`: the picture as HTML, in five sizes.
    * `svg_avatar/1`: the same picture inside a generated drawing
      (`AlterneraWeb.Components.Picture`), whose export embeds the image.
    * `icon_markup/1`: an icon's SVG paths, for the picker.

  Initials and icons sit on one of eight tints, a light and a dark pair
  each (`--alternera-tint-*` in `app.css`). A tint means nothing.
  """

  use Phoenix.Component

  alias Alternera.Landscape.Avatar

  # 24 x 24 stroke icons, drawn in currentColor; generic, no brands.
  @icons %{
    database:
      ~s(<ellipse cx="12" cy="5.5" rx="7" ry="2.8"/><path d="M5 5.5v13c0 1.5 3.1 2.8 7 2.8s7-1.3 7-2.8v-13M5 12c0 1.5 3.1 2.8 7 2.8s7-1.3 7-2.8"/>),
    cart:
      ~s(<path d="M3 4h2.5l2.2 10.5h10.6L20.5 7H7"/><circle cx="9.5" cy="19" r="1.4"/><circle cx="17" cy="19" r="1.4"/>),
    bank: ~s(<path d="M3 9.5 12 4l9 5.5M5 10v8M9.7 10v8M14.3 10v8M19 10v8M3.5 20.5h17"/>),
    truck:
      ~s(<path d="M2.5 6.5h11v9h-11zM13.5 10h4l3 3v2.5h-7"/><circle cx="6.5" cy="17.5" r="1.7"/><circle cx="17" cy="17.5" r="1.7"/>),
    mail: ~s(<rect x="3" y="5.5" width="18" height="13" rx="2"/><path d="m3.5 7 8.5 6 8.5-6"/>),
    server:
      ~s(<rect x="4" y="4" width="16" height="6.5" rx="1.5"/><rect x="4" y="13.5" width="16" height="6.5" rx="1.5"/><path d="M7.5 7.2h.01M7.5 16.7h.01"/>),
    cloud:
      ~s(<path d="M7 18.5h10.5a4 4 0 0 0 .4-8 5.5 5.5 0 0 0-10.6 1.2A3.4 3.4 0 0 0 7 18.5z"/>),
    document: ~s(<path d="M6.5 3h8l4 4v14h-12zM14.5 3v4h4M9 12h6M9 15.5h6"/>),
    chart: ~s(<path d="M4 20V4M4 20h16M8 16v-4M12 16V8M16 16v-6"/>),
    lock:
      ~s(<rect x="5" y="10.5" width="14" height="10" rx="2"/><path d="M8 10.5V7.5a4 4 0 0 1 8 0v3"/>),
    globe:
      ~s(<circle cx="12" cy="12" r="8.5"/><path d="M3.5 12h17M12 3.5c2.6 2.6 2.6 14.4 0 17M12 3.5c-2.6 2.6-2.6 14.4 0 17"/>),
    factory: ~s(<path d="M3 20.5V10l5 3V10l5 3V6h4v14.5zM3 20.5h18"/>),
    users:
      ~s(<circle cx="9" cy="8.5" r="3"/><path d="M3.5 19c.6-3.2 2.8-5 5.5-5s4.9 1.8 5.5 5"/><circle cx="17" cy="9.5" r="2.3"/><path d="M16 14.2c2.4-.2 4 1.4 4.5 4.3"/>),
    box: ~s(<path d="m12 3 8 4.5v9L12 21l-8-4.5v-9zM4 7.5l8 4.5 8-4.5M12 12v9"/>),
    calendar:
      ~s(<rect x="4" y="5.5" width="16" height="14.5" rx="2"/><path d="M4 10h16M8.5 3.5v4M15.5 3.5v4"/>),
    card: ~s(<rect x="3" y="6" width="18" height="12.5" rx="2"/><path d="M3 10h18M6.5 15h3"/>),
    gear:
      ~s(<circle cx="12" cy="12" r="3"/><path d="M12 3v2.5M12 18.5V21M3 12h2.5M18.5 12H21M5.6 5.6l1.8 1.8M16.6 16.6l1.8 1.8M5.6 18.4l1.8-1.8M16.6 7.4l1.8-1.8"/>),
    phone: ~s(<rect x="7" y="3" width="10" height="18" rx="2"/><path d="M11 18h2"/>),
    key: ~s(<circle cx="8" cy="14" r="4"/><path d="m11 11 8.5-8.5M16 6l2.5 2.5M14 8l2 2"/>),
    bell: ~s(<path d="M6 16.5V11a6 6 0 0 1 12 0v5.5l1.5 1.5h-15zM10 20.5h4"/>)
  }

  if Enum.sort(Map.keys(@icons)) != Enum.sort(Avatar.icons()),
    do: raise("the icons drawn here and Landscape.Avatar.icons/0 differ")

  @doc "An icon's SVG paths (trusted, fixed markup), for a 24 x 24 viewBox."
  @spec icon_markup(atom()) :: Phoenix.HTML.safe()
  def icon_markup(name), do: Phoenix.HTML.raw(Map.get(@icons, name, ""))

  @doc "What an icon is called on screen."
  @spec icon_label(atom()) :: String.t()
  def icon_label(name), do: name |> Atom.to_string() |> String.capitalize()

  @doc """
  The picture of `for` (a system, a person, or a map with `:name` and the
  `picture_*` keys) or of a ready `picture` (`Landscape.Avatar.of/2`).
  Without either, `text` is drawn grey (`"AI"` for the assistant, `"?"`
  for someone unknown).

  Sizes: `xs` 20 px (inline beside a name), `sm` 28, `md` 40, `lg` 56,
  `xl` 96. The picture is hidden from screen readers unless `label` is
  given, since a name stands beside it.
  """
  attr :for, :map, default: nil
  attr :picture, :map, default: nil
  attr :shape, :atom, default: nil, values: [nil, :square, :round]
  attr :text, :string, default: "?"
  attr :size, :string, default: "xs", values: ~w(xs sm md lg xl)
  attr :label, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global

  def alternera_avatar(assigns) do
    picture =
      cond do
        assigns.picture -> assigns.picture
        assigns.for && assigns.shape -> Avatar.of(assigns.for, shape: assigns.shape)
        assigns.for -> Avatar.of(assigns.for)
        true -> nil
      end

    assigns = assign(assigns, :p, picture)

    ~H"""
    <span
      class={["alternera-avatar", "alternera-avatar-#{@size}", @class]}
      data-shape={(@p && @p.shape) || @shape || :round}
      data-tint={@p && @p.kind != :image && @p.colour}
      data-kind={@p && @p.kind}
      role={@label && "img"}
      aria-label={@label}
      aria-hidden={is_nil(@label) && "true"}
      {@rest}
    >
      <%= cond do %>
        <% is_nil(@p) -> %>
          {@text}
        <% @p.kind == :image -> %>
          <img src={@p.src} alt="" loading="lazy" />
        <% @p.kind == :icon -> %>
          <svg
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="2"
            stroke-linecap="round"
            stroke-linejoin="round"
          >
            {icon_markup(@p.icon)}
          </svg>
        <% true -> %>
          {@p.letters}
      <% end %>
    </span>
    """
  end

  @doc """
  The picture inside a drawing's `<svg>`, at `x`, `y`, `size` px. `id`
  must be unique in the drawing (an image's clip path is named by it). An
  image is linked by its address; the `PictureExport` hook embeds it as a
  data URI when the drawing is saved, so the file stands alone.
  """
  attr :picture, :map, required: true
  attr :id, :string, required: true
  attr :x, :any, required: true
  attr :y, :any, required: true
  attr :size, :integer, required: true
  attr :class, :string, default: nil

  def svg_avatar(assigns) do
    p = assigns.picture
    round? = p.shape == :round
    r = if round?, do: assigns.size / 2, else: round(assigns.size * 0.25)
    icon = assigns.size * 0.6

    assigns =
      assign(assigns,
        p: p,
        r: r,
        round?: round?,
        icon: icon,
        icon_off: (assigns.size - icon) / 2,
        font: round(assigns.size * if(round?, do: 0.42, else: 0.36))
      )

    ~H"""
    <%= if @p.kind == :image do %>
      <clipPath id={"#{@id}-clip"}>
        <rect x={@x} y={@y} width={@size} height={@size} rx={@r} />
      </clipPath>
      <image
        href={@p.src}
        x={@x}
        y={@y}
        width={@size}
        height={@size}
        clip-path={"url(##{@id}-clip)"}
        preserveAspectRatio="xMidYMid slice"
      />
      <rect
        class={["alternera-pic-frame", @class]}
        x={@x}
        y={@y}
        width={@size}
        height={@size}
        rx={@r}
      />
    <% else %>
      <rect
        class={["alternera-pic-tint", @class]}
        data-tint={@p.colour}
        x={@x}
        y={@y}
        width={@size}
        height={@size}
        rx={@r}
      />
      <svg
        :if={@p.kind == :icon}
        class="alternera-pic-tint-ink"
        data-tint={@p.colour}
        x={@x + @icon_off}
        y={@y + @icon_off}
        width={@icon}
        height={@icon}
        viewBox="0 0 24 24"
        fill="none"
        stroke-width="2"
        stroke-linecap="round"
        stroke-linejoin="round"
      >
        {icon_markup(@p.icon)}
      </svg>
      <text
        :if={@p.kind != :icon}
        class="alternera-pic-tint-t"
        data-tint={@p.colour}
        x={@x + @size / 2}
        y={@y + @size / 2 + @font * 0.36}
        text-anchor="middle"
        style={"font-size:#{@font}px"}
      >
        {@p.letters}
      </text>
    <% end %>
    """
  end
end
