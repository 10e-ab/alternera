defmodule AlterneraProxyWeb.UserDocsPluginPagesTest do
  @moduledoc """
  A plugin's page reaches the guide through `use AlterneraProxy.Plugin,
  docs: …`, whichever project the plugin lives in, and every shipped plugin
  has one or is listed in `Coverage.plugins_without_page/0`.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.StepKinds
  alias AlterneraProxyWeb.UserDocs
  alias AlterneraProxyWeb.UserDocs.{Coverage, PluginPages}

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
    use AlterneraProxy.Plugin, id: "outside_doc", name: "Outside", description: "Outside."
    def init(settings), do: {:ok, settings}
    def editor, do: __MODULE__
    def describe(_settings), do: "outside"
    def call(_inputs, _opts, _context), do: {:ok, []}
    def user_doc, do: AlterneraProxyWeb.UserDocsPluginPagesTest.page()
  end

  defmodule Gated do
    use AlterneraProxy.Plugin,
      id: "gated_doc",
      name: "Gated",
      description: "Gated.",
      feature: :auth_profiles

    def init(settings), do: {:ok, settings}
    def editor, do: __MODULE__
    def describe(_settings), do: "gated"
    def call(_inputs, _opts, _context), do: {:ok, []}
    def user_doc, do: AlterneraProxyWeb.UserDocsPluginPagesTest.page()
  end

  defmodule GatedCrlf do
    use AlterneraProxy.Plugin,
      id: "gated_crlf_doc",
      name: "Gated CRLF",
      description: "Gated.",
      feature: :auth_profiles

    def init(settings), do: {:ok, settings}
    def editor, do: __MODULE__
    def describe(_settings), do: "gated"
    def call(_inputs, _opts, _context), do: {:ok, []}

    def user_doc,
      do: String.replace(AlterneraProxyWeb.UserDocsPluginPagesTest.page(), "\n", "\r\n")
  end

  defmodule GatedSpaced do
    use AlterneraProxy.Plugin,
      id: "gated_spaced_doc",
      name: "Gated spaced",
      description: "Gated.",
      feature: :auth_profiles

    def init(settings), do: {:ok, settings}
    def editor, do: __MODULE__
    def describe(_settings), do: "gated"
    def call(_inputs, _opts, _context), do: {:ok, []}

    def user_doc,
      do:
        String.replace(AlterneraProxyWeb.UserDocsPluginPagesTest.page(), "---\n", "--- \n",
          global: false
        )
  end

  defmodule GatedOtherwise do
    use AlterneraProxy.Plugin,
      id: "gated_otherwise_doc",
      name: "Gated otherwise",
      description: "Gated.",
      feature: :auth_profiles

    def init(settings), do: {:ok, settings}
    def editor, do: __MODULE__
    def describe(_settings), do: "gated"
    def call(_inputs, _opts, _context), do: {:ok, []}

    def user_doc do
      String.replace(
        AlterneraProxyWeb.UserDocsPluginPagesTest.page(),
        "verified:",
        "licensed: variables\nverified:"
      )
    end
  end

  defmodule Misfiled do
    use AlterneraProxy.Plugin, id: "misfiled_doc", name: "Misfiled", description: "Misfiled."
    def init(settings), do: {:ok, settings}
    def editor, do: __MODULE__
    def describe(_settings), do: "misfiled"
    def call(_inputs, _opts, _context), do: {:ok, []}

    def user_doc,
      do:
        String.replace(
          AlterneraProxyWeb.UserDocsPluginPagesTest.page(),
          "Pipeline plugins",
          "Basics"
        )
  end

  defmodule SelfGated do
    use AlterneraProxy.Plugin, id: "self_gated_doc", name: "Self", description: "Self."
    def init(settings), do: {:ok, settings}
    def editor, do: __MODULE__
    def describe(_settings), do: "self"
    def call(_inputs, _opts, _context), do: {:ok, []}

    def user_doc do
      String.replace(
        AlterneraProxyWeb.UserDocsPluginPagesTest.page(),
        "verified:",
        "licensed: auth_profiles\nverified:"
      )
    end
  end

  defmodule Mentions do
    use AlterneraProxy.Plugin, id: "mentions_doc", name: "Mentions", description: "Mentions."
    def init(settings), do: {:ok, settings}
    def editor, do: __MODULE__
    def describe(_settings), do: "mentions"
    def call(_inputs, _opts, _context), do: {:ok, []}
    def user_doc, do: AlterneraProxyWeb.UserDocsPluginPagesTest.page() <> "\nlicensed: text\n"
  end

  defmodule Silent do
    use AlterneraProxy.Plugin, id: "silent_doc", name: "Silent", description: "Silent."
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

  test "a plugin with a feature gates its page" do
    assert PluginPages.page(Gated).licensed == :auth_profiles
  end

  test "a gated plugin's page with Windows line endings stays gated" do
    assert PluginPages.page(GatedCrlf).licensed == :auth_profiles
  end

  test "a gated page the gate cannot be put on is refused" do
    assert_raise ArgumentError, ~r/cannot name `licensed`/, fn ->
      PluginPages.page(GatedSpaced)
    end
  end

  test "a page that names its own gate is refused" do
    assert_raise ArgumentError, ~r/cannot name `licensed`/, fn ->
      PluginPages.page(SelfGated)
    end
  end

  test "a gated plugin's feature outranks a gate its page names" do
    assert PluginPages.page(GatedOtherwise).licensed == :auth_profiles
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

  # Experimental, so the guide does not serve it until it ships; built here
  # so it stays valid meanwhile.
  test "the Camel plugin's page builds" do
    page = PluginPages.page(AlterneraProxy.Plugins.Camel)

    assert page.slug == "plugin-camel"
    assert page.section == "Pipeline plugins"
    assert page.title == "Camel"
    refute match?({:ok, _}, UserDocs.fetch("plugin-camel"))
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
