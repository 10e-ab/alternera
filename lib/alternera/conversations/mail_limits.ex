defmodule Alternera.Conversations.MailLimits do
  @moduledoc """
  The hourly limits on mail out of and into conversations. Mail goes out
  from the installation's one sender, so each limit but the received ones
  counts across every tenant.

  | limit                | an hour | counts, for                                        |
  |----------------------|---------|----------------------------------------------------|
  | `:copies_by_member`  | 20      | copies of what someone said, by the member who wrote it down |
  | `:copies_to_address` | 5       | the same copies, to one address                    |
  | `:told_by_writer`    | 100     | mails at once about messages one person wrote      |
  | `:told_to_address`   | 20      | mails at once about conversations, to one address  |
  | `:received_from`     | 60      | mails taken from one address, in one tenant        |
  | `:received_on`       | 200     | mails taken into one conversation from strangers   |

  A mail is counted before it goes (`take/1`), as a row of `MailCount`, and
  the count given back when it does not (`give_back/1`). The row is written
  first and the hour's rows counted after, so mails at the same moment see
  each other and together never pass a limit. A count that fails is over
  the limit.
  """

  require Ash.Query
  require Logger

  alias Alternera.Conversations.MailCount
  alias Alternera.SystemActor

  @hour 3600

  @limits %{
    copies_by_member: 20,
    copies_to_address: 5,
    told_by_writer: 100,
    told_to_address: 20,
    received_from: 60,
    received_on: 200
  }

  @type limit ::
          :copies_by_member
          | :copies_to_address
          | :told_by_writer
          | :told_to_address
          | :received_from
          | :received_on

  @doc "How many an hour `limit` allows."
  @spec limit(limit()) :: pos_integer()
  def limit(limit), do: Map.fetch!(@limits, limit)

  @doc """
  Counts one mail against each `{limit, whose}`. Answers `{:ok, taken}` for
  `give_back/1`, or `{:error, limit}` naming the first one that is reached,
  with nothing counted.
  """
  @spec take([{limit(), String.t()}]) :: {:ok, [MailCount.t()]} | {:error, limit()}
  def take(limits) do
    Enum.reduce_while(limits, {:ok, []}, fn {limit, whose}, {:ok, taken} ->
      case take_one(limit, whose) do
        {:ok, count} ->
          {:cont, {:ok, [count | taken]}}

        :reached ->
          give_back(taken)
          {:halt, {:error, limit}}
      end
    end)
  end

  defp take_one(limit, whose) do
    key = key(limit, whose)

    case Ash.create(MailCount, %{key: key}, actor: SystemActor.new()) do
      {:ok, count} ->
        if within?(limit, key), do: {:ok, count}, else: undo(count)

      {:error, error} ->
        Logger.error("Mail limits: keeping a count of #{limit} failed: #{inspect(error)}")
        :reached
    end
  end

  defp within?(limit, key) do
    case counted(key) do
      {:ok, number} ->
        number <= limit(limit)

      {:error, error} ->
        Logger.error("Mail limits: counting #{limit} failed: #{inspect(error)}")
        false
    end
  end

  defp undo(count) do
    give_back([count])
    :reached
  end

  defp counted(key) do
    MailCount
    |> Ash.Query.filter(key == ^key and inserted_at > ^an_hour_ago())
    |> Ash.count(actor: SystemActor.new())
  end

  @doc """
  Takes counts back, for a mail that did not go. One that cannot be taken
  back stays its hour: that errs toward fewer mails.
  """
  @spec give_back([MailCount.t()]) :: :ok
  def give_back(taken) do
    Enum.each(taken, fn count ->
      case Ash.destroy(count, actor: SystemActor.new()) do
        :ok -> :ok
        {:error, error} -> Logger.error("Mail limits: giving back failed: #{inspect(error)}")
      end
    end)
  end

  @doc "Deletes the counts older than an hour."
  @spec prune() :: :ok
  def prune do
    MailCount
    |> Ash.Query.filter(inserted_at <= ^an_hour_ago())
    |> Ash.bulk_destroy(:destroy, %{}, actor: SystemActor.new(), return_errors?: true)
    |> case do
      %{status: :success} ->
        :ok

      %{errors: errors} ->
        Logger.error("Mail limits: deleting old counts failed: #{inspect(errors)}")
        :ok
    end
  end

  defp an_hour_ago, do: DateTime.add(DateTime.utc_now(), -@hour, :second)

  # An address counts whatever its case.
  defp key(limit, whose) do
    whose = whose |> String.trim() |> String.downcase()
    :sha256 |> :crypto.hash("#{limit}:#{whose}") |> Base.encode16(case: :lower)
  end
end
