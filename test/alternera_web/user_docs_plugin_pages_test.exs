defmodule AlterneraWeb.UserDocsPluginPagesTest do
  @moduledoc """
  A plugin's page reaches the guide through `use Alternera.Plugin,
  docs: …`, whichever project the plugin lives in, and every shipped plugin
  has one or is listed in `Coverage.plugins_without_page/0`.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.StepKinds
  alias AlterneraWeb.UserDocs
  alias AlterneraWeb.UserDocs.{Coverage, PluginPages}

  @page """
  ---
  title: Outside
  section: Pipeline plugins
  order: 1
  summary: A plugin from another project.
  verified: "0.1.0"
  ---

  ## Using it

  Text.
  """

  defmodule Outside do
    use Alternera.Plugin, id: "outside_doc", name: "Outside", description: "Outside."
    def init(settings), do: {:ok, settings}
    def editor, do: __MODULE__
    def describe(_settings), do: "outside"
    def call(_inputs, _opts, _context), do: {:ok, []}
    def user_doc, do: AlterneraWeb.UserDocsPluginPagesTest.page()
  end

  defmodule Misfiled do
    use Alternera.Plugin, id: "misfiled_doc", name: "Misfiled", description: "Misfiled."
    def init(settings), do: {:ok, settings}
    def editor, do: __MODULE__
    def describe(_settings), do: "misfiled"
    def call(_inputs, _opts, _context), do: {:ok, []}

    def user_doc,
      do:
        String.replace(
          AlterneraWeb.UserDocsPluginPagesTest.page(),
          "Pipeline plugins",
          "Basics"
        )
  end

  defmodule SelfGated do
    use Alternera.Plugin, id: "self_gated_doc", name: "Self", description: "Self."
    def init(settings), do: {:ok, settings}
    def editor, do: __MODULE__
    def describe(_settings), do: "self"
    def call(_inputs, _opts, _context), do: {:ok, []}

    def user_doc do
      String.replace(
        AlterneraWeb.UserDocsPluginPagesTest.page(),
        "verified:",
        "licensed: metrics\nverified:"
      )
    end
  end

  defmodule Mentions do
    use Alternera.Plugin, id: "mentions_doc", name: "Mentions", description: "Mentions."
    def init(settings), do: {:ok, settings}
    def editor, do: __MODULE__
    def describe(_settings), do: "mentions"
    def call(_inputs, _opts, _context), do: {:ok, []}
    def user_doc, do: AlterneraWeb.UserDocsPluginPagesTest.page() <> "\nlicensed: text\n"
  end

  defmodule Silent do
    use Alternera.Plugin, id: "silent_doc", name: "Silent", description: "Silent."
    def init(settings), do: {:ok, settings}
    def editor, do: __MODULE__
    def describe(_settings), do: "silent"
    def call(_inputs, _opts, _context), do: {:ok, []}
  end

  def page, do: @page

  test "a plugin outside the repository gets a page in the Pipeline plugins section" do
    page = PluginPages.page(Outside)

    assert page.slug == "plugin-outside_doc"
    assert page.section == "Pipeline plugins"
    assert page.licensed == nil
  end

  test "a page that names a gate is refused: a plugin carries none" do
    assert_raise ArgumentError, ~r/cannot name `licensed`/, fn ->
      PluginPages.page(SelfGated)
    end
  end

  test "a word licensed in the page's text is not a gate" do
    assert PluginPages.page(Mentions).licensed == nil
  end

  test "a page outside the Pipeline plugins section is refused" do
    assert_raise ArgumentError, ~r/section must be "Pipeline plugins"/, fn ->
      PluginPages.page(Misfiled)
    end
  end

  test "a plugin without a page brings none" do
    assert PluginPages.pages([Silent, Outside]) |> Enum.map(& &1.slug) == ["plugin-outside_doc"]
  end

  test "the guide serves the Script plugin's page" do
    assert {:ok, %{section: "Pipeline plugins", title: "Script"}} =
             UserDocs.fetch("plugin-script")
  end

  # Shipped, so the guide serves its page.
  test "the Camel plugin's page builds and the guide serves it" do
    page = PluginPages.page(Alternera.Plugins.Camel)

    assert page.slug == "plugin-camel"
    assert page.section == "Pipeline plugins"
    assert page.title == "Camel"
    assert {:ok, %{title: "Camel"}} = UserDocs.fetch("plugin-camel")
  end

  test "every documented plugin has a page or is listed as a core plugin" do
    missing =
      for kind <- StepKinds.documented(),
          not PluginPages.page?(kind),
          do: StepKinds.meta(kind).id

    assert Enum.sort(missing) == Enum.sort(Map.keys(Coverage.plugins_without_page()))
  end

  test "the reference links a plugin to its page" do
    {:ok, reference} = UserDocs.fetch("reference-plugins")
    assert Enum.any?(reference.chunks, &String.contains?(inspect(&1), "plugin-script"))
  end
end
