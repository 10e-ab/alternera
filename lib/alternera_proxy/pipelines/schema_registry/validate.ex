defmodule AlterneraProxy.Pipelines.SchemaRegistry.Validate do
  @moduledoc """
  The save check of a registry `Schema`: a valid name, a body within
  `Schema.max_body_bytes/0` in a dialect a reference can reach (2020-12,
  2019-09 or draft 7), whose `registry:` references all name schemas of
  the tenant, and whose closure builds.

  A reference to the schema's own name is a cycle and allowed: the body
  being saved stands in for the stored one.

  A batch that saves schemas referring to each other (an API definition's
  import, `ApiDefinitions.Import`) lends their bodies in the changeset's
  context (`lent_schemas: %{name => body}`): a reference answers from them
  first, so the batch saves in any order, cycles included, inside one
  transaction.
  """

  use Ash.Resource.Validation

  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxy.Pipelines.SchemaRegistry
  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure
  alias AlterneraProxy.Plugin.Provisional.JsonSchema

  @xema_dialects [
    "http://json-schema.org/draft-04/schema",
    "http://json-schema.org/draft-06/schema"
  ]

  @impl true
  def validate(changeset, _opts, _context) do
    name = Ash.Changeset.get_attribute(changeset, :name)
    body = Ash.Changeset.get_attribute(changeset, :body)
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)
    labels = Ash.Changeset.get_attribute(changeset, :labels)

    with :ok <- name(name),
         :ok <- labels(labels),
         :ok <- body(body) do
      closure(tenant_id, name, body, Map.get(changeset.context, :lent_schemas, %{}))
    end
  end

  @doc """
  Checks a body against the bodies it may refer to (`lookup`, a name to
  its body) the way a save does. Shared with an import, which saves a set
  of schemas that refer to each other.
  """
  @spec check_body(String.t(), map(), Closure.lookup()) :: :ok | {:error, String.t()}
  def check_body(name, body, lookup) do
    with :ok <- body(body) |> as_message(),
         {:ok, resolved} <- Closure.resolve(body, own(name, body, lookup)) do
      JsonSchema.check(resolved)
    end
  end

  defp name(name) do
    if Closure.valid_name?(name),
      do: :ok,
      else:
        {:error,
         field: :name,
         message:
           "use letters, digits, _, . and -, with / between a namespace and a name (orders/Order)"}
  end

  @max_labels 20
  @max_label_length 100

  @doc """
  Checks labels as a schema save does: at most 20, text keys and values up
  to 100 characters. Shared with `ApiDefinitions.Validate`.
  """
  @spec check_labels(term()) :: :ok | {:error, keyword()}
  def check_labels(labels), do: labels(labels)

  # Text keys and values, as the tree groups by them.
  defp labels(nil), do: :ok

  defp labels(labels) when is_map(labels) do
    cond do
      map_size(labels) > @max_labels ->
        {:error, field: :labels, message: "at most #{@max_labels} labels"}

      not Enum.all?(labels, &label?/1) ->
        {:error,
         field: :labels,
         message: "each label is a key and a value of text, up to #{@max_label_length} characters"}

      true ->
        :ok
    end
  end

  defp labels(_labels), do: {:error, field: :labels, message: "must be an object of key to value"}

  defp label?({key, value}) when is_binary(key) and is_binary(value),
    do:
      String.trim(key) != "" and String.length(key) <= @max_label_length and
        String.length(value) <= @max_label_length

  defp label?(_pair), do: false

  defp body(body) when is_map(body) do
    with {:ok, json} <- encode(body) do
      cond do
        byte_size(json) > Schema.max_body_bytes() ->
          {:error,
           field: :body,
           message: "is #{byte_size(json)} bytes as JSON, over #{Schema.max_body_bytes()}"}

        xema_dialect?(body) ->
          {:error,
           field: :body,
           message:
             "a stored schema is in 2020-12 or draft 7; drafts 4 and 6 cannot be referred to"}

        true ->
          :ok
      end
    end
  end

  defp body(_body), do: {:error, field: :body, message: "must be a JSON object"}

  defp encode(body) do
    case Jason.encode(body) do
      {:ok, json} -> {:ok, json}
      {:error, _reason} -> {:error, field: :body, message: "is not JSON"}
    end
  end

  defp xema_dialect?(%{"$schema" => uri}) when is_binary(uri) do
    bare =
      uri
      |> String.replace_prefix("https://", "http://")
      |> String.trim_trailing("#")
      |> String.trim_trailing("/")

    bare in @xema_dialects
  end

  defp xema_dialect?(_body), do: false

  defp closure(tenant_id, name, body, lent) do
    lookup = fn ref ->
      case Map.fetch(lent, ref) do
        {:ok, lent_body} -> {:ok, lent_body}
        :error -> SchemaRegistry.newest_body(tenant_id, ref)
      end
    end

    case check_body(name, body, lookup) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, field: :body, message: reason}
    end
  end

  # The body being saved answers for its own name.
  defp own(name, body, lookup) do
    fn
      ^name -> {:ok, body}
      other -> lookup.(other)
    end
  end

  defp as_message(:ok), do: :ok
  defp as_message({:error, opts}), do: {:error, Keyword.fetch!(opts, :message)}
end
