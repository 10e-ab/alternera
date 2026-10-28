defmodule AlterneraProxyWeb.UserDocs.HtmlTest do
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.UserDocs.Html

  test "escapes text and attribute values" do
    ast = [{"a", [{"href", ~s(/x?a=1&b="2")}], ["<b> & 'c'"], %{}}]

    assert Html.to_html(ast) ==
             ~s(<a href="/x?a=1&amp;b=&quot;2&quot;">&lt;b&gt; &amp; &#39;c&#39;</a>)
  end

  test "emits the text of a verbatim node unescaped, and nothing else" do
    ast = [{"pre", [{"class", "a\"b"}], [~s(<code class="x">1 &lt; 2</code>)], %{verbatim: true}}]

    assert Html.to_html(ast) == ~s(<pre class="a&quot;b"><code class="x">1 &lt; 2</code></pre>)
  end

  test "writes void elements without a closing tag and adds no whitespace" do
    ast = [{"p", [], ["a", {"br", [], [], %{}}, {"img", [{"src", "i.png"}], [], %{}}, "b"], %{}}]

    assert Html.to_html(ast) == ~s(<p>a<br><img src="i.png">b</p>)
  end

  test "writes comments line by line" do
    assert Html.to_html([{:comment, [], [" one", "two "], %{comment: true}}]) ==
             "<!-- one\ntwo -->"
  end
end
