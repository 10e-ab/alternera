defmodule AlterneraProxyWeb.PipelinesLive.FlowRequest do
  @moduledoc """
  The request the flow's Preview runs on, as the Request end lets it be
  changed (`FlowRequestForm`): method, URL, headers and body typed over the
  recorded ones, for the dry run only; the response stays the recorded one.

  Two parts of the preview hold it:

    * `request_base`, read once with the exchange (`base/3`): the recorded
      head as it is, for the dry run, and what `user` may see of the
      request (`shown`), which is all the form ever draws. The body is
      editable when it could be read, is text and is at most 256 KiB;
      otherwise `body_note` says why and the recorded body runs.
    * `edit.request` (`FlowInputs`): what the form last posted (`new/0`),
      each field nil while untouched, `headers` then the rows in order.

  A value the viewer sees masked must not replace the raw one by accident,
  and the raw one must never reach the browser. So `values/2`, what the dry
  run gets, compares the posted text with the *shown* text: a URL or body
  left as shown is not sent, a header row left as shown keeps the raw value,
  and only text that differs is used. A header the viewer is not shown at
  all stays as recorded. Masked text typed over deliberately is the viewer's
  own text.

  `Preview.run/3` takes the result as `inputs: %{request: …}`.
  """

  require Logger

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxy.Pipelines.PreviewInputs
  alias AlterneraProxy.Proxy.OriginalRequest
  alias AlterneraProxy.Proxy.RecordedBody
  alias AlterneraProxyWeb.PipelinesLive.Editor.PreviewFields

  # The largest body the form edits. A textarea holds its whole text in
  # the browser and posts it again on each change.
  @body_limit 256 * 1024

  @methods ~w(GET POST PUT PATCH DELETE HEAD OPTIONS)

  @type row :: %{String.t() => String.t()}

  @type base :: %{
          raw: %{method: String.t() | nil, headers: map()},
          shown: %{
            url: String.t(),
            headers: [row()],
            body: String.t() | nil
          },
          body_note: String.t() | nil
        }

  @type t :: %{
          method: String.t() | nil,
          url: String.t() | nil,
          headers: [row()] | nil,
          body: String.t() | nil
        }

  @doc "Nothing changed: every field as recorded."
  @spec new() :: t()
  def new, do: %{method: nil, url: nil, headers: nil, body: nil}

  @doc """
  What the form works from for the preview's exchange (`PreviewSetup`'s
  `exchange`, an `exchange_state`), as `user` sees it in `tenant_id`; nil
  without a readable exchange.
  """
  @spec base(term(), String.t() | nil, term()) :: base() | nil
  def base({:ok, exchange}, tenant_id, user) do
    scope = MaskingAccess.scope(user, tenant_id)
    head = recorded_head(exchange)
    headers = if is_map(head.headers), do: head.headers, else: %{}
    {body, note} = shown_body(exchange, tenant_id, scope)

    %{
      raw: %{method: head.method, headers: headers},
      shown: %{
        url: to_string(DataMasker.shown_url(head.url, tenant_id, scope)),
        headers: shown_rows(headers, tenant_id, scope),
        body: body
      },
      body_note: note
    }
  end

  def base(_gone_or_error, _tenant_id, _user), do: nil

  @doc "The method select's options: the usual ones and the recorded one."
  @spec methods(base()) :: [String.t()]
  def methods(%{raw: %{method: method}}) when is_binary(method),
    do: Enum.uniq(@methods ++ [String.upcase(method)])

  def methods(_base), do: @methods

  @doc """
  What the form shows: what was typed, else what the viewer may see of the
  recorded request. Never a raw value.
  """
  @spec fields(base(), t()) :: %{
          method: String.t(),
          url: String.t(),
          headers: [row()],
          body: String.t() | nil
        }
  def fields(base, request) do
    %{
      method: request.method || String.upcase(to_string(base.raw.method)),
      url: request.url || base.shown.url,
      headers: rows(base, request),
      body: request.body || base.shown.body
    }
  end

  @doc "The form as posted (`request[…]`): what it leaves out stays."
  @spec change(t(), map()) :: t()
  def change(request, params) do
    %{
      method: posted(params, "method", request.method),
      url: posted(params, "url", request.url),
      headers: posted_headers(params, request.headers),
      body: posted(params, "body", request.body)
    }
  end

  @doc "`request` with an empty header row after the rows shown."
  @spec add_header(base(), t()) :: t()
  def add_header(base, request),
    do: %{request | headers: rows(base, request) ++ [%{"name" => "", "value" => ""}]}

  @doc "`request` without the header row at `index` (as posted); :error for none."
  @spec remove_header(base(), t(), term()) :: {:ok, t()} | :error
  def remove_header(base, request, index) do
    rows = rows(base, request)

    case Integer.parse(to_string(index)) do
      {at, ""} when at >= 0 and at < length(rows) ->
        {:ok, %{request | headers: List.delete_at(rows, at)}}

      _other ->
        :error
    end
  end

  @doc """
  What the dry run takes (`Preview.run/3`'s `inputs` `request`): only what
  differs from the recorded request, so empty when nothing does.
  """
  @spec values(base() | nil, t()) :: map()
  def values(nil, _request), do: %{}

  def values(base, request) do
    %{}
    |> put_method(base, request.method)
    |> put_url(base, request.url)
    |> put_headers(base, request.headers)
    |> put_body(base, request.body)
  end

  @doc "Whether the preview's request differs from the recorded one."
  @spec edited?(map()) :: boolean()
  def edited?(%{request_base: %{} = base, edit: %{request: request}}),
    do: values(base, request) != %{}

  def edited?(_preview), do: false

  @doc "The method typed over the recorded one, nil when it is not changed."
  @spec method(map() | nil) :: String.t() | nil
  def method(%{request_base: %{} = base, edit: %{request: request}}),
    do: put_method(%{}, base, request.method)[:method]

  def method(_preview), do: nil

  @doc "The sentence under the URL when what is typed is not used, else nil."
  @spec url_note(base(), t()) :: String.t() | nil
  def url_note(base, %{url: url}) when is_binary(url) do
    if same_text?(url, base.shown.url) or full_url?(url),
      do: nil,
      else: "Not a full URL: the recorded URL runs."
  end

  def url_note(_base, _request), do: nil

  # As `Preview` starts from: the client's own head, else the recorded one.
  defp recorded_head(exchange) do
    OriginalRequest.of_exchange(exchange) ||
      %{
        method: Map.get(exchange, :method),
        url: Map.get(exchange, :url),
        headers: Map.get(exchange, :request_headers)
      }
  end

  defp shown_rows(headers, tenant_id, scope) do
    headers
    |> DataMasker.shown_headers(tenant_id, scope)
    |> Enum.map(fn {name, value} ->
      %{"name" => to_string(name), "value" => header_text(value)}
    end)
    |> Enum.sort_by(&String.downcase(&1["name"]))
  end

  defp header_text(values) when is_list(values),
    do: Enum.map_join(values, ", ", &PreviewInputs.text/1)

  defp header_text(value), do: PreviewInputs.text(value)

  # The body as the viewer may see it and nil, or nil and why the form does
  # not offer it. A body that was not recorded is an empty one to type into.
  defp shown_body(exchange, tenant_id, scope) do
    case RecordedBody.read(exchange, :request) do
      {:ok, body} when byte_size(body) > @body_limit ->
        {nil, "The body is over #{div(@body_limit, 1024)} KiB, too large to edit here."}

      {:ok, body} ->
        if String.printable?(body),
          do: {DataMasker.shown_body(body, tenant_id, scope), nil},
          else: {nil, "The body is not text."}

      {:error, :none} ->
        {"", nil}

      {:error, reason} ->
        Logger.warning(
          "Pipeline flow: the request body of exchange #{inspect(Map.get(exchange, :id))} " <>
            "not offered for editing: #{inspect(reason)}"
        )

        {nil, "The body " <> RecordedBody.describe(reason) <> "."}
    end
  end

  defp posted(params, key, kept) do
    case Map.get(params, key) do
      value when is_binary(value) -> value
      _none -> kept
    end
  end

  # The rows come as the context's do: `<index> => name, value`.
  defp posted_headers(%{"headers" => %{} = submitted}, _kept),
    do: PreviewFields.posted_context(submitted)

  defp posted_headers(_params, kept), do: kept

  defp rows(_base, %{headers: rows}) when is_list(rows), do: rows
  defp rows(base, _request), do: base.shown.headers

  defp put_method(values, _base, nil), do: values

  defp put_method(values, base, typed) do
    method = typed |> String.trim() |> String.upcase()

    if method == "" or method == String.upcase(to_string(base.raw.method)),
      do: values,
      else: Map.put(values, :method, method)
  end

  defp put_url(values, _base, nil), do: values

  defp put_url(values, base, typed) do
    if not same_text?(typed, base.shown.url) and full_url?(typed),
      do: Map.put(values, :url, String.trim(typed)),
      else: values
  end

  defp full_url?(text) do
    case URI.parse(String.trim(text)) do
      %URI{scheme: scheme, host: host}
      when is_binary(scheme) and scheme != "" and is_binary(host) and host != "" ->
        true

      _other ->
        false
    end
  end

  defp put_headers(values, _base, nil), do: values

  defp put_headers(values, base, rows) do
    shown = Map.new(base.shown.headers, &{header_name(&1), &1["value"]})
    typed = for row <- rows, name = header_name(row), name != "", into: %{}, do: {name, row}
    raw = Map.new(base.raw.headers, fn {name, value} -> {header_name(name), value} end)

    if same_headers?(typed, shown) do
      values
    else
      # What the viewer is not shown stays, for it could not be meant to go.
      hidden = Map.drop(raw, Map.keys(shown))
      Map.put(values, :headers, Map.merge(hidden, run_headers(typed, shown, raw)))
    end
  end

  defp same_headers?(typed, shown) do
    Map.keys(typed) == Map.keys(shown) and
      Enum.all?(typed, fn {name, row} -> same_text?(row["value"], Map.fetch!(shown, name)) end)
  end

  defp run_headers(typed, shown, raw) do
    Map.new(typed, fn {name, row} ->
      if Map.has_key?(shown, name) and same_text?(row["value"], Map.fetch!(shown, name)),
        do: {name, Map.get(raw, name, row["value"])},
        else: {name, row["value"]}
    end)
  end

  defp header_name(%{"name" => name}), do: header_name(name)
  defp header_name(name), do: name |> to_string() |> String.trim() |> String.downcase()

  defp put_body(values, _base, nil), do: values
  defp put_body(values, %{shown: %{body: nil}}, _typed), do: values

  defp put_body(values, base, typed) do
    if lines(typed) == lines(base.shown.body),
      do: values,
      else: Map.put(values, :body, typed)
  end

  # A textarea gives its lines back with a bare LF, whatever the recording
  # held: not a change.
  defp lines(text), do: String.replace(text, "\r\n", "\n")

  defp same_text?(typed, shown), do: String.trim(typed) == String.trim(shown)
end
