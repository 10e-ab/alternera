defmodule Alternera.Landscape.PictureFile do
  @moduledoc """
  Checks an uploaded picture before `Landscape.PictureImage` stores it.

  The browser crops a PNG or JPEG to a square and scales it to at most
  256 px before it is sent (`PictureSetting` hook); this module checks
  what arrived rather than trusting the browser:

    * the type is read from the bytes, not from what the browser claims;
    * a system takes a PNG, a JPEG or an SVG of at most 256 KB, a person
      a PNG or a JPEG of at most 1 MB;
    * a PNG or a JPEG must be square and at most 256 px a side;
    * an SVG is rebuilt from an allowlist of elements and attributes: no
      scripts, no event handlers, no `foreignObject`, no link or style
      that reaches outside the file (only `#fragment` references and
      embedded raster `data:` images), and no DOCTYPE or entity at all.

  The image is also served with a policy that runs nothing
  (`AlterneraWeb.PictureController`) and shown only through `<img>` and
  SVG `<image>`, which never run a script; the cleaning is the first of
  those walls, not the only one.
  """

  @system_limit 256 * 1024
  @person_limit 1024 * 1024
  @max_side 256

  @type checked :: %{content_type: String.t(), data: binary(), digest: String.t()}

  @doc "The most bytes a system's image may have."
  def system_limit, do: @system_limit

  @doc "The most bytes a person's photo may have."
  def person_limit, do: @person_limit

  @doc "The longest side a stored PNG or JPEG may have."
  def max_side, do: @max_side

  @doc """
  Checks `data` as the picture of a `:system` or a `:person`: the cleaned
  image with its content type and digest, or why it is refused.
  """
  @spec check(binary(), :system | :person) :: {:ok, checked()} | {:error, String.t()}
  def check(data, owner) when is_binary(data) and owner in [:system, :person] do
    limit = if owner == :system, do: @system_limit, else: @person_limit

    with :ok <- check_size(data, limit),
         {:ok, type} <- sniff(data, owner),
         {:ok, data} <- prepare(type, data) do
      {:ok, %{content_type: type, data: data, digest: digest(data)}}
    end
  end

  def check(_data, _owner), do: {:error, "is not a file"}

  @doc "The first 16 hex digits of the SHA-256 of `data`."
  @spec digest(binary()) :: String.t()
  def digest(data),
    do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower) |> binary_part(0, 16)

  defp check_size(data, limit) do
    cond do
      byte_size(data) == 0 -> {:error, "is empty"}
      byte_size(data) > limit -> {:error, "is larger than #{div(limit, 1024)} KB"}
      true -> :ok
    end
  end

  defp sniff(<<0x89, "PNG", 13, 10, 26, 10, _::binary>>, _owner), do: {:ok, "image/png"}
  defp sniff(<<0xFF, 0xD8, 0xFF, _::binary>>, _owner), do: {:ok, "image/jpeg"}

  defp sniff(data, :system) do
    if svg?(data), do: {:ok, "image/svg+xml"}, else: {:error, "is not a PNG, JPEG or SVG"}
  end

  defp sniff(_data, :person), do: {:error, "is not a PNG or JPEG"}

  defp svg?(data) do
    String.valid?(data) and
      Regex.match?(~r/<svg[\s>]/i, binary_part(data, 0, min(4096, byte_size(data))))
  end

  defp prepare("image/svg+xml", data), do: clean_svg(data)

  defp prepare(type, data) do
    case dimensions(type, data) do
      {:ok, {side, side}} when side <= @max_side ->
        {:ok, data}

      {:ok, {_w, _h} = size} when elem(size, 0) != elem(size, 1) ->
        {:error, "is not square"}

      {:ok, _size} ->
        {:error, "is larger than #{@max_side} px"}

      :error ->
        {:error, "could not be read as an image"}
    end
  end

  @doc "The width and height of a PNG or a JPEG, read from its header."
  @spec dimensions(String.t(), binary()) :: {:ok, {pos_integer(), pos_integer()}} | :error
  def dimensions("image/png", <<_sig::binary-8, _len::32, "IHDR", w::32, h::32, _::binary>>)
      when w > 0 and h > 0,
      do: {:ok, {w, h}}

  def dimensions("image/jpeg", <<0xFF, 0xD8, rest::binary>>), do: jpeg_size(rest)
  def dimensions(_type, _data), do: :error

  # Walks the JPEG's segments to the first start-of-frame, which holds the size.
  defp jpeg_size(<<0xFF, 0xFF, rest::binary>>), do: jpeg_size(<<0xFF, rest::binary>>)

  defp jpeg_size(<<0xFF, marker, _len::16, _precision, h::16, w::16, _::binary>>)
       when marker in [
              0xC0,
              0xC1,
              0xC2,
              0xC3,
              0xC5,
              0xC6,
              0xC7,
              0xC9,
              0xCA,
              0xCB,
              0xCD,
              0xCE,
              0xCF
            ] and
              w > 0 and h > 0,
       do: {:ok, {w, h}}

  defp jpeg_size(<<0xFF, marker, len::16, rest::binary>>)
       when marker not in [0xD8, 0xD9, 0xDA] and len >= 2 do
    skip = len - 2

    case rest do
      <<_::binary-size(^skip), next::binary>> -> jpeg_size(next)
      _ -> :error
    end
  end

  defp jpeg_size(_data), do: :error

  # ---- SVG cleaning

  @svg_elements ~w(svg g defs symbol use title desc path rect circle ellipse line polyline
                   polygon text tspan textPath linearGradient radialGradient stop clipPath mask
                   pattern image marker filter style feBlend feColorMatrix feComponentTransfer
                   feComposite feDropShadow feFlood feFuncA feFuncB feFuncG feFuncR
                   feGaussianBlur feMerge feMergeNode feMorphology feOffset)

  @token ~r/\A(?:<!--.*?-->|<\?.*?\?>|<!\[CDATA\[(.*?)\]\]>|<\/\s*([A-Za-z][\w:.-]*)\s*>|<([A-Za-z][\w:.-]*)((?:\s+[^\s=\/>]+\s*=\s*(?:"[^"]*"|'[^']*'))*)\s*(\/?)>|[^<]+)/s

  @attribute ~r/([^\s=\/>]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/

  @doc """
  An SVG rebuilt from its allowed elements and attributes, or why it is
  refused. Exposed for tests; `check/2` calls it.
  """
  @spec clean_svg(binary()) :: {:ok, binary()} | {:error, String.t()}
  def clean_svg(text) do
    cond do
      not String.valid?(text) ->
        {:error, "is not a text SVG"}

      Regex.match?(~r/<!(DOCTYPE|ENTITY)/i, text) ->
        {:error, "has a DOCTYPE or an entity, which an SVG here may not have"}

      true ->
        text |> String.trim() |> walk([], [], false)
    end
  end

  # `out` is reversed iodata; `stack` the open elements as {name, kept?}.
  defp walk("", out, [], true), do: {:ok, out |> Enum.reverse() |> IO.iodata_to_binary()}
  defp walk("", _out, [], false), do: {:error, "has no <svg> element"}
  defp walk("", _out, _stack, _seen), do: {:error, "is not complete: an element is not closed"}

  defp walk(text, out, stack, seen) do
    case Regex.run(@token, text, capture: :all) do
      nil ->
        {:error, "could not be read as SVG"}

      [whole | groups] ->
        rest = binary_part(text, byte_size(whole), byte_size(text) - byte_size(whole))

        case token(whole, groups) do
          :skip ->
            walk(rest, out, stack, seen)

          {:text, body} ->
            walk(rest, text_out(out, stack, body), stack, seen)

          {:close, name} ->
            close(rest, out, stack, seen, name)

          {:open, name, attrs, self_closing?} ->
            open(rest, out, stack, seen, name, attrs, self_closing?)
        end
    end
  end

  defp token("<!--" <> _, _groups), do: :skip
  defp token("<?" <> _, _groups), do: :skip
  defp token("<![CDATA[" <> _, [cdata | _]), do: {:text, escape_text(cdata)}
  defp token("</" <> _, [_cdata, name | _]), do: {:close, name}

  defp token("<" <> _, [_cdata, _close, name, attrs, slash]),
    do: {:open, name, attrs, slash == "/"}

  defp token(text, _groups), do: {:text, keep_entities(text)}

  defp close(rest, out, [{name, kept} | below], seen, name) do
    out = if kept, do: ["</#{name}>" | out], else: out
    walk(rest, out, below, seen)
  end

  defp close(_rest, _out, _stack, _seen, name),
    do: {:error, "is not well formed: </#{name}> closes nothing open"}

  defp open(_rest, _out, [], true, _name, _attrs, _self_closing?),
    do: {:error, "has more than one root element"}

  defp open(_rest, _out, [], false, name, _attrs, _self_closing?) when name != "svg",
    do: {:error, "does not start with an <svg> element"}

  defp open(rest, out, stack, _seen, name, attrs, self_closing?) do
    kept = name in @svg_elements and kept_all?(stack)

    if name == "style" and kept and not self_closing? do
      style(rest, "", [open_tag(name, attrs, false, false) | out], stack)
    else
      out = if kept, do: [open_tag(name, attrs, stack == [], self_closing?) | out], else: out
      stack = if self_closing?, do: stack, else: [{name, kept} | stack]
      walk(rest, out, stack, true)
    end
  end

  # A style's text is every text and CDATA piece up to its closing tag, put
  # together as a parser puts them: a comment inside a word (`@imp<!-- -->ort`)
  # leaves the word. It is checked once, whole, its entities decoded
  # (`&#64;import` is `@import`), and written out from that decoded text,
  # escaped again, so what is kept is exactly what was checked.
  defp style("", _css, _out, _stack),
    do: {:error, "is not complete: an element is not closed"}

  defp style(text, css, out, stack) do
    case Regex.run(@token, text, capture: :all) do
      nil ->
        {:error, "could not be read as SVG"}

      [whole | groups] ->
        rest = binary_part(text, byte_size(whole), byte_size(text) - byte_size(whole))
        style_token(token(whole, groups), rest, css, out, stack)
    end
  end

  defp style_token(:skip, rest, css, out, stack), do: style(rest, css, out, stack)

  defp style_token({:text, piece}, rest, css, out, stack),
    do: style(rest, css <> unescape(piece), out, stack)

  defp style_token({:close, "style"}, rest, css, out, stack) do
    out = if safe_css?(css), do: [escape_text(css) | out], else: out
    walk(rest, ["</style>" | out], stack, true)
  end

  defp style_token(_tag, _rest, _css, _out, _stack),
    do: {:error, "has an element inside a <style>"}

  defp open_tag(name, attrs, root?, self_closing?),
    do: ["<", name, clean_attributes(name, attrs, root?), if(self_closing?, do: "/>", else: ">")]

  # An entry's flag is true only when the element and every one around it
  # are kept (`open/7` sets it so), so the innermost one answers for all
  # in constant time: a deeply nested file costs no more per tag.
  defp kept_all?([]), do: true
  defp kept_all?([{_name, kept} | _]), do: kept

  defp text_out(out, stack, body) do
    if stack != [] and kept_all?(stack), do: [body | out], else: out
  end

  defp clean_attributes(_element, attrs, root?) do
    kept =
      for [_, name | values] <- Regex.scan(@attribute, attrs),
          value = values |> Enum.reject(&(&1 == "")) |> List.first() || "",
          value = unescape(value),
          keep_attribute?(name, value),
          do: {name, value}

    kept = if root?, do: square(kept), else: kept

    kept =
      if root? and not List.keymember?(kept, "xmlns", 0),
        do: [{"xmlns", "http://www.w3.org/2000/svg"} | kept],
        else: kept

    kept =
      if root? and Enum.any?(kept, &String.starts_with?(elem(&1, 0), "xlink:")) and
           not List.keymember?(kept, "xmlns:xlink", 0),
         do: kept ++ [{"xmlns:xlink", "http://www.w3.org/1999/xlink"}],
         else: kept

    Enum.map(kept, fn {name, value} -> [" ", name, "=\"", escape_attr(value), "\""] end)
  end

  # The root's drawing widened to a square around its middle, so a logo
  # that is wider than tall sits whole and centred in a square picture
  # instead of being cut or squeezed. The box is the root's `viewBox`, else
  # its `width` and `height` in px, else the 300 × 150 a browser takes for
  # an SVG that states neither. The file states a 256 px square size.
  defp square(attrs) do
    {minx, miny, w, h} = view_box(attrs) || sized_box(attrs) || {0.0, 0.0, 300.0, 150.0}
    side = max(w, h)

    box =
      [minx - (side - w) / 2, miny - (side - h) / 2, side, side]
      |> Enum.map_join(" ", &number/1)

    attrs
    |> Enum.reject(fn {name, _} ->
      String.downcase(name) in ["viewbox", "width", "height", "preserveaspectratio"]
    end)
    |> Kernel.++([
      {"viewBox", box},
      {"width", "256"},
      {"height", "256"},
      {"preserveAspectRatio", "xMidYMid meet"}
    ])
  end

  defp view_box(attrs) do
    with {_, value} <- List.keyfind(attrs, "viewBox", 0),
         [minx, miny, w, h] <- value |> String.split(~r/[\s,]+/, trim: true) |> numbers(),
         true <- w > 0 and h > 0 do
      {minx, miny, w, h}
    else
      _ -> nil
    end
  end

  defp sized_box(attrs) do
    with {_, width} <- List.keyfind(attrs, "width", 0),
         {_, height} <- List.keyfind(attrs, "height", 0),
         [w, h] <-
           numbers([String.trim_trailing(width, "px"), String.trim_trailing(height, "px")]),
         true <- w > 0 and h > 0 do
      {0.0, 0.0, w, h}
    else
      _ -> nil
    end
  end

  defp numbers(texts) do
    parsed = Enum.map(texts, &Float.parse(String.trim(&1)))
    if Enum.all?(parsed, &match?({_, ""}, &1)), do: Enum.map(parsed, &elem(&1, 0)), else: nil
  end

  defp number(x) when x == trunc(x), do: Integer.to_string(trunc(x))
  defp number(x), do: :erlang.float_to_binary(x, [:compact, decimals: 4])

  defp keep_attribute?(name, value) do
    lower = String.downcase(name)

    cond do
      not Regex.match?(~r/\A[A-Za-z][A-Za-z0-9:_.-]*\z/, name) -> false
      String.starts_with?(lower, "on") -> false
      lower == "xmlns" -> value == "http://www.w3.org/2000/svg"
      lower == "xmlns:xlink" -> value == "http://www.w3.org/1999/xlink"
      String.starts_with?(lower, "xmlns") -> false
      lower in ["href", "xlink:href"] -> safe_href?(value)
      String.contains?(String.downcase(value), "javascript:") -> false
      lower == "style" -> safe_css?(value)
      true -> safe_urls?(value)
    end
  end

  defp safe_href?("#" <> _), do: true

  defp safe_href?(value),
    do: Regex.match?(~r/\Adata:image\/(png|jpeg|gif|webp);base64,[A-Za-z0-9+\/=\s]*\z/, value)

  # A backslash is refused outright: CSS escapes any character with one
  # (`\40 import` is `@import`, `u\72l(` is `url(`), which no plain-text
  # check below would see, and a logo's style has no need of it.
  defp safe_css?(css) do
    lower = String.downcase(css)

    not String.contains?(css, "\\") and
      not String.contains?(lower, [
        "@import",
        "image-set(",
        "src(",
        "expression(",
        "javascript:",
        "behavior:",
        "-moz-binding"
      ]) and
      safe_urls?(css)
  end

  @url_target ~r/url\(\s*['"]?([^)'"]*)/i

  # Every url(…) points inside the file.
  defp safe_urls?(value) do
    Regex.scan(@url_target, value, capture: :all_but_first)
    |> Enum.all?(fn [target] -> String.starts_with?(String.trim(target), "#") end)
  end

  defp keep_entities(text),
    do: String.replace(text, ~r/&(?!(?:amp|lt|gt|quot|apos|#\d+|#x[0-9a-fA-F]+);)/, "&amp;")

  defp escape_text(text),
    do:
      text
      |> String.replace("&", "&amp;")
      |> String.replace("<", "&lt;")
      |> String.replace(">", "&gt;")

  defp escape_attr(value),
    do:
      value
      |> String.replace("&", "&amp;")
      |> String.replace("\"", "&quot;")
      |> String.replace("<", "&lt;")
      |> String.replace(">", "&gt;")

  defp unescape(value) do
    value
    |> String.replace(~r/&#x([0-9a-fA-F]+);/, fn match ->
      [_, hex] = Regex.run(~r/&#x([0-9a-fA-F]+);/, match)
      codepoint(String.to_integer(hex, 16))
    end)
    |> String.replace(~r/&#(\d+);/, fn match ->
      [_, dec] = Regex.run(~r/&#(\d+);/, match)
      codepoint(String.to_integer(dec))
    end)
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&apos;", "'")
    |> String.replace("&amp;", "&")
  end

  defp codepoint(n) when n in 0x20..0x10FFFF and n not in 0xD800..0xDFFF, do: <<n::utf8>>
  defp codepoint(_n), do: ""
end
