defmodule AlterneraProxy.Plugins.Fail do
  @moduledoc """
  Raises an error on purpose: the step fails with a chosen type and
  message, and the pipeline's error handling takes it from there (the
  nearest `try` whose catch matches, else On error, else the exchange
  fails closed).

      %{"type" => "not_found", "message" => "no route for ${path}", "status" => 404}

  `type` is a slug (`Plugin.Error.valid_type?/1`), `failed` when
  left out; a pipeline may use its own vocabulary, and a catch matches any
  type. `message` is a template (`${var.<name>}`, `${error.<name>}`,
  `${path}`, …). `status` (100..599), when given, is the error's
  `error.status`, which On error can answer with (a Respond whose status
  is `${error.status}`). `error_target`, a template of at most 256 bytes,
  names what in the request the error is about (`q`, `${var.field}`): the
  error's `error.target` and the OData `target` of the answer the client
  gets when nothing answers it (`Pipelines.ErrorAnswer`). It resolves with
  plain variables only, like `message`, and an empty result is no target.

  It fails wherever the walk reaches it, in either phase of its section
  (`any_phase?/1`).
  """

  use AlterneraProxy.Plugin,
    id: "fail",
    docs: "fail/docs/user.md",
    name: "Fail",
    description:
      "Raises an error of a chosen type, with a message and optionally a status, for a try's catch or On error to handle.",
    feature: nil

  @behaviour AlterneraProxy.Plugin.Provisional.Analysis

  # It answers with the error: in an Implementation of own steps, the response.
  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def produces_response?(_settings), do: true

  alias AlterneraProxy.Plugin.Error
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Template

  @keys ~w(type message status error_target)
  @max_message_bytes 2_000
  @max_target_bytes 256

  @impl true
  def init(settings) when is_map(settings) do
    with :ok <- known_keys(settings),
         {:ok, type} <- type(Map.get(settings, "type")),
         {:ok, message} <- message(Map.get(settings, "message")),
         {:ok, status} <- status(Map.get(settings, "status")),
         {:ok, target} <- error_target(Map.get(settings, "error_target")) do
      {:ok, %{type: type, message: message, status: status, target: target}}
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

  defp error_target(nil), do: {:ok, nil}
  defp error_target(""), do: {:ok, nil}

  defp error_target(target) when is_binary(target) and byte_size(target) <= @max_target_bytes,
    do: {:ok, target}

  defp error_target(target) when is_binary(target),
    do: {:error, "the error target is over #{@max_target_bytes} bytes"}

  defp error_target(_other), do: {:error, "the error target must be text"}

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

    # On purpose: the error answer passes its message and status on
    # (`Pipelines.ErrorAnswer`).
    target =
      case Map.get(opts, :target) do
        nil -> nil
        target -> Template.resolve(target, view, allow_secret?: false)
      end

    {:error, opts.type, message, %{status: opts.status, target: target, on_purpose: true}}
  end

  @impl true
  def templates(settings) when is_map(settings) do
    for key <- ["message", "error_target"],
        template = Map.get(settings, key),
        is_binary(template),
        do: {template, :plain}
  end

  def templates(_settings), do: []

  @impl true
  def exchange_templates(settings) when is_map(settings) do
    for {key, label} <- [{"message", "message"}, {"error_target", "error target"}],
        template = Map.get(settings, key),
        is_binary(template),
        do: {label, template}
  end

  def exchange_templates(_settings), do: []

  @impl true
  def editor, do: {:builtin, :fail}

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
          "The status the error asks an answer to have: `error.status` in a catch or On error, and the status the client gets when nothing answers."
      },
      %{
        key: "error_target",
        type: :string,
        required: false,
        description:
          "What in the request the error is about, a template (`q`, `${var.field}`; never a secret), at most #{@max_target_bytes} bytes: `error.target`, and the `target` of the error answer the client gets when nothing answers. Empty is none."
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

  @impl true
  def raises(settings) when is_map(settings) do
    case type(Map.get(settings, "type")) do
      {:ok, type} -> [type]
      {:error, _message} -> []
    end
  end

  def raises(_settings), do: ["failed"]
end
