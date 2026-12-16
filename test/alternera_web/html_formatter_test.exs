defmodule AlterneraWeb.HtmlFormatterTest do
  @moduledoc """
  `prettify_html/1` runs in the LiveView that renders a recorded body, and
  the body is whatever a client or upstream sent. Its tokenizer is linear:
  a body of unterminated `<` (or `<"`) used to cost the square of its
  length, tens of seconds of a scheduler at the 64 KiB inline threshold.
  """
  use ExUnit.Case, async: true

  alias AlterneraWeb.HtmlFormatter

  doctest AlterneraWeb.HtmlFormatter

  test "formats nested tags, attributes with quoted >, comments and void elements" do
    html = ~s(<div class="a>b"><!-- note --><p>Hi</p><br><img src='x>y'/></div>)

    assert {:ok, pretty} = HtmlFormatter.prettify_html(html)

    assert pretty ==
             Enum.join(
               [
                 ~s(\n<div class="a>b">),
                 "\n  <!-- note -->",
                 "\n  <p>Hi",
                 "\n  </p>",
                 "\n  <br>",
                 "\n  <img src='x>y'/>",
                 "\n</div>"
               ],
               ""
             )
  end

  test "an unterminated tag and comment become text" do
    assert {:ok, pretty} = HtmlFormatter.prettify_html("<p>a</p><b class=\"x>")
    assert pretty =~ "<p>a"
    assert pretty =~ ~s(<b class="x>)

    assert {:ok, pretty} = HtmlFormatter.prettify_html("<p>a</p><!-- open <i>b</i>")
    assert pretty =~ "<i>b"
    assert pretty =~ "</i>"
  end

  for {name, body} <- [
        {"unterminated <", "<>" <> String.duplicate("<", 65_000)},
        {"unterminated <\"", "<>" <> String.duplicate("<\"", 32_500)},
        {"unterminated <!--", "<>" <> String.duplicate("<!--", 16_000)}
      ] do
    test "a body of #{name} is prettified in linear time" do
      {us, result} = :timer.tc(fn -> HtmlFormatter.prettify_html(unquote(body)) end)
      assert {:ok, _} = result
      assert us < 500_000, "took #{div(us, 1000)} ms"
    end
  end

  test "a body over the cap or not valid UTF-8 is not prettified" do
    assert :error =
             HtmlFormatter.prettify_html("<p>" <> String.duplicate("a", 1_048_576) <> "</p>")

    assert :error = HtmlFormatter.prettify_html(<<"<p>", 0xFF, "</p>">>)
  end
end
