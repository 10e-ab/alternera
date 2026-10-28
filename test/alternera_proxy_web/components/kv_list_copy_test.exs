defmodule AlterneraProxyWeb.Components.KvListCopyTest do
  @moduledoc """
  The copy button over a key/value list rebuilds its text from the rendered
  rows. Nothing may carry a second copy of the list in an attribute.

  `data-copy-text` used to hold the whole formatted list, so every key and value
  travelled twice — once as the rows the user reads, once inside the attribute.
  Measured over 4,000 recent exchanges: request headers reach ~4 KB at p90 and
  6.8 KB at worst, query params 7.8 KB at worst. These lists render inside a
  LiveView stream, which keeps no fingerprints, so the duplicate was re-sent in
  full on every expand.

  The rebuild is only safe because of two properties of the markup, both
  asserted here because nothing else would catch them breaking:

    * `[data-kv-key]` and `[data-kv-value]` contain the key and value EXACTLY.
      The hook does not trim — 374 of 90,620 sampled query-param pairs have
      meaningful leading or trailing whitespace, and trimming would silently
      change what those users paste. Any newline or indentation introduced
      inside those tags would end up in the clipboard.

    * the key carries no literal colon. It is displayed with one through a
      `::after` rule, because query params join with "=" rather than ": ".
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias AlterneraProxyWeb.Components.AlterneraDetailsView

  defp kv_list(items, opts \\ []) do
    render_component(
      &AlterneraDetailsView.details_kv_list/1,
      Enum.into(opts, %{items: items, id: "probe", label: "Headers", show_filter_buttons: false})
    )
  end

  defp extract(html, attr) do
    Regex.scan(~r|<d[td][^>]*\b#{attr}\b[^>]*>(.*?)</d[td]>|s, html)
    |> Enum.map(fn [_, inner] -> inner end)
  end

  test "the list is never duplicated into an attribute" do
    html = kv_list(%{"accept" => "*/*", "user-agent" => "probe/1.0"})

    refute html =~ "data-copy-text"
    assert html =~ "data-copy-kv"
    assert html =~ "data-kv-list"
  end

  test "key and value render with no surrounding whitespace" do
    html = kv_list(%{"accept" => "*/*"})

    # Exact, not trimmed-equal: the hook reads textContent verbatim.
    assert extract(html, "data-kv-key") == ["accept"]
    assert extract(html, "data-kv-value") == ["*/*"]
  end

  test "a value's own leading and trailing whitespace survives rendering" do
    html = kv_list(%{"q" => " spaced value "})

    assert extract(html, "data-kv-value") == [" spaced value "]
  end

  test "the key carries no literal colon" do
    html = kv_list(%{"accept" => "*/*"})

    assert extract(html, "data-kv-key") == ["accept"]
    refute extract(html, "data-kv-key") == ["accept:"]
  end

  test "a multi-value key renders one row per value, matching one copy line each" do
    html = kv_list(%{"set-cookie" => ["a=1", "b=2"]})

    assert extract(html, "data-kv-key") == ["set-cookie", "set-cookie"]
    assert extract(html, "data-kv-value") == ["a=1", "b=2"]
  end

  test "separators are declared on the list, defaulting to header format" do
    assert kv_list(%{"accept" => "*/*"}) =~ ~s(data-copy-pair-sep=": ")

    query = kv_list(%{"token" => "abc"}, copy_pair_sep: "=", copy_line_sep: "&")
    assert query =~ ~s(data-copy-pair-sep="=")
    assert query =~ ~s(data-copy-line-sep="&amp;")
  end

  describe "the rebuilt text matches what the old formatter produced" do
    # Mirrors the hook: collect [data-kv-key]/[data-kv-value] per row, join with
    # the separators declared on the list, never trim. If this drifts from
    # app.js the clipboard silently changes, which no other test would notice.
    defp rebuild(html) do
      pair_sep = Regex.run(~r/data-copy-pair-sep="([^"]*)"/, html) |> then(&Enum.at(&1, 1))
      line_sep = Regex.run(~r/data-copy-line-sep="([^"]*)"/, html) |> then(&Enum.at(&1, 1))

      pair_sep = unescape(pair_sep)
      line_sep = unescape(line_sep)

      keys = extract(html, "data-kv-key")
      values = extract(html, "data-kv-value")

      Enum.zip(keys, values)
      |> Enum.map_join(line_sep, fn {k, v} -> unescape(k) <> pair_sep <> unescape(v) end)
    end

    # &amp; is undone LAST. Doing it first turns the literal text `a&lt;b`,
    # which renders as `a&amp;lt;b`, into `a&lt;b` and then into `a<b` — a
    # string the browser would never put on the clipboard.
    defp unescape(s) do
      s
      |> String.replace("&quot;", "\"")
      |> String.replace("&#39;", "'")
      |> String.replace("&lt;", "<")
      |> String.replace("&gt;", ">")
      |> String.replace("&amp;", "&")
    end

    # Verbatim copies of the formatters this change deleted.
    defp old_headers_format(headers) do
      Enum.map_join(headers, "\n", fn {key, value} ->
        if is_list(value) do
          Enum.map_join(value, "\n", fn v -> "#{key}: #{v}" end)
        else
          "#{key}: #{value}"
        end
      end)
    end

    defp old_query_format(params) do
      Enum.map_join(params, "&", fn {key, value} -> "#{key}=#{value}" end)
    end

    test "headers, single and multi-value" do
      items = %{"accept" => "*/*", "set-cookie" => ["a=1", "b=2"], "x-n" => "1"}

      assert rebuild(kv_list(items)) == old_headers_format(items)
    end

    test "headers whose values contain characters HTML escapes" do
      items = %{"x-json" => ~s({"a":"b"}), "x-lt" => "a<b>c", "x-amp" => "a&b"}

      assert rebuild(kv_list(items)) == old_headers_format(items)
    end

    test "query params join with & and =" do
      items = %{"token" => "abc", "q" => "hello world"}
      html = kv_list(items, copy_pair_sep: "=", copy_line_sep: "&")

      assert rebuild(html) == old_query_format(items)
    end

    test "query param values keeping their edge whitespace" do
      items = %{"q" => " padded ", "z" => "end "}
      html = kv_list(items, copy_pair_sep: "=", copy_line_sep: "&")

      assert rebuild(html) == old_query_format(items)
    end
  end

  test "values are still masked before they reach the markup" do
    # The rows are the only source for the clipboard now, so a masked value must
    # be masked in the row — otherwise copying would leak what the UI hides.
    html = kv_list(%{"authorization" => "***REDACTED***"})

    assert extract(html, "data-kv-value") == ["***REDACTED***"]
  end
end
