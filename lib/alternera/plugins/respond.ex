defmodule Alternera.Plugins.Respond do
  @moduledoc """
  Answers the exchange from the pipeline: a status, headers and a body.

      %{
        "status" => 200,                      # or a template: "${error.status}"
        "headers" => [%{"name" => "X-Source", "value" => "${var.source}"}],
        "body" => ~s({"status":"UP"}),        # a template, or
        "body_from" => %{"in" => "vars", "name" => "result"},
        "content_type" => "application/json"
      }

  In Before it answers early: the upstream is not contacted, the codec
  serves the answer as it serves a mock, this pipeline's Implementation
  and After are skipped and the outer pipelines' After run on it. Among
  the Implementation's own steps it is the response the pipeline makes,
  and this pipeline's After runs on it too. In After the answer replaces
  the response that came back. In a catch
  or On error it answers in whichever phase the error happened in
  (`any_phase: true`), which is how On error shapes an error answer.

  `status` is an integer of 200..599 or a template (`${var.status}`,
  `${error.status}`) that must resolve to one; anything else fails the step
  with `invalid_result`. A 1xx is never a final answer (RFC 9110 §15.2):
  a client sent one waits on for the answer that never comes. Header values and the body are templates resolved
  like a Rewrite value (`${var.<name>}`, `${error.<name>}`, `${method}`,
  `${path}`, …), and so is `content_type`, which may resolve to empty for
  none (`${error.answer.content_type}` for an upstream failure, which has
  no answer) and otherwise must be a content type or the step fails with
  `invalid_result`. `body_from` reads a location instead
  (`Plugin.Location`): a value that is not text is sent as its JSON; a
  missing one as an empty body. A step whose `body_from` is a body runs in
  the body phase, after the body has been read.

  The answer's headers, content type and status are checked by the runner
  (`Pipelines.Runner.check_answer/1`): no line breaks, no framing headers.

  It is written as `call/3`: its schema's roles (`status`, `body` and
  `content_type` plain templates, `body_from` a location) and its
  `signature/2` (each header's value, labelled by its name) give its
  `Plugin.Signature`. Its section gives it a direction (`directional:
  true`), so a `body_from` on its side's own body runs it in that body
  phase, and one on the request's body from a response section keeps that
  body.
  """

  use Alternera.Plugin,
    id: "respond",
    docs: "respond/docs/user.md",
    name: "Respond",
    description:
      "Answers the exchange with a status, headers and a body. In Before: answers early, the upstream is not contacted. In the Implementation's own steps: the response the pipeline makes. In After: replaces the response that came back. In a catch or On error: answers the error.",
    directional: true,
    any_phase: true,
    exchange: true,
    inline: true

  @behaviour Alternera.Plugin.Provisional.Analysis

  # It answers: in an Implementation of own steps, the response.
  @impl Alternera.Plugin.Provisional.Analysis
  def produces_response?(_settings), do: true

  # Its status, 200 when left out; a template is one only the run knows.
  @impl Alternera.Plugin
  def responses(settings) when is_map(settings) do
    case status(Map.get(settings, "status", 200)) do
      {:ok, status} when is_integer(status) -> [status]
      _template_or_invalid -> [:others]
    end
  end

  def responses(_settings), do: [200]

  alias Alternera.Plugin.Inputs
  alias Alternera.Plugin.Location
  alias Alternera.Proxy.Streaming.H1Grammar

  @keys ~w(status headers body body_from content_type direction)
  @max_body_bytes 1_048_576

  @impl true
  def init(settings) when is_map(settings) do
    with :ok <- known_keys(settings),
         {:ok, status} <- status(Map.get(settings, "status", 200)),
         {:ok, headers} <- headers(Map.get(settings, "headers", [])),
         {:ok, body} <- body(settings),
         {:ok, content_type} <- content_type(Map.get(settings, "content_type")) do
      {:ok, %{status: status, headers: headers, body: body, content_type: content_type}}
    else
      {:error, message} -> {:error, [message]}
    end
  end

  def init(_settings), do: {:error, ["Respond settings must be an object"]}

  defp known_keys(settings) do
    case Enum.map(Map.keys(settings), &to_string/1) -- @keys do
      [] -> :ok
      unknown -> {:error, "unknown Respond setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp status(status) when is_integer(status) and status in 200..599, do: {:ok, status}
  defp status(status) when is_integer(status), do: {:error, "status #{status} is not in 200..599"}

  defp status(status) when is_binary(status) do
    trimmed = String.trim(status)

    cond do
      String.contains?(trimmed, ["${", "{{"]) -> {:ok, trimmed}
      match?({_n, ""}, Integer.parse(trimmed)) -> trimmed |> String.to_integer() |> status()
      true -> {:error, "status #{inspect(status)} is neither a number nor a template"}
    end
  end

  defp status(other), do: {:error, "status #{inspect(other)} is not a number"}

  defp headers(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn
      %{"name" => name, "value" => value}, {:ok, acc} when is_binary(name) and is_binary(value) ->
        name = String.trim(name)

        cond do
          not H1Grammar.token?(name) ->
            {:halt, {:error, "header name #{inspect(name)} is not valid"}}

          String.downcase(name) in ["content-length", "transfer-encoding"] ->
            {:halt, {:error, "#{name} frames the body and is set by the proxy"}}

          String.match?(value, ~r/[\x00-\x08\x0A-\x1F\x7F]/) ->
            {:halt, {:error, "header #{name}'s value holds a line break or a control character"}}

          true ->
            {:cont, {:ok, [{name, length(acc)} | acc]}}
        end

      other, _acc ->
        {:halt, {:error, "a header is {\"name\", \"value\"}, got #{inspect(other, limit: 3)}"}}
    end)
    |> case do
      {:ok, headers} -> {:ok, Enum.reverse(headers)}
      error -> error
    end
  end

  defp headers(_other), do: {:error, "headers must be a list"}

  defp body(%{"body" => _, "body_from" => _}), do: {:error, "give body or body_from, not both"}

  defp body(%{"body_from" => location}) do
    case Location.parse(location) do
      {:ok, location} -> {:ok, {:from, location}}
      {:error, reason} -> {:error, "body_from: #{reason}"}
    end
  end

  defp body(%{"body" => body}) when is_binary(body) and byte_size(body) <= @max_body_bytes,
    do: {:ok, {:text, :template}}

  defp body(%{"body" => body}) when is_binary(body),
    do: {:error, "the body is over #{@max_body_bytes} bytes"}

  defp body(%{"body" => nil}), do: {:ok, {:text, ""}}
  defp body(%{"body" => _other}), do: {:error, "the body must be text"}
  defp body(_settings), do: {:ok, {:text, ""}}

  # Trimmed of spaces as a resolved template is (`resolve_content_type/2`),
  # so a literal and a template that give the same text load alike.
  defp content_type(nil), do: {:ok, nil}

  defp content_type(value) when is_binary(value) do
    case String.trim(value, " ") do
      "" ->
        {:ok, nil}

      trimmed ->
        case Alternera.Plugin.check_content_type(trimmed) do
          :ok -> {:ok, trimmed}
          {:error, reason} -> {:error, "content_type: #{reason}"}
        end
    end
  end

  defp content_type(_value), do: {:error, "content_type: the content type is not a string"}

  # The answer goes to the client: every template is plain, never a secret
  # (`secrecy: :plain`), resolved by its settings path (`Inputs.resolve/2`).
  @impl true
  def call(inputs, opts, _context) do
    with {:ok, status} <- resolve_status(opts.status, inputs),
         {:ok, body} <- resolve_body(opts.body, inputs),
         {:ok, content_type} <- resolve_content_type(opts.content_type, inputs) do
      headers =
        Enum.map(opts.headers, fn {name, index} ->
          {name, Inputs.resolve(inputs, ["headers", index, "value"])}
        end)

      {:respond, %{status: status, headers: headers, body: body, content_type: content_type}, [],
       %{status: status}}
    end
  end

  defp resolve_content_type(nil, _inputs), do: {:ok, nil}

  defp resolve_content_type(template, inputs) do
    case inputs |> Inputs.resolve(["content_type"]) |> String.trim(" ") do
      "" ->
        {:ok, nil}

      resolved ->
        case Alternera.Plugin.check_content_type(resolved) do
          :ok ->
            {:ok, resolved}

          {:error, reason} ->
            {:error, "invalid_result",
             "the content type #{inspect(template)} resolved to #{inspect(resolved)}: #{reason}"}
        end
    end
  end

  defp resolve_status(status, _inputs) when is_integer(status), do: {:ok, status}

  defp resolve_status(template, inputs) do
    resolved = inputs |> Inputs.resolve(["status"]) |> String.trim()

    case Integer.parse(resolved) do
      {status, ""} when status in 200..599 ->
        {:ok, status}

      _other ->
        {:error, "invalid_result",
         "the status #{inspect(template)} resolved to #{inspect(resolved)}, not 200..599"}
    end
  end

  defp resolve_body({:text, :template}, inputs), do: {:ok, Inputs.resolve(inputs, ["body"])}
  defp resolve_body({:text, text}, _inputs), do: {:ok, text}

  defp resolve_body({:from, location}, inputs) do
    case Inputs.read(inputs, location) do
      {:ok, text} when is_binary(text) ->
        {:ok, text}

      {:ok, value} ->
        {:ok, Jason.encode!(value)}

      :missing ->
        {:ok, ""}

      {:error, reason} ->
        {:error, "invalid_result", "cannot read the #{Location.describe(location)}: #{reason}"}
    end
  end

  # A header's value is a template labelled by the header's name, which the
  # schema's roles cannot say; not the body, which a page or script it
  # serves may fill with JavaScript's own `${…}` (no `template_label`).
  @impl true
  def signature(settings, derived) when is_map(settings) do
    headers =
      for {%{"name" => name, "value" => value}, index} <-
            Enum.with_index(List.wrap(Map.get(settings, "headers"))),
          is_binary(name) and is_binary(value) do
        %{
          text: value,
          at: ["headers", index, "value"],
          secrecy: :plain,
          label: "header #{String.trim(name)}"
        }
      end

    %{derived | templates: derived.templates ++ headers}
  end

  def signature(_settings, derived), do: derived

  @impl true
  def editor, do: {:builtin, :respond}

  @impl true
  def settings_schema do
    [
      %{
        key: "status",
        type: :string,
        role: :template,
        secrecy: :plain,
        template_label: "status",
        required: false,
        description:
          "The status, 200..599 (default 200), or a template that resolves to one, such as `${error.status}`, `${var.status}` or a tenant variable `{{NAME}}`."
      },
      %{
        key: "headers",
        type: :list,
        required: false,
        description:
          "Headers of the answer. Values are templates (`${var.<name>}`, `${var.<name>.<path>}`, `${error.<name>}`, `${allowed_methods}` for an Allow header, a plain tenant variable `{{NAME}}`; never a secret, which does not go to the client). Content-Length and Transfer-Encoding are set by the proxy.",
        item: %{
          fields: [
            %{key: "name", type: :string, required: true, description: "The header name."},
            %{key: "value", type: :string, required: true, description: "The value, a template."}
          ]
        }
      },
      %{
        key: "body",
        type: :string,
        role: :template,
        secrecy: :plain,
        required: false,
        description:
          "The body, a template (plain tenant variables `{{NAME}}` included, never a secret), at most #{@max_body_bytes} bytes. Leave it out for an empty body."
      },
      Map.put(
        Location.schema_field(
          "body_from",
          "Reads the body from a location instead of `body`.",
          false
        ),
        :role,
        :location
      ),
      %{
        key: "content_type",
        type: :string,
        role: :template,
        secrecy: :plain,
        template_label: "content type",
        required: false,
        description:
          "The answer's Content-Type, added when the headers have none: a content type or a template that resolves to one, such as `${error.answer.content_type}` (never a secret). A template that resolves to empty adds none."
      }
    ]
  end

  @impl true
  def describe(settings) when is_map(settings) do
    status = Map.get(settings, "status", 200)

    body =
      case settings do
        %{"body_from" => location} ->
          case Location.parse(location) do
            {:ok, parsed} -> ", body from the #{Location.describe(parsed)}"
            _ -> ""
          end

        _ ->
          case short_type(settings) do
            nil -> ""
            type -> ", #{type}"
          end
      end

    "Answers #{status}#{body}"
  end

  def describe(_settings), do: "Answers"

  # The answer's content type as a card fits it, `JSON` for
  # `application/json` or `application/problem+json`: from a Content-Type
  # header, else `content_type`. nil for a template or a type with no
  # short name, which the card leaves out.
  defp short_type(settings) do
    header =
      Enum.find_value(List.wrap(Map.get(settings, "headers")), fn
        %{"name" => name, "value" => value} when is_binary(name) ->
          String.downcase(name) == "content-type" && value

        _other ->
          nil
      end)

    case header || Map.get(settings, "content_type") do
      type when is_binary(type) ->
        if type =~ "${" or type =~ "{{", do: nil, else: short_name(type)

      _none ->
        nil
    end
  end

  @short_types %{
    "text/html" => "HTML",
    "text/plain" => "text",
    "text/csv" => "CSV",
    "application/pdf" => "PDF",
    "application/x-www-form-urlencoded" => "form",
    "application/octet-stream" => "binary"
  }

  defp short_name(type) do
    [media | _params] = String.split(type, ";", parts: 2)
    media = media |> String.trim() |> String.downcase()

    case String.split(media, "/", parts: 2) do
      [top, sub] -> Map.get(@short_types, media) || suffix_name(top, sub)
      _no_subtype -> nil
    end
  end

  # JSON or XML, by name or by a structured syntax suffix (`+json`), before
  # a family of its own (`image/svg+xml` is XML).
  defp suffix_name(top, sub) do
    cond do
      sub == "json" or String.ends_with?(sub, "+json") -> "JSON"
      sub == "xml" or String.ends_with?(sub, "+xml") -> "XML"
      top == "image" -> "image"
      true -> nil
    end
  end

  # A content type written as a template can resolve to no valid header
  # value; anything else wrong with its settings the save refuses.
  @impl true
  def raises(%{"content_type" => type}) when is_binary(type),
    do: if(type =~ "${", do: ["invalid_result"], else: [])

  def raises(_settings), do: []
end
