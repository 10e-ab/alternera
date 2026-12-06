defmodule AlterneraWeb.UserDocs.PluginPages do
  @moduledoc """
  The pages plugins bring to the user guide. A plugin declares its page with
  `use Alternera.Plugin, docs: "…"`, which embeds the Markdown in the
  plugin's module (`user_doc/0`), so a plugin from another Mix project is
  documented the same way as a built-in one.

  A page is a written page: the same front matter and the same rules, with
  `section: Pipeline plugins` required, and the slug `plugin-<id>`. A plugin
  carries no licence gate, so neither does its page: it cannot name
  `licensed`.
  """

  alias Alternera.Pipelines.StepKinds
  alias AlterneraWeb.UserDocs.{Builder, Page}

  @section "Pipeline plugins"

  @doc "The slug of `plugin`'s page."
  @spec slug(module()) :: String.t()
  def slug(plugin), do: "plugin-" <> StepKinds.meta(plugin).id

  @doc "Whether `plugin` brings a page."
  @spec page?(module()) :: boolean()
  def page?(plugin), do: is_binary(plugin.user_doc())

  @doc "The pages of those of `plugins` that bring one."
  @spec pages([module()]) :: [Page.t()]
  def pages(plugins), do: plugins |> Enum.filter(&page?/1) |> Enum.map(&page/1)

  @doc """
  The page of `plugin`. Raises on a page outside the Pipeline plugins section, or one
  that names `licensed`: the check is on the built page, so no spelling of
  the front matter gets around it.
  """
  @spec page(module()) :: Page.t()
  def page(plugin) do
    markdown = String.replace(plugin.user_doc(), "\r\n", "\n")

    page = %{
      Builder.build_plugin_page(slug(plugin), markdown)
      | external: Page.external_module?(plugin)
    }

    if page.section != @section do
      raise ArgumentError, "plugin page #{page.slug}: section must be #{inspect(@section)}"
    end

    if page.licensed != nil do
      raise ArgumentError,
            "plugin page #{page.slug}: a plugin carries no licence gate, " <>
              "so its page cannot name `licensed`"
    end

    page
  end
end
