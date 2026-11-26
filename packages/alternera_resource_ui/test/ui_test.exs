defmodule AlterneraProxy.Resource.UITest do
  @moduledoc """
  The UI contract on a sample package: the declarations check, actions
  (inputs, permissions, running), and components mounted in the harness
  asking the host for what a LiveComponent cannot do itself.
  """

  # Shared sandbox: the harness LiveView and the action runner's task read
  # and write records from processes the test does not own.
  use ExUnit.Case, async: false
  use AlterneraProxy.Resource.UI.Test

  alias AlterneraProxy.Resource.Test, as: ResourceTest
  alias AlterneraProxy.Resource.Test.Host, as: SdkHost
  alias AlterneraProxy.Resource.UI.Actions
  alias AlterneraProxy.Resource.UI.Check
  alias AlterneraProxy.Resource.UISample
  alias AlterneraProxy.Resource.UISample.Gadget

  setup context do
    :ok = ResourceTest.checkout(context)
    tenant = ResourceTest.create_tenant!()
    admin = SdkHost.actor([tenant])
    {:ok, tenant: tenant, admin: admin, ctx: ui_ctx(tenant, admin, resource: Gadget)}
  end

  resource_ui_contract UISample

  defp gadget!(ctx, code, attrs \\ %{}) do
    Gadget
    |> Ash.Changeset.for_create(:create, Map.merge(%{code: code, name: "G #{code}"}, attrs), AlterneraProxy.Resource.UI.opts(ctx))
    |> Ash.create!()
  end

  defp action(id), do: Enum.find(AlterneraProxy.Resource.Info.ui(Gadget).actions, &(&1.id == id))

  describe "the declarations check" do
    defmodule NotUI do
      @moduledoc false
    end

    test "names a module of the wrong kind or none" do
      # The compile warns of protocols consolidated before it; not ours.
      ExUnit.CaptureIO.with_io(:stderr, fn ->
      Code.compile_string("""
      defmodule AlterneraProxy.Resource.UITest.Bad do
        use AlterneraProxy.Resource,
          domain: AlterneraProxy.Resource.UISample,
          id: "bad_ui",
          table: "bad_uis",
          validate_domain_inclusion?: false

        alternera_resource do
          label "Bad"
          list_fields [:code]
          ui do
            screen AlterneraProxy.Resource.UISample.WeightCell
            cell :code, AlterneraProxy.Resource.UITest.NotUI
          end
        end

        attributes do
          uuid_primary_key :id
          attribute :code, :string, public?: true
        end

        actions do
          defaults [:read]
        end
      end
      """)
      end)

      assert [screen, cell] = Check.resource_problems(AlterneraProxy.Resource.UITest.Bad)
      assert screen =~ "screen: AlterneraProxy.Resource.UISample.WeightCell is a slot"
      assert cell =~ "does not exist or does not `use AlterneraProxy.Resource.UI`"
    end
  end

  describe "actions" do
    test "a run action asks for what its Ash action accepts" do
      assert [%{name: :weight, required?: false}] = Actions.inputs(Gadget, action(:reweigh))
      assert Actions.inputs(Gadget, action(:deactivate)) == []
    end

    test "on one record the dialog starts from its values, and an emptied one clears", %{ctx: ctx} do
      gadget = gadget!(ctx, "A", %{weight: Decimal.new(5)})
      inputs = Actions.inputs(Gadget, action(:set_weight))

      assert %{"weight" => weight} = Actions.prefill(inputs, {:record, gadget})
      assert Decimal.eq?(weight, 5)
      assert Actions.prefill(inputs, {:selection, [gadget]}) == %{}

      assert {:ok, %{weight: nil}} = Actions.cast(inputs, %{"weight" => ""}, clear: true)
      # Without `clear`, a blank input is left as it is, and a missing one too.
      assert {:ok, %{}} = Actions.cast(inputs, %{"weight" => ""})
      assert {:ok, %{}} = Actions.cast(inputs, %{}, clear: true)
    end

    test "a handler's arguments are its inputs, cast and checked", %{ctx: _ctx} do
      inputs = Actions.inputs(Gadget, action(:stocktake))
      assert [%{name: :note, required?: true}, %{name: :count, default: 1}] = inputs

      assert {:error, %{note: "is required"}} = Actions.cast(inputs, %{"note" => " "})
      assert {:error, %{count: _}} = Actions.cast(inputs, %{"note" => "x", "count" => "many"})
      assert {:ok, %{note: "x", count: 1}} = Actions.cast(inputs, %{"note" => "x"})
    end

    test "runs an update on a record, and hides itself where visible says no", %{ctx: ctx} do
      gadget = gadget!(ctx, "A")
      assert Actions.offered?(action(:deactivate), gadget, ctx)

      assert %{status: :ok} = run_ui_action(Gadget, :deactivate, {:record, gadget}, ctx)
      gadget = Ash.get!(Gadget, gadget.id, AlterneraProxy.Resource.UI.opts(ctx))
      refute gadget.active
      refute Actions.offered?(action(:deactivate), gadget, ctx)
    end

    test "runs once per record of a selection and names each failure", %{ctx: ctx} do
      a = gadget!(ctx, "A")
      b = gadget!(ctx, "B")

      assert %{status: :ok, message: "Reweigh: 2 of 2 done"} =
               run_ui_action(Gadget, :reweigh, {:selection, [a, b]}, %{weight: Decimal.new(3)}, ctx)

      assert %{status: :error, failed: [%{key: "A"}, %{key: "B"}]} =
               run_ui_action(Gadget, :reweigh, {:selection, [a, b]}, %{weight: Decimal.new(-1)}, ctx)
    end

    test "a viewer who may not write runs only read-only actions", %{tenant: tenant, ctx: ctx} do
      gadget = gadget!(ctx, "A")
      viewer = ui_ctx(tenant, SdkHost.actor([tenant], :log_viewer), resource: Gadget, can_write?: false)

      refute Actions.offered?(action(:deactivate), gadget, viewer)
      assert %{status: :error} = run_ui_action(Gadget, :deactivate, {:record, gadget}, viewer)
      assert Actions.offered?(action(:stocktake), nil, viewer)
    end

    test "the policies still decide when can_write? is wrong", %{tenant: tenant, ctx: ctx} do
      gadget = gadget!(ctx, "A")
      viewer = ui_ctx(tenant, SdkHost.actor([tenant], :log_viewer), resource: Gadget, can_write?: true)

      assert %{status: :error, message: "Deactivate failed: " <> _} =
               run_ui_action(Gadget, :deactivate, {:record, gadget}, viewer)
    end

    test "a target its Ash action does not fit is refused, not raised", %{ctx: ctx} do
      assert %{status: :error, message: "Deactivate failed: Deactivate cannot act on that"} =
               run_ui_action(Gadget, :deactivate, :resource, ctx)
    end

    test "a handler's answers", %{ctx: ctx} do
      assert %{status: :ok, message: "Counted 2: x", download: {"stock.csv", _}} =
               run_ui_action(Gadget, :stocktake, :resource, %{note: "x", count: 2}, ctx)

      assert %{status: :error, message: "The store is closed"} =
               run_ui_action(Gadget, :stocktake, :resource, %{note: "fail"}, ctx)
    end
  end

  describe "a surface in the harness" do
    test "draws the records and its actions", %{ctx: ctx} do
      gadget!(ctx, "A")
      gadget!(ctx, "B", %{active: false})
      {:ok, view, _html} = live_ui(UISample.Screen, ctx)

      assert has_element?(view, "#subject-table tr", "G A")
      assert has_element?(view, "button[phx-value-action=deactivate]")
      # Only A is active, so only A offers Deactivate.
      assert view |> element("#subject-table") |> render() |> String.split("Deactivate") |> length() == 2
    end

    test "keeps its params and title through the host", %{ctx: ctx} do
      {:ok, view, _html} = live_ui(UISample.Screen, ctx)
      view |> element("#subject-tab-b") |> render_click()

      assert_receive {:resource_ui, {:put_params, %{"tab" => "b"}}}
      assert has_element?(view, "#subject-tab", "b")
      assert has_element?(view, "#harness-title", "Gadgets: b")
    end

    test "hears what the package broadcasts to a topic it subscribed to", %{ctx: ctx} do
      {:ok, view, _html} = live_ui(UISample.Screen, ctx)
      view |> element("#subject-subscribe") |> render_click()
      assert_receive {:resource_ui, {:subscribe, "resource_ui:test:" <> _, _cid}}
      # A second subscribe neither joins again nor delivers twice.
      view |> element("#subject-subscribe") |> render_click()

      view |> element("#subject-ping") |> render_click()
      assert render(view) =~ ~s(id="subject-pinged")
      assert has_element?(view, "#subject-pinged", "7 (1)")
    end

    test "a confirmed record action runs and reports", %{ctx: ctx} do
      gadget = gadget!(ctx, "A")
      {:ok, view, _html} = live_ui(UISample.Screen, ctx)

      view |> element("button[phx-value-action=deactivate]") |> render_click()
      assert has_element?(view, "[role=dialog]", "The gadget stops being offered.")

      view |> element("[role=dialog] form") |> render_submit(%{})
      assert_receive {:resource_ui, :records_changed}
      # The outcome shows in the dialog, not as a notification; a confirmed
      # action is not offered a second time.
      dialog = "#" <> AlterneraProxy.Resource.UI.ActionRunner.dom_id(ctx)
      assert has_element?(view, dialog <> "-outcome", "Deactivate: done")
      refute has_element?(view, dialog <> "-submit")
      refute has_element?(view, "#harness-notifications [data-kind]")
      refute Ash.get!(Gadget, gadget.id, AlterneraProxy.Resource.UI.opts(ctx)).active

      view |> element(dialog <> "-close") |> render_click()
      refute has_element?(view, "[role=dialog]")
    end

    test "an outcome whose dialog was closed during the run comes as a notification",
         %{ctx: ctx} do
      gadget!(ctx, "A")
      {:ok, view, _html} = live_ui(UISample.Screen, ctx)
      dialog = "#" <> AlterneraProxy.Resource.UI.ActionRunner.dom_id(ctx)

      view |> element("button[phx-value-action=deactivate]") |> render_click()
      view |> element("[role=dialog] form") |> render_submit(%{})
      # Close before the run reports: nothing else would show the outcome.
      view |> element(dialog <> "-close") |> render_click()
      assert_receive {:resource_ui, :records_changed}
      assert has_element?(view, "#harness-notifications [data-kind=success]", "Deactivate: done")
    end

    test "a hidden record action pressed anyway is refused", %{ctx: ctx} do
      gadget = gadget!(ctx, "A", %{active: false})
      {:ok, view, _html} = live_ui(UISample.Screen, ctx)

      view
      |> with_target("#" <> AlterneraProxy.Resource.UI.ActionRunner.dom_id(ctx))
      |> render_click("run", %{"action" => "deactivate", "record" => gadget.id})

      assert has_element?(view, "#harness-notifications [data-kind=error]", "not offered")
      refute has_element?(view, "[role=dialog]")
    end

    test "a submit with no dialog open is ignored", %{ctx: ctx} do
      {:ok, view, _html} = live_ui(UISample.Screen, ctx)

      view
      |> with_target("#" <> AlterneraProxy.Resource.UI.ActionRunner.dom_id(ctx))
      |> render_submit("submit", %{})

      assert Process.alive?(view.pid)
    end

    test "an action with input asks for it and refuses what does not cast", %{ctx: ctx} do
      {:ok, view, _html} = live_ui(UISample.Screen, ctx)

      view |> element("button[phx-value-action=stocktake]") |> render_click()
      view |> element("[role=dialog] form") |> render_submit(%{"input" => %{"note" => ""}})
      assert has_element?(view, "[role=dialog]", "is required")

      view
      |> element("[role=dialog] form")
      |> render_submit(%{"input" => %{"note" => "spring", "count" => "4"}})

      assert_push_event(view, "download", %{filename: "stock.csv"})
      dialog = "#" <> AlterneraProxy.Resource.UI.ActionRunner.dom_id(ctx)
      assert has_element?(view, dialog <> "-outcome", "Counted 4: spring")
      refute has_element?(view, "#harness-notifications [data-kind=success]")
      # What the handler asked of the host while it ran reaches the host:
      # its own notification is the only one.
      assert_receive {:resource_ui, {:notify, :info, "Counting spring"}}
      assert has_element?(view, "#harness-notifications [data-kind=info]", "Counting spring")

      # An action with input stays open for another run, with what was typed.
      assert has_element?(view, "[role=dialog] input[name='input[note]'][value='spring']")

      view
      |> element("[role=dialog] form")
      |> render_submit(%{"input" => %{"note" => "autumn", "count" => "2"}})

      assert has_element?(view, dialog <> "-outcome", "Counted 2: autumn")
    end

    test "an update on one record shows its values and clears an emptied one", %{ctx: ctx} do
      gadget = gadget!(ctx, "A", %{weight: Decimal.new(5)})
      {:ok, view, _html} = live_ui(UISample.Screen, ctx)

      view |> element("#subject-table button[phx-value-action=set_weight]") |> render_click()
      assert has_element?(view, "[role=dialog] input[name='input[weight]'][value='5']")

      view |> element("[role=dialog] form") |> render_submit(%{"input" => %{"weight" => ""}})
      assert_receive {:resource_ui, :records_changed}
      assert Ash.get!(Gadget, gadget.id, AlterneraProxy.Resource.UI.opts(ctx)).weight == nil

      # The dialog stays for another run, on the record as the first run
      # left it: setting the weight back to 5 is a change, not a no-op on
      # the record as it was when the dialog opened.
      view |> element("[role=dialog] form") |> render_submit(%{"input" => %{"weight" => "5"}})
      assert_receive {:resource_ui, :records_changed}

      assert Ash.get!(Gadget, gadget.id, AlterneraProxy.Resource.UI.opts(ctx)).weight ==
               Decimal.new(5)
    end

    test "a record offers its selection actions too", %{ctx: ctx} do
      gadget!(ctx, "A")
      {:ok, view, _html} = live_ui(UISample.Screen, ctx)
      assert has_element?(view, "#subject-table button[phx-value-action=reweigh]")
    end

    test "a dialog closes when the host shows another context", %{ctx: ctx} do
      gadget!(ctx, "A")
      {:ok, view, _html} = live_ui(UISample.Screen, ctx)
      view |> element("#subject-table button[phx-value-action=deactivate]") |> render_click()
      assert has_element?(view, "[role=dialog]")

      Phoenix.LiveView.send_update(view.pid, AlterneraProxy.Resource.UI.ActionRunner,
        id: "runner",
        ctx: %{ctx | key: {:elsewhere, 1}}
      )

      refute has_element?(view, "[role=dialog]")
    end

    test "a handler whose task dies is reported, and the records reload", %{ctx: ctx} do
      {:ok, view, _html} = live_ui(UISample.Screen, ctx)
      view |> element("button[phx-value-action=recount]") |> render_click()

      assert_receive {:resource_ui, :records_changed}, 1_000
      # An action with no input opens its dialog to show how it went.
      dialog = "#" <> AlterneraProxy.Resource.UI.ActionRunner.dom_id(ctx)
      assert has_element?(view, dialog <> "-outcome", "Recount failed")
    end

    test "put_params refuses a value the URL cannot hold, in the component", %{ctx: ctx} do
      assert_raise ArgumentError, ~r/a value is a string/, fn ->
        AlterneraProxy.Resource.UI.put_params(ctx, %{filter: %{country: "SE"}})
      end
    end

    test "Records.all reads every record, and says when it stops at max", %{ctx: ctx} do
      for code <- ~w(A B C), do: gadget!(ctx, code)
      alias AlterneraProxy.Resource.UI.Records

      assert {:ok, %{records: [_, _, _], count: 3, truncated?: false}} = Records.all(ctx)

      assert {:ok, %{records: [%{code: "A"}, %{code: "B"}], count: 3, truncated?: true}} =
               Records.all(ctx, Gadget, max: 2, sort: [code: :asc])
    end

    test "a package page mounts", %{ctx: ctx} do
      {:ok, view, _html} = live_ui(UISample.Overview, %{ctx | resource: nil})
      assert has_element?(view, "#subject", "Hello")
    end
  end

  test "a cell and a view render with their assigns", %{ctx: ctx} do
    assert render_component(&UISample.WeightCell.render/1, value: 3, record: nil, field: :weight, ctx: ctx) =~
             "3 kg"

    html = render_component(UISample.CardsView, id: "v", records: [gadget!(ctx, "Q")], ctx: ctx, count: 1, truncated?: false)
    assert html =~ "Q"
  end
end
