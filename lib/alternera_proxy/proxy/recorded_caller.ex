defmodule AlterneraProxy.Proxy.RecordedCaller do
  @moduledoc """
  Who an exchange's caller was, as the recording keeps it: the
  `caller_key`, `caller_name` and `usage_plan_id` columns of
  `http_exchanges`, read from the request's `auth_info`.

    * `caller_key` is the key usage plans count by
      (`Plugin.Variables.caller_key/2`): `user:<proxy user id>`, or
      `subject:<issuer id>:<subject>` for a token caller with no proxy user.
      A Search group by caller is then exactly what a plan counts. An
      anonymous caller has none here: its address is `client_ip` already.
    * `caller_name` is the name at request time, so a row keeps it after the
      proxy user is renamed or deleted (`http_exchanges` has no foreign key
      to `proxy_users`, and proxy users keep no versions): the proxy user's
      display name, else the token's subject. Capped at 255
      characters.
    * `usage_plan_id` is the plan the request was counted against, which the
      codecs put in `auth_info` after `Proxy.CallerLimits.check_with_plan/5`;
      a plan can change, so the row keeps the one in force.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Accounts.UsagePlan
  alias AlterneraProxy.Plugin.Variables

  @name_cap 255

  @type fields :: %{
          caller_key: String.t() | nil,
          caller_name: String.t() | nil,
          usage_plan_id: String.t() | nil
        }

  @doc "The caller columns for a request with `auth_info`."
  @spec fields(map() | nil) :: fields()
  def fields(auth_info) when is_map(auth_info) do
    case Variables.caller_key(auth_info, nil) do
      key when is_binary(key) ->
        %{
          caller_key: key,
          caller_name: name(auth_info),
          usage_plan_id: plan_id(auth_info)
        }

      _anonymous ->
        %{caller_key: nil, caller_name: nil, usage_plan_id: plan_id(auth_info)}
    end
  end

  def fields(_auth_info), do: %{caller_key: nil, caller_name: nil, usage_plan_id: nil}

  @doc """
  `auth_info` with the plan the request was counted against, nil for none:
  set on every request, so a connection's `auth_info` never carries an
  earlier request's plan. A nil `auth_info` with no plan stays nil.
  """
  @spec put_plan(map() | nil, String.t() | nil) :: map() | nil
  def put_plan(nil, nil), do: nil
  def put_plan(auth_info, plan_id), do: Map.put(auth_info || %{}, :usage_plan_id, plan_id)

  @doc """
  The names of the usage plans `plan_ids` in `tenant_id`, by id: what a
  recorded `usage_plan_id` is shown as. A plan deleted since has no entry;
  a failed read is logged and names none.
  """
  @spec plan_names(String.t() | nil, [String.t() | nil]) :: %{String.t() => String.t()}
  def plan_names(tenant_id, plan_ids) do
    case fetch_plan_names(tenant_id, plan_ids) do
      {:ok, names} -> names
      :error -> %{}
    end
  end

  @doc """
  Puts the current name of `record`'s usage plan on it as
  `usage_plan_name`, for its details, and `usage_plan_deleted: true` when
  the read succeeded and found no such plan. A failed read (logged) or a
  nil `tenant_id` leaves the name nil without marking the plan deleted, so
  the details do not claim a deletion they could not see.
  """
  @spec put_plan_name(map(), String.t() | nil) :: map()
  def put_plan_name(record, tenant_id) do
    [record] = put_plan_names([record], tenant_id)
    record
  end

  @doc "`put_plan_name/2` on every record, with one read for all their plans."
  @spec put_plan_names([map()], String.t() | nil) :: [map()]
  def put_plan_names(records, tenant_id) do
    case fetch_plan_names(tenant_id, Enum.map(records, &Map.get(&1, :usage_plan_id))) do
      {:ok, names} ->
        Enum.map(records, &put_plan_name_from(&1, names))

      :error ->
        Enum.map(records, &Map.merge(&1, %{usage_plan_name: nil, usage_plan_deleted: false}))
    end
  end

  defp put_plan_name_from(record, names) do
    plan_id = Map.get(record, :usage_plan_id)
    name = Map.get(names, plan_id)

    Map.merge(record, %{
      usage_plan_name: name,
      usage_plan_deleted: is_binary(plan_id) and is_nil(name)
    })
  end

  defp fetch_plan_names(tenant_id, plan_ids) do
    case plan_ids |> Enum.filter(&is_binary/1) |> Enum.uniq() do
      [] -> {:ok, %{}}
      _ids when is_nil(tenant_id) -> :error
      ids -> read_plan_names(tenant_id, ids)
    end
  end

  defp read_plan_names(tenant_id, ids) do
    UsagePlan
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id, :name])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, plans} ->
        {:ok, Map.new(plans, &{&1.id, &1.name})}

      {:error, error} ->
        Logger.error("[RecordedCaller] could not read usage plan names: #{inspect(error)}")
        :error
    end
  end

  defp name(auth_info) do
    case text(Map.get(auth_info, :display_name)) || text(Map.get(auth_info, :subject)) do
      nil -> nil
      name -> String.slice(name, 0, @name_cap)
    end
  end

  defp plan_id(auth_info), do: text(Map.get(auth_info, :usage_plan_id))

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_value), do: nil
end
