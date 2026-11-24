defmodule AlterneraProxy.Resource.UIDeclarationsTest do
  @moduledoc """
  The `ui` section of a resource and the `alternera_ui` section of a domain
  (`Info.ui/1`, `Info.package_ui/1`), and contract rule 10, which refuses a
  `ui` section naming what does not exist.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias AlterneraProxy.Resource.Info

  @domain AlterneraProxy.Resource.Sample

  defp source(name, ui, opts) do
    """
    defmodule AlterneraProxy.Resource.UIDecl.#{name} do
      use AlterneraProxy.Resource,
        domain: #{inspect(@domain)},
        id: "#{Macro.underscore(name)}",
        table: "#{Macro.underscore(name)}s",
        validate_domain_inclusion?: false

      alternera_resource do
        label "UI"
        list_fields [:code]
        #{Keyword.get(opts, :section, "")}
        ui do
      #{ui}
        end
      end

      attributes do
        uuid_primary_key :id
        attribute :code, :string, allow_nil?: false, public?: true
        attribute :active, :boolean, public?: true, default: true
      end

      identities do
        identity :code, [:code]
      end

      actions do
        defaults [:read, :destroy, create: :*, update: :*]

        update :deactivate do
          accept []
          change set_attribute(:active, false)
        end

        action :refresh, :integer do
          run fn _input, _ctx -> {:ok, 1} end
        end
      end
    end
    """
  end

  defp compile!(name, ui, opts \\ []) do
    {_modules, _warnings} =
      with_io(:stderr, fn -> Code.compile_string(source(name, ui, opts)) end)

    Module.concat(AlterneraProxy.Resource.UIDecl, name)
  end

  defp compile_error(name, ui, opts \\ []) do
    {error, _warnings} =
      with_io(:stderr, fn ->
        assert_raise Spark.Error.DslError, fn -> Code.compile_string(source(name, ui, opts)) end
      end)

    Exception.message(error)
  end

  test "Info.ui/1 reads every kind" do
    module =
      compile!("Full", """
          screen My.Screen
          form My.Form
          cell :code, My.CodeCell
          field :active, My.ActiveField
          panel :usage, "Used by", My.Usage, description: "Where it is used."
          action :deactivate, "Deactivate", run: :deactivate, icon: "hero-pause",
            confirm: "Sure?", description: "Stops lookups."
          action :refresh, "Refresh", on: :resource, run: :refresh, description: "Fetches."
          action :notify, "Notify" do
            on :selection
            handler My.Handler
            description "Tells."
            argument :note, :string, label: "Note", allow_nil?: false
          end
          view :board, "Board", My.Board, icon: "hero-squares-2x2", description: "A board.", limit: 100
          workbench_item :compare, "Compare", My.Compare, description: "Two side by side."
      """)

    ui = Info.ui(module)
    assert ui.screen == My.Screen
    assert Info.screen(module) == My.Screen
    assert ui.form == My.Form
    assert ui.cells == %{code: My.CodeCell}
    assert ui.fields == %{active: My.ActiveField}
    assert [%{id: :usage, label: "Used by", module: My.Usage}] = ui.panels
    assert [%{id: :board, limit: 100, icon: "hero-squares-2x2"}] = ui.views
    assert [%{id: :compare, kind: :workbench_item}] = ui.workbench_items

    assert [deactivate, refresh, notify] = ui.actions
    assert %{on: :record, run: :deactivate, read_only: false, confirm: "Sure?"} = deactivate
    assert %{on: :resource, run: :refresh} = refresh

    assert %{on: :selection, handler: My.Handler, arguments: [%{name: :note, allow_nil?: false}]} =
             notify
  end

  test "a resource without a ui section has an empty one" do
    ui = Info.ui(AlterneraProxy.Resource.Sample.Thing)
    assert %{screen: nil, form: nil, cells: %{}, actions: [], views: []} = ui
  end

  test "a package's pages and Workbench items" do
    source = """
    defmodule AlterneraProxy.Resource.UIDecl.Package do
      use AlterneraProxy.Resource.Domain, id: "uidecl_package"

      alternera_ui do
        page :overview, "Overview", My.Overview, description: "All of it."
        workbench_item :converter, "Converter", My.Converter, description: "Converts."
      end
    end
    """

    with_io(:stderr, fn -> Code.compile_string(source) end)
    module = AlterneraProxy.Resource.UIDecl.Package

    assert %{
             pages: [%{id: :overview, kind: :page, module: My.Overview}],
             workbench_items: [%{id: :converter, kind: :workbench_item}]
           } = Info.package_ui(module)
  end

  test "rule 10: a cell or field naming no public attribute" do
    message = compile_error("BadCell", "cell :secret, My.Cell\nfield :nope, My.Field")
    assert message =~ "rule 10 (ui)"
    assert message =~ "cell :secret is not a public attribute"
    assert message =~ "field :nope is not a public attribute"
  end

  test "rule 10: an action with neither or both of run and handler" do
    message =
      compile_error("BadAction", """
          action :a, "A", description: "x"
          action :b, "B", run: :deactivate, handler: My.H, description: "x"
      """)

    assert message =~ "action :a needs run:"
    assert message =~ "action :b gives both run: and handler:"
  end

  test "rule 10: an action running an Ash action of the wrong type, or none" do
    message =
      compile_error("BadRun", """
          action :a, "A", on: :resource, run: :deactivate, description: "x"
          action :b, "B", run: :refresh, description: "x"
          action :c, "C", run: :missing, description: "x"
      """)

    assert message =~ "action :a on :resource runs :deactivate, a update action"
    assert message =~ "action :b on :record runs :refresh, a action action"
    assert message =~ "action :c runs :missing, which is not an action"
  end

  test "rule 10: a run action that declares arguments" do
    message =
      compile_error("BadArgs", """
          action :a, "A" do
            run :deactivate
            description "x"
            argument :note, :string
          end
      """)

    assert message =~ "runs :deactivate and declares arguments"
  end

  test "rule 10: a run action marked read_only" do
    message =
      compile_error("ReadOnlyRun", """
          action :a, "A", run: :deactivate, read_only: true, description: "x"
      """)

    assert message =~ "action :a runs :deactivate and is read_only; only a handler can be"
  end

  test "rule 10: an id declared twice" do
    message =
      compile_error("Twice", """
          view :a, "A", My.A, description: "x"
          view :a, "B", My.B, description: "x"
      """)

    assert message =~ "view :a is declared twice" or message =~ "unique"
  end

  test "rule 10: a view named after the Resources page's own" do
    message =
      compile_error("ReservedView", """
          view :tree, "Org chart", My.A, description: "x"
      """)

    assert message =~ "view :tree is the Resources page's own"
  end

  test "rule 10: a screen set in two places" do
    message = compile_error("TwoScreens", "screen My.A", section: "screen My.B")
    assert message =~ "screen is set both in ui and in alternera_resource"
  end
end
