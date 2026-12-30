defmodule Alternera.Credo.Check.PageShellTest do
  # async: false — Credo's services, started here, are one per VM.
  use ExUnit.Case, async: false

  alias Alternera.Credo.Check.PageShell

  # Loaded in `setup_all`: the checks are not part of the application.
  @compile {:no_warn_undefined, PageShell}

  setup_all do
    # `mix precommit` can run this in the VM its Credo step ran in, which
    # starts them itself.
    case Application.ensure_all_started(:credo) do
      {:ok, _} -> :ok
      {:error, {:credo, {{:already_started, _}, _}}} -> :ok
    end

    unless Code.ensure_loaded?(PageShell),
      do: Code.require_file("credo/checks/page_shell.ex")

    :ok
  end

  defp messages(source, path) do
    source
    |> Credo.SourceFile.parse(path)
    |> PageShell.run([])
    |> Enum.map(& &1.message)
  end

  defp page(markup) do
    """
    defmodule Page do
      def render(assigns) do
        ~H\"\"\"
        #{markup}
        \"\"\"
      end
    end
    """
  end

  test "a page's own heading, crumbs, back link and width are refused" do
    for {markup, why} <- [
          {~s(<h1 class="text-2xl">Orders</h1>), ":heading"},
          {~s(<nav aria-label="Breadcrumb">), "crumbs"},
          {"← Back to Tenants", "crumbs"},
          {"Back to Observatory", "crumbs"},
          {~s(<div class="max-w-7xl mx-auto">), "width"}
        ] do
      assert [message] = messages(page(markup), "lib/alternera_web/live/orders_live.ex")
      assert message =~ why
    end
  end

  test "the slots pass, and so do pages outside the frame" do
    slots = page(~s(<:heading><.page_heading title="Orders" /></:heading>))
    assert messages(slots, "lib/alternera_web/live/orders_live.ex") == []

    own = page("<h1>Orders</h1>")
    assert messages(own, "lib/alternera_web/live/guest_live/orders.ex") == []
    assert messages(own, "lib/alternera_web/components/orders.ex") == []
  end
end
