defmodule ReactiveProxyWeb.CoreComponents do
  @moduledoc """
  Provides core UI components.

  At first glance, this module may seem daunting, but its goal is to provide
  core building blocks for your application, such as tables, forms, and
  inputs. The components consist mostly of markup and are well-documented
  with doc strings and declarative assigns. You may customize and style
  them in any way you want, based on your application growth and needs.

  The foundation for styling is Tailwind CSS, a utility-first CSS framework.
  Form inputs are `ReactiveProxyWeb.Components.InputField`'s `<.input>`,
  styled by the `rp-input` classes in `assets/css/app.css`. Here are useful
  references:

    * [Tailwind CSS](https://tailwindcss.com) - the foundational framework
      we build on. You will use it for layout, sizing, flexbox, grid, and
      spacing.

    * [Heroicons](https://heroicons.com) - see `icon/1` for usage.

    * [Phoenix.Component](https://hexdocs.pm/phoenix_live_view/Phoenix.Component.html) -
      the component system used by Phoenix. Some components, such as `<.link>`
      and `<.form>`, are defined there.

  """
  use Phoenix.Component
  use Gettext, backend: ReactiveProxyWeb.Gettext
  require Logger
  import ReactiveProxyWeb.Components.Callout, only: [callout: 1]

  alias Phoenix.LiveView.JS

  @doc """
  Renders a [Heroicon](https://heroicons.com).

  Heroicons come in three styles – outline, solid, and mini.
  By default, the outline style is used, but solid and mini may
  be applied by using the `-solid` and `-mini` suffix.

  You can customize the size and colors of the icons by setting
  width, height, and background color classes.

  Icons are extracted from the `deps/heroicons` directory and bundled within
  your compiled app.css by the plugin in `assets/vendor/heroicons.js`.

  ## Examples

      <.icon name="hero-x-mark" />
      <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
  """
  attr :name, :string, required: true
  attr :class, :string, default: "size-4"

  def icon(%{name: "hero-" <> _} = assigns) do
    ~H"""
    <span class={[@name, @class]} />
    """
  end

  @doc """
  Warns that the current tenant has **no active MITM CA**, so its HTTPS traffic
  is 100% passthrough — not intercepted, recorded, or modified.

  Renders nothing when the tenant has an active CA. `active_ca?` must be resolved
  by the caller from an **authoritative DB read** (not the settings cache, which
  only converges cross-node after ~60s), so the banner flips the instant a cert
  is activated/deactivated.

  ## Examples

      <.no_active_ca_banner active_ca?={Enum.any?(@all_certificates, & &1.active)} />
      <.no_active_ca_banner active_ca?={@tenant_has_active_ca} />
  """
  attr :active_ca?, :boolean, required: true
  attr :class, :string, default: nil

  def no_active_ca_banner(assigns) do
    ~H"""
    <.callout :if={not @active_ca?} kind={:warning} class={@class} role="alert">
      <:title>No active CA — HTTPS is 100% passthrough</:title>
      This tenant has no active CA certificate, so all HTTPS traffic is tunneled through
      untouched — it is not intercepted, recorded, or modified.
    </.callout>
    """
  end

  ## JS Commands

  def show(js \\ %JS{}, selector) do
    JS.show(js,
      to: selector,
      time: 300,
      transition:
        {"transition-all ease-out duration-300",
         "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95",
         "opacity-100 translate-y-0 sm:scale-100"}
    )
  end

  def hide(js \\ %JS{}, selector) do
    JS.hide(js,
      to: selector,
      time: 200,
      transition:
        {"transition-all ease-in duration-200", "opacity-100 translate-y-0 sm:scale-100",
         "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95"}
    )
  end

  @doc """
  Formats an integer with thousand separators.

  ## Examples

      iex> format_integer(44156)
      "44,156"

      iex> format_integer(500)
      "500"

      iex> format_integer(-1234)
      "-1,234"

      iex> format_integer(nil)
      ""

      iex> format_integer(:loading)
      "…"
  """
  @integer_format_regex ~r/(\d{3})(?=\d)/

  def format_integer(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(@integer_format_regex, "\\1,")
    |> String.reverse()
  end

  def format_integer(nil), do: ""
  def format_integer(:loading), do: "…"

  def format_integer(n) do
    Logger.warning("format_integer/1 received unexpected value: #{inspect(n)}")
    ""
  end

  @doc """
  Formats a byte count for display (`512 B`, `1.5 KB`, `2.3 MB`); see
  `ReactiveProxyWeb.ProxyMonitor.Shared.FormatHelpers.format_bytes/2`, the
  one byte formatter the UI uses.
  """
  defdelegate format_bytes(bytes), to: ReactiveProxyWeb.ProxyMonitor.Shared.FormatHelpers

  @doc """
  The badge marking a notification whose condition recovered.

  Recovery keeps the row as history rather than deleting it, so every list
  that shows notifications has to distinguish "still happening" from "came
  back on its own". Both surfaces that do — the installation list in
  `/admin` and a tenant's own list — render this, and they must not drift
  apart: the badge is the only thing telling an operator that a warning they
  are looking at no longer needs acting on.
  """
  attr :id, :string, default: nil
  attr :resolved_at, :any, required: true

  def recovered_badge(assigns) do
    ~H"""
    <span
      :if={@resolved_at}
      id={@id}
      class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-emerald-100 text-emerald-700 dark:bg-emerald-900/30 dark:text-emerald-400"
    >
      <.icon name="hero-arrow-uturn-left" class="w-3 h-3 mr-1" /> Recovered
    </span>
    """
  end
end
