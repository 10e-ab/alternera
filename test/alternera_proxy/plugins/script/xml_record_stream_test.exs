defmodule AlterneraProxy.Plugins.Script.XmlRecordStreamTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugins.Script.XmlRecordStream

  # Feeds `pieces` and finishes: `{:ok, records, text}` with the records in
  # order and every byte, records included, in order (the body back).
  defp run(pieces) do
    Enum.reduce_while(pieces, {XmlRecordStream.new(), []}, fn piece, {st, acc} ->
      case XmlRecordStream.feed(st, piece) do
        {:ok, out, st} -> {:cont, {st, acc ++ out}}
        other -> {:halt, other}
      end
    end)
    |> case do
      {%XmlRecordStream{} = st, acc} ->
        case XmlRecordStream.finish(st) do
          {:ok, more} -> {:ok, records(acc ++ more), bytes(acc ++ more)}
          other -> other
        end

      other ->
        other
    end
  end

  defp records(pieces), do: for({:record, text} <- pieces, do: text)
  defp bytes(pieces), do: Enum.map_join(pieces, fn {_kind, text} -> text end)

  @doc_text """
  \uFEFF<?xml version="1.0"?>
  <!-- the orders -->
  <ns:orders xmlns:ns="urn:o" count="3">
    <ns:order id="1" note="a > b"><item>x</item></ns:order>
    <!-- between -->
    <order id='2'/>
    <order><![CDATA[</order><order>]]><?pi </order>?><!-- </order> --></order>
  </ns:orders>
  <!-- after -->
  """

  test "hands over the root's children and every other byte as it came" do
    assert {:ok, records, bytes} = run([@doc_text])
    assert bytes == @doc_text

    assert records == [
             ~s(<ns:order id="1" note="a > b"><item>x</item></ns:order>),
             ~s(<order id='2'/>),
             "<order><![CDATA[</order><order>]]><?pi </order>?><!-- </order> --></order>"
           ]
  end

  test "gives the same records and bytes however the body is cut" do
    {:ok, records, bytes} = run([@doc_text])
    n = byte_size(@doc_text)

    for i <- 0..n//3, j <- i..n//5 do
      pieces = [
        binary_part(@doc_text, 0, i),
        binary_part(@doc_text, i, j - i),
        binary_part(@doc_text, j, n - j)
      ]

      assert {:ok, ^records, ^bytes} = run(pieces), inspect(pieces)
    end
  end

  # Every construct is incomplete for many pieces in a row: the search
  # resumes where it stopped, and the result is the same.
  test "gives the same records and bytes fed a byte at a time" do
    {:ok, records, bytes} = run([@doc_text])
    assert {:ok, ^records, ^bytes} = run(for <<byte <- @doc_text>>, do: <<byte>>)
  end

  test "a root without children, or self-closing, has no records" do
    assert {:ok, [], "<a></a>"} = run(["<a></a>"])
    assert {:ok, [], "<a/>"} = run(["<a/>"])
    assert {:ok, [], "<a> text </a>"} = run(["<a> text </a>"])
  end

  test "a body that is not XML is told apart with every byte" do
    assert {:not_xml, "  [1]"} = XmlRecordStream.feed(XmlRecordStream.new(), "  [1]")
    {:ok, [], st} = XmlRecordStream.feed(XmlRecordStream.new(), "  ")
    assert {:not_xml, "  {}"} = XmlRecordStream.feed(st, "{}")
    assert :not_xml = XmlRecordStream.finish(st)
  end

  test "a record, or what waits outside one, over the cap is refused" do
    small = XmlRecordStream.new(max_element_bytes: 16)

    assert {:ok, [{:text, "<a>"}, {:record, "<b>12345</b>"}], _st} =
             XmlRecordStream.feed(small, "<a><b>12345</b>")

    {:ok, [{:text, "<a>"}], st} = XmlRecordStream.feed(small, "<a><b>1234")
    assert {:error, :element_too_large} = XmlRecordStream.feed(st, "5678901234")

    {:ok, [{:text, "<a>"}], st} = XmlRecordStream.feed(small, "<a><!-- 12345")
    assert {:error, :element_too_large} = XmlRecordStream.feed(st, "6789012")
  end

  test "the document's shape is judged" do
    assert {:error, :doctype} = run(["<!DOCTYPE a><a/>"])
    assert {:error, :text_before_root} = run([~s(<?xml version="1.0"?>x<a/>)])
    assert {:error, :text_after_root} = run(["<a/>x"])
    assert {:error, :text_after_root} = run(["<a></a><b/>"])
    assert {:error, :bad_nesting} = run(["<a><b/></c>"])
    assert {:error, :root_not_closed} = run(["<a><b/>"])
    assert {:error, :root_not_closed} = run(["<a><b>"])
    assert {:error, :no_root} = run(["<?xml version=\"1.0\"?>"])
    assert {:error, :not_well_formed} = run(["<a><b <c/></a>"])
    assert {:error, :not_well_formed} = run(["<a/><!-- open"])
  end
end
