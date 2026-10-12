defmodule ReactiveProxy.Plugins.Fail do
  @moduledoc """
  Raises an error on purpose: the step fails with a chosen type and
  message, and the pipeline's error handling takes it from there (the
  nearest `try` whose catch matches, else On error, else the exchange
  fails closed).

      %{"type" => "not_found", "message" => "no route for ${path}", "status" => 404}

  `type` is a slug (`Pipelines.Runner.Error.valid_type?/1`), `failed` when
  left out; a pipeline may use its own vocabulary, and a catch matches any
  type. `message` is a template (`${var.<name>}`, `${error.<name>}`,
  `${path}`, …). `status` (100..599), when given, is the error's
  `error.status`, which On error can answer with (a Respond whose status
  is `${error.status}`).

  It fails wherever the walk reaches it, in either phase of its section
  (`any_phase?/1`).
  """

  use ReactiveProxy.Plugin,
    id: "fail",
    name: "Fail",
    description:
      "Raises an error of a chosen type, with a message and optionally a status, for a try's catch or On error to handle.",
    feature: nil

  alias ReactiveProxy.Pipelines.Runner.Error
  alias ReactiveProxy.Plugins.Location
  alias ReactiveProxy.Plugins.Template

  @keys ~w(type message status)
  @max_message_bytes 2_000

  @impl true
  def init(settings) when is_map(settings) do
    with :ok <- known_keys(settings),
         {:ok, type} <- type(Map.get(settings, "type")),
         {:ok, message} <- message(Map.get(settings, "message")),
         {:ok, status} <- status(Map.get(settings, "status")) do
      {:ok, %{type: type, message: message, status: status}}
    else
      {:error, message} -> {:error, [message]}
    end
  end

  def init(_settings), do: {:error, ["Fail settings must be an object"]}

  defp known_keys(settings) do
    case Enum.map(Map.keys(settings), &to_string/1) -- @keys do
      [] -> :ok
      unknown -> {:error, "unknown Fail setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp type(nil), do: {:ok, "failed"}
  defp type(""), do: {:ok, "failed"}

  defp type(type) when is_binary(type) do
    type = String.trim(type)

    if Error.valid_type?(type),
      do: {:ok, type},
      else:
        {:error,
         "type #{inspect(type)} must be lowercase letters, digits, - and _, starting with a letter or digit (at most 64)"}
  end

  defp type(other), do: {:error, "type #{inspect(other)} is not text"}

  defp message(nil), do: {:ok, "failed on purpose"}

  defp message(message) when is_binary(message) and byte_size(message) <= @max_message_bytes,
    do: {:ok, message}

  defp message(message) when is_binary(message),
    do: {:error, "the message is over #{@max_message_bytes} bytes"}

  defp message(_other), do: {:error, "the message must be text"}

  defp status(nil), do: {:ok, nil}
  defp status(""), do: {:ok, nil}
  defp status(status) when is_integer(status) and status in 100..599, do: {:ok, status}

  defp status(status) when is_binary(status) do
    case Integer.parse(String.trim(status)) do
      {number, ""} -> status(number)
      _ -> {:error, "status #{inspect(status)} is not a number"}
    end
  end

  defp status(status), do: {:error, "status #{inspect(status)} is not in 100..599"}

  @impl true
  def requirements(_opts), do: [:request, :response]

  @impl true
  def exchange?(_opts), do: true

  @impl true
  def any_phase?(_opts), do: true

  @impl true
  def stoppable?(_opts), do: false

  @impl true
  def request(_request, opts, context), do: fail(opts, context)

  @impl true
  def response(_response, opts, context), do: fail(opts, context)

  @impl true
  def request_body(_body, opts, context), do: fail(opts, context)

  @impl true
  def response_body(_body, opts, context), do: fail(opts, context)

  defp fail(opts, context) do
    view = Map.get(context, :view) || Location.empty_view()
    # The message reaches the error, the logs and the client: plain
    # variables only, never a secret.
    message = Template.resolve(opts.message, view, allow_secret?: false)

    case opts.status do
      nil -> {:error, opts.type, message}
      status -> {:error, opts.type, message, status}
    end
  end

  @impl true
  def templates(%{"message" => message}) when is_binary(message), do: [{message, :plain}]
  def templates(_settings), do: []

  @impl true
  def editor, do: ReactiveProxyWeb.PipelinesLive.Plugins.FailEditor

  @impl true
  def settings_schema do
    [
      %{
        key: "type",
        type: :string,
        required: false,
        description:
          "The error type, a slug (lowercase letters, digits, `-` and `_`); `failed` when left out. A catch matches it in its error types."
      },
      %{
        key: "message",
        type: :string,
        required: false,
        description:
          "The error message, a template (`${var.<name>}`, `${var.<name>.<path>}`, `${error.<name>}`, `${path}`, a plain tenant variable `{{NAME}}`; never a secret), at most #{@max_message_bytes} bytes."
      },
      %{
        key: "status",
        type: :integer,
        required: false,
        range: {100, 599},
        description:
          "The status the error asks an answer to have: `error.status` in a catch or On error."
      }
    ]
  end

  @impl true
  def describe(settings) when is_map(settings) do
    type = Map.get(settings, "type") || "failed"

    case Map.get(settings, "status") do
      nil -> "Fails with #{type}"
      status -> "Fails with #{type} (#{status})"
    end
  end

  def describe(_settings), do: "Fails"
end
