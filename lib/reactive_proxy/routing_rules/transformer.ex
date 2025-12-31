defmodule ReactiveProxy.RoutingRules.Transformer do
  @moduledoc """
  Applies transformations from routing rules to requests and responses.

  Supports transformations for:
  - Headers (add, remove, replace, append, prepend, regex_replace)
  - Query parameters (add, remove, replace)
  - Path (replace, append, prepend, regex_replace)
  - Host (replace, regex_replace)
  - Scheme (replace)
  - Port (replace)
  - Method (replace)
  - Body (replace, append, prepend, regex_replace)
  """

  alias ReactiveProxy.RegexCache

  @doc """
  Applies a list of transformations to a request or response data structure.

  Returns the transformed data.
  """
  def apply(data, transformations, type \\ :request) do
    Enum.reduce(transformations, data, fn transformation, acc_data ->
      apply_single(acc_data, transformation, type)
    end)
  end

  @doc """
  Applies a single transformation to the data.
  """
  def apply_single(data, transformation, _type) do
    # Convert transformation map to struct for easier access
    transformation = struct(ReactiveProxy.RoutingRules.Transformation, transformation)

    case transformation.type do
      "header" -> apply_header(data, transformation)
      "query_param" -> apply_query_param(data, transformation)
      "path" -> apply_path(data, transformation)
      "host" -> apply_host(data, transformation)
      "scheme" -> apply_scheme(data, transformation)
      "port" -> apply_port(data, transformation)
      "method" -> apply_method(data, transformation)
      "body" -> apply_body(data, transformation)
      _ -> data
    end
  end

  defp apply_header(data, transformation) do
    headers = Map.get(data, :headers, %{})
    field = String.downcase(transformation.field)

    updated_headers =
      case transformation.action do
        "add" ->
          Map.put(headers, field, transformation.value)

        "remove" ->
          Map.delete(headers, field)

        "replace" ->
          Map.put(headers, field, transformation.value)

        "append" ->
          existing = Map.get(headers, field, "")
          Map.put(headers, field, existing <> transformation.value)

        "prepend" ->
          existing = Map.get(headers, field, "")
          Map.put(headers, field, transformation.value <> existing)

        "regex_replace" ->
          existing = Map.get(headers, field, "")

          case RegexCache.compile(transformation.pattern) do
            {:ok, regex} ->
              new_value = Regex.replace(regex, existing, transformation.replacement)
              Map.put(headers, field, new_value)

            {:error, _} ->
              headers
          end

        _ ->
          headers
      end

    Map.put(data, :headers, updated_headers)
  end

  defp apply_query_param(data, transformation) do
    query_params = Map.get(data, :query_params, %{})
    field = transformation.field

    updated_params =
      case transformation.action do
        "add" -> Map.put(query_params, field, transformation.value)
        "remove" -> Map.delete(query_params, field)
        "replace" -> Map.put(query_params, field, transformation.value)
        _ -> query_params
      end

    Map.put(data, :query_params, updated_params)
  end

  defp apply_path(data, transformation) do
    path = Map.get(data, :path, "")

    updated_path =
      case transformation.action do
        "replace" ->
          transformation.value

        "append" ->
          path <> transformation.value

        "prepend" ->
          transformation.value <> path

        "regex_replace" ->
          case RegexCache.compile(transformation.pattern) do
            {:ok, regex} -> Regex.replace(regex, path, transformation.replacement)
            {:error, _} -> path
          end

        _ ->
          path
      end

    Map.put(data, :path, updated_path)
  end

  defp apply_host(data, transformation) do
    host = Map.get(data, :host, "")

    updated_host =
      case transformation.action do
        "replace" ->
          transformation.value

        "regex_replace" ->
          case RegexCache.compile(transformation.pattern) do
            {:ok, regex} -> Regex.replace(regex, host, transformation.replacement)
            {:error, _} -> host
          end

        _ ->
          host
      end

    Map.put(data, :host, updated_host)
  end

  defp apply_scheme(data, transformation) do
    case transformation.action do
      "replace" -> Map.put(data, :scheme, transformation.value)
      _ -> data
    end
  end

  defp apply_port(data, transformation) do
    case transformation.action do
      "replace" ->
        case Integer.parse(transformation.value) do
          {port, ""} -> Map.put(data, :port, port)
          _ -> data
        end

      _ ->
        data
    end
  end

  defp apply_method(data, transformation) do
    case transformation.action do
      "replace" -> Map.put(data, :method, String.upcase(transformation.value))
      _ -> data
    end
  end

  defp apply_body(data, transformation) do
    body = Map.get(data, :body, "")

    updated_body =
      case transformation.action do
        "replace" ->
          transformation.value

        "append" ->
          body <> transformation.value

        "prepend" ->
          transformation.value <> body

        "regex_replace" ->
          case RegexCache.compile(transformation.pattern) do
            {:ok, regex} -> Regex.replace(regex, body, transformation.replacement)
            {:error, _} -> body
          end

        _ ->
          body
      end

    Map.put(data, :body, updated_body)
  end
end
