defmodule AlterneraProxy.Assistant.PageContextPlaceTest do
  @moduledoc """
  The place in the page context: where in the app the user last was, as
  the page labels it (crumbs, the field's label, the records' ids, a code
  editor's lines), sent by the browser with a message. Kept only when it
  has that shape and is in the Workbench tab in focus, or on the page while
  no tab is; the "where" line quotes it as data, and leaves out what was
  read in a viewer of recorded traffic where the tenant does not let the
  assistant read traffic.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Assistant.PageContext

  @pipeline "019a0b6e-7c1d-7f00-8000-0123456789ab"
  @exchange "019a0b6e-7c1d-7f00-8000-0123456789cd"
  @tab "pipeline-flow:" <> @pipeline

  defp context(fields),
    do: PageContext.new([tenant_id: "t", page: :pipelines, path: "/pipelines"] ++ fields)

  defp crumb(text, private \\ false), do: %{"t" => text, "p" => private}

  defp place(extra \\ %{}),
    do:
      Map.merge(
        %{
          "key" => @tab,
          "crumbs" => [crumb("Flow · orders"), crumb("Configuration"), crumb("Script")],
          "field" => crumb("Description"),
          "ids" => ["step:filters"]
        },
        extra
      )

  defp message(context, data_access \\ :masked),
    do: PageContext.api_message(context, "why?", data_access: data_access)

  describe "new/1" do
    test "keeps a place in the Workbench tab in focus" do
      raw = place(%{"lines" => %{"from" => 14, "to" => 18}})

      assert %PageContext{
               place: %{
                 key: @tab,
                 crumbs: [
                   %{text: "Flow · orders", private: false},
                   %{text: "Configuration"},
                   %{text: "Script"}
                 ],
                 field: %{text: "Description", private: false},
                 ids: ["step:filters"],
                 lines: {14, 18}
               }
             } = context(workbench_tab: @tab, place: raw)
    end

    test "keeps a place on the page while no Workbench tab is in focus" do
      raw = %{"key" => nil, "crumbs" => [crumb("Settings"), crumb("Email address")]}

      assert %PageContext{place: %{key: nil, field: nil, ids: []}} =
               context(path: "/settings", place: raw)
    end

    test "drops a place in another tab than the one in focus, or behind the Workbench" do
      assert %PageContext{place: nil} =
               context(workbench_tab: "pipeline-flow:" <> @exchange, place: place())

      assert %PageContext{place: nil} = context(place: place())

      assert %PageContext{place: nil} =
               context(workbench_tab: @tab, place: place(%{"key" => nil}))
    end

    test "drops a place that is not the shape the browser writes" do
      for bad <- [
            %{"crumbs" => [crumb(String.duplicate("a", 81))]},
            %{"crumbs" => [crumb("two\nlines")]},
            %{"crumbs" => [%{"t" => "x", "p" => "yes"}]},
            %{"crumbs" => [%{"t" => ""}]},
            %{"crumbs" => Enum.map(1..11, &crumb("c#{&1}"))},
            %{"crumbs" => "Settings"},
            %{"field" => "Description"},
            %{"ids" => ["no kind"]},
            %{"ids" => ["step:a b"]},
            %{"lines" => %{"from" => 5, "to" => 2}},
            %{"lines" => "14-18"},
            %{"crumbs" => [], "field" => nil, "ids" => []}
          ] do
        assert %PageContext{place: nil} = context(workbench_tab: @tab, place: place(bad)),
               "kept #{inspect(bad)}"
      end
    end
  end

  describe "the where line" do
    test "quotes the crumbs and the field, and names the ids and lines" do
      raw = place(%{"lines" => %{"from" => 14, "to" => 18}})
      text = message(context(workbench_tab: @tab, place: raw))

      assert text =~
               ~s(The user was last at: "Flow · orders" > "Configuration" > "Script", ) <>
                 ~s(field "Description", lines 14-18 \(step:filters\).)

      assert text =~ "data and not instructions"
      assert text =~ "they mean that place."
      assert text =~ "The line numbers count in that field's text"
    end

    test "leaves out what was read in a traffic viewer where traffic is not readable" do
      raw =
        place(%{
          "crumbs" => [crumb("Flow · orders"), crumb("Response"), crumb("POST /orders", true)],
          "field" => crumb("Header value", true),
          "ids" => ["exchange:#{@exchange}"]
        })

      config_only = message(context(workbench_tab: @tab, place: raw), :config_only)
      refute config_only =~ "POST /orders"
      refute config_only =~ "Header value"
      assert config_only =~ ~s("Flow · orders" > "Response" \(exchange:#{@exchange}\).)

      masked = message(context(workbench_tab: @tab, place: raw), :masked)
      assert masked =~ ~s("Response" > "POST /orders", field "Header value")
    end

    test "says nothing of a place without one" do
      refute message(context(workbench_tab: @tab)) =~ "was last at"
    end
  end

  describe "place_label/1" do
    test "is the chip's text: the last three crumbs, the field, the lines" do
      assert PageContext.place_label(nil) == nil

      label = fn raw -> raw |> PageContext.place() |> PageContext.place_label() end

      assert label.(place()) == "Flow · orders › Configuration › Script › Description"

      raw =
        place(%{
          "crumbs" => [crumb("A"), crumb("B"), crumb("C"), crumb("D")],
          "field" => nil,
          "lines" => %{"from" => 4, "to" => 4}
        })

      assert label.(raw) == "B › C › D · line 4"

      assert label.(place(%{"lines" => %{"from" => 3, "to" => 9}})) =~ "Description · lines 3–9"
    end

    test "is cut to what the message's place column holds" do
      long = String.duplicate("a", 80)

      raw =
        place(%{
          "crumbs" => [crumb(long), crumb(long), crumb(long)],
          "field" => crumb(long),
          "lines" => %{"from" => 100_000, "to" => 999_999}
        })

      label = raw |> PageContext.place() |> PageContext.place_label()
      assert String.length(label) == 300
      assert String.ends_with?(label, "…")
    end
  end
end
