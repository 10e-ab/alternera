defmodule AlterneraProxyWeb.UserDocs.PluginPages do
  @moduledoc """
  The pages plugins bring to the user guide. A plugin declares its page with
  `use AlterneraProxy.Plugin, docs: "…"`, which embeds the Markdown in the
  plugin's module (`user_doc/0`), so a plugin from another Mix project is
  documented the same way as a built-in one.

  A page is a written page: the same front matter and the same rules, with
  `section: Plugins` required, and the slug `plugin-<id>`. A plugin with a
  `feature:` gates its page with that feature; a page cannot say otherwise.
  """

  alias AlterneraProxyWeb.UserDocs.{Builder, Page}

  @section "Plugins"

  @doc "The slug of `plugin`'s page."
  @spec slug(module()) :: String.t()
  def slug(plugin), do: "plugin-" <> plugin.__plugin__().id

  @doc "Whether `plugin` brings a page."
  @spec page?(module()) :: boolean()
  def page?(plugin), do: is_binary(plugin.user_doc())

  @doc "The pages of those of `plugins` that bring one."
  @spec pages([module()]) :: [Page.t()]
  def pages(plugins), do: plugins |> Enum.filter(&page?/1) |> Enum.map(&page/1)

  @doc """
  The page of `plugin`. Raises on a page outside the Plugins section or one
  that names its own `licensed` gate.
  """
  @spec page(module()) :: Page.t()
  def page(plugin) do
    markdown = plugin.user_doc()

    if Regex.match?(~r/\A---\n(?:(?!---\n).*\n)*?licensed:/, markdown) do
      raise ArgumentError,
            "plugin page #{slug(plugin)}: the plugin's feature gates it, " <>
              "so the page cannot name `licensed`"
    end

    page = Builder.build_plugin_page(slug(plugin), gated(markdown, plugin))

    if page.section != @section do
      raise ArgumentError, "plugin page #{page.slug}: section must be #{inspect(@section)}"
    end

    page
  end

  defp gated(markdown, plugin) do
    case plugin.__plugin__().feature do
      nil -> markdown
      feature -> String.replace(markdown, "---\n", "---\nlicensed: #{feature}\n", global: false)
    end
  end
end
