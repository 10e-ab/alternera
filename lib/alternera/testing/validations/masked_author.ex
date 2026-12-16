defmodule Alternera.Testing.Validations.MaskedAuthor do
  @moduledoc """
  What a test may hold when it is written with an API key that reads the
  tenant's recorded data masked (`MaskingAccess.scope/2` is not
  `:unmasked`: a key below `tenant_admin` without `view_unmasked`, or the
  assistant's conversation key while the tenant keeps it masked). A person
  signed in, a test admin included, is trusted with what they write and is
  not checked: the risk is a key's holder, an MCP client or the assistant,
  writing what a recorded request or other text it read told it to.

  A test runs on the real traffic, never on its masked form, so two parts
  of it can hand a masked value to its author:

    * a mock's `response_script` gets the request and the stored response
      as they are, and can move a masked header, query value or body span
      to a header name, a body or an encoding no mask list covers. It is
      refused outright for such an author while the tenant masks anything
      (`Settings.get_mask_headers/1`, `get_mask_query_params/1`,
      `get_mask_body_patterns/1`).
    * a condition or an assertion that compares a value: its verdict is
      shown even where the value is not, so a few hundred of them (`^.{3}[a-m]`
      and the like) read a token back guess by guess. The search applies the
      same rule (`MaskedSearch`), under the same switch: while
      `MaskedSearch.config/1` is not nil (the tenant masks something and
      `allow_filter_on_masked_data` is off), such an author may not compare
      a masked header or query parameter by part of it: `contains`, a
      regular expression, a prefix or a suffix, each of which narrows a
      value down character by character. Asking whether it is there, and
      `equals` (a whole value the author already holds, as an override of
      a masked value in the editor sets one), stay. A body is not
      checked: its masked spans are found by pattern, not by name, and
      refusing every partial body comparison would refuse the ordinary
      ones; a comparison aimed at a masked body span stays possible.

  Only what the write adds is checked: an entry an unmasked author wrote
  and the write keeps is not this author's question. Writes without an
  actor or without authorization (seeds, the recorder's own mocks, the
  system actor) are not checked: the policies do not run for them either.
  """
  use Ash.Resource.Validation

  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.MaskedSearch
  alias Alternera.MaskingAccess
  alias Alternera.Settings

  # Operators that ask only whether a field is there.
  @presence ~w(exists not_exists absent)

  # Operators that compare a whole value, not part of it.
  @whole ~w(equals not_equals)

  @header_types ~w(header request_header response_header)
  @query_types ~w(query request_query query_param)

  @impl true
  def validate(changeset, _opts, context) do
    actor = context.actor

    cond do
      context.authorize? == false or is_nil(actor) or system?(actor) ->
        :ok

      # A person signed in is trusted with what they write, test admins
      # included; only a key is checked (an MCP client, the assistant's
      # conversation key), where text the key's holder did not write, such
      # as a recorded request, can steer what is written.
      ApiKey.from_actor(actor) == nil ->
        :ok

      true ->
        check(changeset, actor, tenant_id(changeset, context))
    end
  end

  defp system?(actor), do: is_map(actor) and Map.get(actor, :system) == true

  defp tenant_id(changeset, context),
    do: Ash.Changeset.get_attribute(changeset, :tenant_id) || changeset.tenant || context.tenant

  defp check(_changeset, _actor, nil), do: :ok

  defp check(changeset, actor, tenant_id) do
    scope = MaskingAccess.scope(actor, tenant_id)

    if scope == :unmasked or not masks_anything?(tenant_id) do
      :ok
    else
      with :ok <- check_script(changeset, tenant_id) do
        check_comparisons(changeset, MaskedSearch.config(scope), tenant_id)
      end
    end
  end

  defp masks_anything?(tenant_id) do
    Settings.get_mask_headers(tenant_id) != [] or
      Settings.get_mask_query_params(tenant_id) != [] or
      Settings.get_mask_body_patterns(tenant_id) != []
  end

  defp check_script(changeset, tenant_id) do
    with {:ok, source} when is_binary(source) <-
           Ash.Changeset.fetch_change(changeset, :response_script),
         false <- String.trim(source) == "",
         false <- source == Map.get(changeset.data, :response_script) do
      Logger.warning(
        "Refused a mock response script in tenant #{tenant_id}: its author reads the " <>
          "tenant's data masked"
      )

      {:error,
       field: :response_script,
       message:
         "may be written only by someone who reads this tenant's data unmasked: " <>
           "a script gets the request as it was sent"}
    else
      _no_new_script -> :ok
    end
  end

  defp check_comparisons(_changeset, nil, _tenant_id), do: :ok

  defp check_comparisons(changeset, cfg, tenant_id) do
    Enum.reduce_while([:conditions, :assertions], :ok, fn field, :ok ->
      case Ash.Changeset.fetch_change(changeset, field) do
        {:ok, value} ->
          kept = changeset.data |> Map.get(field) |> entries() |> MapSet.new()

          case Enum.find(entries(value), &(&1 not in kept and compares_masked?(&1, cfg))) do
            nil ->
              {:cont, :ok}

            entry ->
              Logger.warning(
                "Refused a test #{field} entry in tenant #{tenant_id} that compares a masked " <>
                  "value (#{inspect(Map.get(entry, "type"))}, #{inspect(operator(entry))}): " <>
                  "its author reads the tenant's data masked"
              )

              {:halt, {:error, field: field, message: message(entry)}}
          end

        :error ->
          {:cont, :ok}
      end
    end)
  end

  # Every map with a `type` in a conditions or assertions value, at any
  # depth (assertions nest groups, conditions are a list or an indexed map).
  defp entries(%{"type" => type} = entry) when is_binary(type),
    do: [entry | entry |> Map.delete("type") |> Map.values() |> Enum.flat_map(&entries/1)]

  defp entries(%{} = map) when not is_struct(map),
    do: map |> Map.values() |> Enum.flat_map(&entries/1)

  defp entries(list) when is_list(list), do: Enum.flat_map(list, &entries/1)
  defp entries(_other), do: []

  defp compares_masked?(%{"type" => type} = entry, cfg) do
    op = operator(entry)

    cond do
      op in @presence or op in @whole ->
        false

      type in @header_types ->
        MaskedSearch.masked_key?(cfg, :headers, name(entry))

      type in @query_types ->
        MaskedSearch.masked_key?(cfg, :query_params, name(entry))

      true ->
        false
    end
  end

  defp operator(entry) do
    case Map.get(entry, "operator") do
      op when is_binary(op) and op != "" -> op
      _none -> if Map.has_key?(entry, "value"), do: "equals", else: "exists"
    end
  end

  defp name(entry) do
    Enum.find_value(~w(field name header_name param_name header param), "", fn key ->
      case Map.get(entry, key) do
        value when is_binary(value) and value != "" -> value
        _none -> nil
      end
    end)
  end

  defp message(entry) do
    "#{Map.get(entry, "type")} #{inspect(operator(entry))}" <>
      described(entry) <>
      " compares part of a value this tenant masks, and you read its data masked: " <>
      "compare the whole value, ask whether it exists, or ask someone who reads it unmasked"
  end

  defp described(entry) do
    case name(entry) do
      "" -> ""
      name -> " on #{name}"
    end
  end
end
