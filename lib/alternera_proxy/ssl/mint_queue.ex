defmodule AlterneraProxy.SSL.MintQueue do
  @moduledoc """
  The order in which `AlterneraProxy.SSL.CertificateManager` mints leaves.
  A pure data structure: the manager owns one and runs what it hands out.

  A leaf is minted for whatever hostname a client writes after `CONNECT`,
  so a client decides how much minting its tenant asks for. Two rules keep
  that between the client and its own tenant:

    * **one mint per tenant at a time.** A tenant's jobs run in the order
      they arrived. That also means two jobs never write the same leaf
      file, since a leaf lives under its tenant's directory.
    * **tenants take turns.** At most `max_running` tenants mint at once.
      A tenant whose job ends goes to the back of the line if it has more,
      so a tenant with a thousand jobs waiting delays another tenant's
      first job by the mints already running, not by its backlog.

  Nothing is refused and nothing is dropped here: a job waits.
  """

  @enforce_keys [:max_running]
  defstruct [:max_running, running: MapSet.new(), ready: :queue.new(), pending: %{}]

  @typedoc "What jobs are grouped by; the tenant id, or `nil` for the tenant-less path."
  @type tenant :: term()
  @type job :: term()

  @type t :: %__MODULE__{
          max_running: pos_integer(),
          # tenants with a job in flight
          running: MapSet.t(tenant()),
          # tenants with jobs waiting and none in flight, in turn order
          ready: :queue.queue(tenant()),
          # the waiting jobs of each tenant that has any
          pending: %{optional(tenant()) => :queue.queue(job())}
        }

  @spec new(pos_integer()) :: t()
  def new(max_running) when is_integer(max_running) and max_running > 0 do
    %__MODULE__{max_running: max_running}
  end

  @doc "Adds a job for `tenant`."
  @spec push(t(), tenant(), job()) :: t()
  def push(%__MODULE__{} = queue, tenant, job) do
    case queue.pending do
      %{^tenant => jobs} ->
        %{queue | pending: Map.put(queue.pending, tenant, :queue.in(job, jobs))}

      pending ->
        pending = Map.put(pending, tenant, :queue.in(job, :queue.new()))

        if MapSet.member?(queue.running, tenant) do
          %{queue | pending: pending}
        else
          %{queue | pending: pending, ready: :queue.in(tenant, queue.ready)}
        end
    end
  end

  @doc """
  The next job that may start now, with its tenant marked as running, or
  `:none` when every slot is taken or nothing waits. Call `done/2` when the
  job ends.
  """
  @spec pop(t()) :: {:ok, tenant(), job(), t()} | :none
  def pop(%__MODULE__{} = queue) do
    with true <- MapSet.size(queue.running) < queue.max_running,
         {{:value, tenant}, ready} <- :queue.out(queue.ready) do
      {{:value, job}, jobs} = :queue.out(Map.fetch!(queue.pending, tenant))

      pending =
        if :queue.is_empty(jobs),
          do: Map.delete(queue.pending, tenant),
          else: Map.put(queue.pending, tenant, jobs)

      {:ok, tenant, job,
       %{queue | ready: ready, pending: pending, running: MapSet.put(queue.running, tenant)}}
    else
      _ -> :none
    end
  end

  @doc "Marks the running job of `tenant` as ended."
  @spec done(t(), tenant()) :: t()
  def done(%__MODULE__{} = queue, tenant) do
    running = MapSet.delete(queue.running, tenant)

    if Map.has_key?(queue.pending, tenant) do
      %{queue | running: running, ready: :queue.in(tenant, queue.ready)}
    else
      %{queue | running: running}
    end
  end
end
