defmodule AlterneraProxy.Pipelines.ApiDefinitions.BasePath do
  @moduledoc """
  An API definition's base path (`ApiDefinition.base_path`), as OpenAPI's
  `servers[].url` path: the document's paths are written after it
  (`/items` under `/erp-sapi/v1` is the request path
  `/erp-sapi/v1/items`). Without one, the paths are the request
  paths.

    * `normalize/1` is what a save stores: a leading `/`, no trailing `/`,
      and nil for none (blank or `/`).
    * `valid?/1` refuses what is not a literal path (a `{parameter}`, a
      query, a fragment, an empty segment).
    * `join/2` puts it before a document path, the way the drift report
      and a pipeline made for an operation read it; `strip/2` takes it off
      a pipeline's template, the way Generate writes it.
    * `under?/2` says whether a pipeline's path conditions can match a
      request under it, from the facts the matcher's clause heads take
      from them (`Matching.Heads`): no path condition, a prefix that the
      base path is under (`/`, `/erp-sapi`) or one under the base path, an
      exact path under it.
    * `from_servers/1` reads one from an imported document's `servers`.
    * `suggest/1` guesses one from a pipeline's path template, for a
      definition generated from that pipeline.
  """

  alias AlterneraProxy.Matching.Heads
  alias AlterneraProxy.Pipelines.ApiDefinitions.PathInference

  @segment ~r/\A[A-Za-z0-9._~!$&'()*+,;=:@%-]+\z/

  @doc "The stored form: `/a/b`, or nil for none."
  @spec normalize(term()) :: String.t() | nil
  def normalize(nil), do: nil

  def normalize(path) when is_binary(path) do
    case path |> String.trim() |> String.trim("/") do
      "" -> nil
      inner -> "/" <> inner
    end
  end

  def normalize(_other), do: nil

  @doc "Whether `path` (normalized, or nil) is a literal path of one or more segments."
  @spec valid?(String.t() | nil) :: boolean()
  def valid?(nil), do: true

  def valid?("/" <> inner) do
    inner |> String.split("/") |> Enum.all?(&Regex.match?(@segment, &1))
  end

  def valid?(_path), do: false

  @doc """
  A base path guessed from a path `template` (nil for none): its literal
  segments up to and including the last namespace segment
  (`PathInference.namespace?/1`) before the first parameter, when at
  least one segment follows it. `/erp-sapi/v1/items/{id}` gives
  `/erp-sapi/v1`, `/api/orders` gives `/api`, `/orders/{orderId}` and
  `/api/v1` give nil.
  """
  @spec suggest(String.t() | nil) :: String.t() | nil
  def suggest(template) when is_binary(template) do
    segments = template |> String.split("/", trim: true)
    literals = Enum.take_while(segments, &(not String.contains?(&1, ["{", "}"])))

    case literals
         |> Enum.with_index()
         |> Enum.filter(fn {s, _} -> PathInference.namespace?(s) end) do
      [] ->
        nil

      namespaces ->
        {_segment, last} = List.last(namespaces)

        if last + 1 < length(segments),
          do: "/" <> Enum.join(Enum.take(literals, last + 1), "/"),
          else: nil
    end
  end

  def suggest(_template), do: nil

  @doc "The request path of document path `path` under `base`."
  @spec join(String.t() | nil, String.t()) :: String.t()
  def join(nil, path), do: path
  def join(base, "/"), do: base <> "/"
  def join(base, path), do: base <> path

  @doc """
  `template` with `base` taken off: `{:ok, path}`, `"/"` for the base path
  itself, or `:outside` when it is not under it.
  """
  @spec strip(String.t() | nil, String.t()) :: {:ok, String.t()} | :outside
  def strip(nil, template), do: {:ok, template}

  def strip(base, template) do
    cond do
      template in [base, base <> "/"] ->
        {:ok, "/"}

      String.starts_with?(template, base <> "/") ->
        {:ok, String.replace_prefix(template, base, "")}

      true ->
        :outside
    end
  end

  @doc "Whether `pipeline` can match a request whose path is under `base`."
  @spec under?(map(), String.t() | nil) :: boolean()
  def under?(_pipeline, nil), do: true

  def under?(pipeline, "/" <> base) do
    case Heads.heads(Map.get(pipeline, :conditions), nil, slots: [:path]).path do
      {:equals, path} ->
        path == base or String.starts_with?(path, base <> "/")

      {:starts_with, prefix} ->
        # A prefix the base path is under (`erp-sapi/`, ``), or one under
        # the base path (`erp-sapi/v1/items/`).
        String.starts_with?(base <> "/", prefix) or prefix == base or
          String.starts_with?(prefix, base <> "/")

      _any ->
        true
    end
  end

  @doc """
  The base path an imported document's `servers` give: the path of their
  URLs (`https://api.example.com/v1` or `/v1`) when every server has the
  same one. nil when there are no servers, they disagree, a URL's path
  has a variable (one in its host does not count), or the path is `/`.
  """
  @spec from_servers(map()) :: String.t() | nil
  def from_servers(%{"servers" => [_ | _] = servers}) do
    paths =
      servers
      |> Enum.map(fn
        %{"url" => url} when is_binary(url) ->
          url_path(url)

        _other ->
          :variable
      end)
      |> Enum.uniq()

    case paths do
      [path] when is_binary(path) -> if valid?(path), do: path
      _none_or_many -> nil
    end
  end

  def from_servers(_document), do: nil

  # The path of a server URL, after its scheme and authority: a variable
  # there (`https://{region}.api.example.com/v1`) does not matter, one in
  # the path does.
  defp url_path(url) do
    path = Regex.replace(~r{\A(?:[A-Za-z][A-Za-z0-9+.-]*:)?//[^/?#]*}, url, "")
    path = path |> String.split(["?", "#"], parts: 2) |> hd()

    if String.contains?(path, "{"), do: :variable, else: normalize(path)
  end
end
