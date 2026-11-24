defmodule AlterneraProxyWeb.ResourcesLive.RecordFormTest do
  @moduledoc """
  The Resources page's form builder and screen dispatch (spec 069, T033,
  T036), against `AlterneraProxy.ResourceFixtures.Gadget`, which is
  registered nowhere.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias AlterneraProxy.Resource.UI.Context, as: UIContext
  alias AlterneraProxy.ResourceFixtures.Gadget
  alias AlterneraProxy.ResourceFixtures.GadgetScreen
  alias AlterneraProxy.Resources.Registry
  alias AlterneraProxyWeb.ResourcesLive
  alias AlterneraProxyWeb.ResourcesLive.RecordForm

  setup do
    [entry] = Registry.entries([AlterneraProxy.ResourceFixtures.Gadgets])
    %{entry: entry}
  end

  test "each attribute type gets its control, the rest read-only", %{entry: entry} do
    kinds = entry |> RecordForm.fields(:create) |> Map.new(&{&1.name, &1.kind})

    assert kinds == %{
             code: :text,
             count: :integer,
             weight: :float,
             price: :decimal,
             active: :boolean,
             since: :date,
             size: {:select, [:small, :large]},
             settings: :readonly,
             tags: :readonly
           }
  end

  test "a reference field selects the target's records", _context do
    fields = RecordForm.fields(Registry.get("finance.unit_of_measure"), :update)

    assert %{kind: {:reference, %{name: "finance.unit_of_measure"}, "base_unit"}} =
             Enum.find(fields, &(&1.name == :base_unit_id))
  end

  test "a new record starts from the static defaults; read-only fields are never submitted", %{
    entry: entry
  } do
    fields = RecordForm.fields(entry, :create)
    params = RecordForm.params(fields, nil)

    assert params["count"] == "3"
    assert params["active"] == "true"
    refute Map.has_key?(params, "settings")

    submitted =
      RecordForm.submit_params(
        fields,
        %{"code" => "A", "count" => "", "settings" => "{}"},
        :create
      )

    assert submitted == %{"code" => "A"}

    assert RecordForm.submit_params(fields, %{"code" => "A", "count" => ""}, :update) == %{
             "code" => "A",
             "count" => nil
           }
  end

  test "errors go on their field, the rest on the record", %{entry: entry} do
    fields = RecordForm.fields(Registry.get("finance.unit_of_measure"), :create)

    assert {[code: {"is taken", []}, base_unit_id: {"no such record", []}],
            ["Whatever: odd", "broken"]} =
             RecordForm.split_errors(fields, [
               %{field: "code", message: "is taken"},
               %{field: "base_unit", message: "no such record"},
               %{field: "whatever", message: "odd"},
               %{field: nil, message: "broken"}
             ])

    assert entry.module == Gadget
  end

  test "a read-only field shows its value and the note", %{entry: entry} do
    fields = RecordForm.fields(entry, :update)
    record = struct(Gadget, code: "A", settings: %{"mode" => "x"}, tags: ["a", "b"])

    html =
      render_component(&RecordForm.record_fields/1,
        form: RecordForm.to_record_form(RecordForm.params(fields, record)),
        fields: fields,
        record: record
      )

    doc = LazyHTML.from_fragment(html)

    assert doc |> LazyHTML.query("#record-readonly-settings") |> LazyHTML.text() =~
             ~s({"mode":"x"})

    assert doc |> LazyHTML.query("#record-readonly-tags") |> LazyHTML.text() =~ ~s(["a","b"])

    assert doc |> LazyHTML.query("#record-readonly-note") |> LazyHTML.text() =~
             "edited through the API or MCP"

    assert doc |> LazyHTML.query("input[name='record[settings]']") |> Enum.empty?()
    refute doc |> LazyHTML.query("select[name='record[size]']") |> Enum.empty?()
    refute doc |> LazyHTML.query("input[type=checkbox][name='record[active]']") |> Enum.empty?()
    refute doc |> LazyHTML.query("input[type=date][name='record[since]']") |> Enum.empty?()
  end

  test "a resource with a screen shows it in place of the grid", %{entry: entry} do
    assert ResourcesLive.view(entry) == {:screen, GadgetScreen}
    assert ResourcesLive.view(Registry.get("finance.currency")) == :grid

    ctx = %AlterneraProxy.Resource.UI.Context{
      tenant_id: "t1",
      actor: %{system: true},
      package_id: entry.package_id,
      resource: UIContext.resource(entry.module)
    }

    html =
      render_component(GadgetScreen,
        id: "screen",
        prefix: "screen-",
        ctx: ctx,
        params: %{"tab" => "b"},
        arg: nil
      )

    assert html =~ "Gadgets"
    assert html =~ ~s(data-tenant="t1")
    assert html =~ ">b<"
  end
end
