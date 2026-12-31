defmodule Alternera.Credo.Check.ItemLinkTest do
  # async: false — Credo's services, started here, are one per VM.
  use ExUnit.Case, async: false

  alias Alternera.Credo.Check.ItemLink

  # Loaded in `setup_all`: the checks are not part of the application.
  @compile {:no_warn_undefined, ItemLink}

  setup_all do
    # `mix precommit` can run this in the VM its Credo step ran in, which
    # starts them itself.
    case Application.ensure_all_started(:credo) do
      {:ok, _} -> :ok
      {:error, {:credo, {{:already_started, _}, _}}} -> :ok
    end

    unless Code.ensure_loaded?(ItemLink),
      do: Code.require_file("credo/checks/item_link.ex")

    :ok
  end

  defp messages(source, path) do
    source
    |> Credo.SourceFile.parse(path)
    |> ItemLink.run([])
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

  @page "lib/alternera_web/live/orders_live.ex"

  test "a marked element, a marked attribute and a direct open are refused" do
    assert [message] = messages(page(~s(<a data-workbench-open={@key}>Open</a>)), @page)
    assert message =~ "<.item_link"

    source = "defmodule Page do\n  def attrs(key), do: [\"data-workbench-open\": key]\nend\n"
    assert [message] = messages(source, @page)
    assert message =~ "<.item_link"

    source = "defmodule Page do\n  def go(s, key), do: Workbench.open(s, key)\nend\n"
    assert [message] = messages(source, @page)
    assert message =~ "open_or_queue"
  end

  test "the component, its use, and the rest of the project pass" do
    assert messages(page("<.item_link item={@key}>Open</.item_link>"), @page) == []

    marked = page(~s(<a data-workbench-open={@key}>Open</a>))
    assert messages(marked, "lib/alternera_web/components/item_link.ex") == []
    assert messages(marked, "packages/a_plugin/lib/editor.ex") == []
  end
end
