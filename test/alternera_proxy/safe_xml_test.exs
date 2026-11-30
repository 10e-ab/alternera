defmodule AlterneraProxy.SafeXmlTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.SafeXml

  # Names no other test or module can have made into atoms.
  defp unique_names(count, prefix) do
    run = System.unique_integer([:positive])
    for n <- 1..count, do: "#{prefix}#{run}n#{n}"
  end

  defp refute_atoms(names) do
    for name <- names do
      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    end
  end

  describe "scan/2" do
    test "parses an ordinary document into xmerl's tree" do
      assert {:ok, doc} =
               SafeXml.scan(~s(<?xml version="1.0"?><a:r xmlns:a="urn:x" k="v"><b>t</b></a:r>))

      assert elem(doc, 0) == :xmlElement
      assert elem(doc, 1) == :"a:r"
    end

    test "decodes by the declared encoding" do
      body = ~s(<?xml version="1.0" encoding="iso-8859-1"?><r>) <> <<0xE5>> <> "</r>"

      assert {:ok, doc} = SafeXml.scan(body)
      assert [~c"å"] = for({:xmlText, _, _, _, text, _} <- elem(doc, 8), do: text)
    end

    test "a body that is not XML is :malformed, and not logged" do
      # The test config logs nothing, so SafeXml's level is raised here or
      # the assertion would hold whatever it logged. capture_log/2 collects
      # every process's lines and other async modules raise their own levels,
      # so only this test's process, where SafeXml runs, is looked at.
      Logger.put_module_level(SafeXml, :debug)
      on_exit(fn -> Logger.delete_module_level(SafeXml) end)
      me = self() |> :erlang.pid_to_list() |> to_string()

      log =
        capture_log([metadata: [:pid]], fn ->
          for body <- [
                "",
                "plain text",
                "<a><b></a>",
                "<a>&undeclared;</a>",
                <<0xFF, 0xFE, 0x00>>
              ] do
            assert {:error, :malformed} = SafeXml.scan(body), inspect(body)
          end
        end)

      assert log |> String.split("\n") |> Enum.filter(&String.contains?(&1, me)) == []
    end
  end

  describe "a DOCTYPE" do
    @describetag :tmp_dir

    test "is refused in every form, and the refusal is logged", %{tmp_dir: tmp_dir} do
      dtd = Path.join(tmp_dir, "r.dtd")
      File.write!(dtd, "<!ELEMENT r ANY>")

      Logger.put_module_level(SafeXml, :warning)
      on_exit(fn -> Logger.delete_module_level(SafeXml) end)

      for doctype <- [
            "<!DOCTYPE r>",
            "<!DOCTYPE r []>",
            "<!DOCTYPE r [<!ENTITY e \"x\">]>",
            ~s(<!DOCTYPE r SYSTEM "#{dtd}">),
            ~s(<!DOCTYPE r SYSTEM "file://#{dtd}">),
            ~s(<!DOCTYPE r PUBLIC "-//x//y" "http://127.0.0.1:9/r.dtd">)
          ] do
        {result, log} = with_log(fn -> SafeXml.scan(doctype <> "<r/>") end)

        assert {:error, :doctype} = result, doctype
        assert log =~ "it has a DOCTYPE"
      end
    end

    test "the name it gives the document does not become an atom" do
      [name] = unique_names(1, "doctype")

      assert {:error, :doctype} = SafeXml.scan("<!DOCTYPE #{name}><#{name}/>")
      refute_atoms([name])
    end
  end

  describe "atoms" do
    test "a document may bring a thousand new names, and they become atoms" do
      names = unique_names(1_000, "ok")
      body = "<ok>" <> Enum.map_join(names, &"<#{&1}/>") <> "</ok>"

      assert {:ok, _doc} = SafeXml.scan(body)
      assert String.to_existing_atom(hd(names))
    end

    for {what, build} <- [
          {"element names", quote(do: &"<#{&1}/>")},
          {"attribute names", quote(do: &~s(<e #{&1}="v"/>))},
          {"namespace prefixes", quote(do: &~s(<e xmlns:#{&1}="urn:known"/>))},
          {"namespace URIs", quote(do: &~s(<e xmlns="urn:#{&1}"/>))},
          {"processing instruction targets", quote(do: &"<?#{&1} data?>")}
        ] do
      test "more new #{what} than that are refused, and none becomes an atom" do
        names = unique_names(1_001, "many")
        body = "<ok>" <> Enum.map_join(names, unquote(build)) <> "</ok>"

        assert {:error, :too_many_new_names} = SafeXml.scan(body)

        refute_atoms([hd(names), List.last(names)])
        refute_atoms(["xmlns:" <> hd(names), "urn:" <> hd(names)])
      end
    end

    test "an encoding the parser does not know is malformed, and its name no atom" do
      [name] = unique_names(1, "x-charset-")

      assert {:error, :malformed} =
               SafeXml.scan(~s(<?xml version="1.0" encoding="#{name}"?><ok/>))

      refute_atoms([name])
    end

    test "past the atom budget only documents of known names are parsed" do
      spent = :erlang.system_info(:atom_count)
      [name] = unique_names(1, "late")

      assert {:error, :atom_budget_spent} = SafeXml.scan("<#{name}/>", atom_ceiling: spent)
      refute_atoms([name])

      assert {:ok, _doc} = SafeXml.scan(~s(<ok error="1"/>), atom_ceiling: spent)
    end

    test "the budget is half the atom table" do
      [name] = unique_names(1, "early")

      assert :erlang.system_info(:atom_count) < div(:erlang.system_info(:atom_limit), 2)
      assert {:ok, _doc} = SafeXml.scan("<#{name}/>")
    end
  end

  describe "xpath/3" do
    setup do
      {:ok, doc} = SafeXml.scan(~s(<order><item id="7">tea</item></order>))
      %{doc: doc}
    end

    test "evaluates an ordinary expression", %{doc: doc} do
      assert {:ok, [_element]} = SafeXml.xpath(doc, "//item[@id='7']")
      assert {:ok, []} = SafeXml.xpath(doc, "//missing")
    end

    test "rewrites a namespace wildcard", %{doc: doc} do
      assert {:ok, [_element]} = SafeXml.xpath(doc, "//*:item")
    end

    test "an expression xmerl cannot parse is an error, not a raise", %{doc: doc} do
      assert {:error, :invalid_xpath} = SafeXml.xpath(doc, "//item[")
    end

    test "refuses an expression that would create many atoms, and creates none", %{doc: doc} do
      names = unique_names(80, "xp")

      assert {:error, :too_many_new_names} =
               SafeXml.xpath(doc, Enum.map_join(names, "|", &"//#{&1}"))

      refute_atoms(names)
    end

    # The scanner takes an extender (U+00B7) for a name character; a counter
    # that did not saw `a`, the middle and `b`, never the atom of the whole.
    test "counts a name as the scanner reads it, extender characters included", %{doc: doc} do
      names = for name <- unique_names(80, "ext"), do: "order·#{name}·item"

      assert {:error, :too_many_new_names} =
               SafeXml.xpath(doc, Enum.map_join(names, "|", &"//#{&1}"))

      refute_atoms(names)
    end

    # The count is wider than the scanner's own (a prefixed step counts whole,
    # joined and by its parts), so an ordinary long expression has to fit:
    # a namespaced path of unseen names with the usual functions.
    test "a long namespaced expression with functions is evaluated", %{doc: doc} do
      [run] = unique_names(1, "ns")

      path =
        Enum.map_join(1..12, "/", fn n -> "#{run}:step#{n}" end)

      expression =
        "/#{path}[normalize-space(local-name()) != '' and " <>
          "starts-with(namespace-uri(), 'urn:') and position() <= last() and " <>
          "string-length(translate(text(), 'abc', 'ABC')) > count(../*)]"

      assert {:ok, []} = SafeXml.xpath(doc, expression)
    end

    test "names inside string literals are not counted", %{doc: doc} do
      literal = unique_names(40, "lit") |> Enum.join(" ")
      assert {:ok, []} = SafeXml.xpath(doc, "//item[text()='#{literal}']")
    end

    test "text that is not UTF-8 is an error, not a raise", %{doc: doc} do
      assert {:error, :invalid_xpath} = SafeXml.xpath(doc, "//item" <> <<0xFF, 0xFE>>)
    end

    test "refuses an over-long expression", %{doc: doc} do
      assert {:error, :xpath_too_long} =
               SafeXml.xpath(doc, "//item[text()='" <> String.duplicate("a", 5_000) <> "']")
    end

    test "a spent budget refuses new names and still serves known ones", %{doc: doc} do
      [name] = unique_names(1, "spent")
      spent = :erlang.system_info(:atom_count)

      assert {:error, :atom_budget_spent} = SafeXml.xpath(doc, "//#{name}", atom_ceiling: spent)
      assert {:ok, [_element]} = SafeXml.xpath(doc, "//item", atom_ceiling: spent)
    end
  end
end
