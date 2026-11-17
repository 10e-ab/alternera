defmodule AlterneraProxy.Pipelines.BodyClaim do
  @moduledoc """
  What a step that loads bodies into memory claims from the instance's
  held-bytes budget (`Proxy.HeldBytesBudget`) before it reads them:
  `@factor` times their bytes, at least `@floor_bytes`, an estimate of
  what parsing and rebuilding a body takes, not a bound (the step's heap
  limit, `Plugin.Provisional.StepHeap`, is the bound). Bodies within the
  inline threshold (`BodyStorage.inline_threshold/0`) claim nothing.

  The runner claims for a step it hands bodies to (`Pipelines.Runner`),
  and a step that takes handles claims through the plugin host when a
  JSON path reads a spooled body (`Plugin.Host.claim_held_bytes/1`). The
  codec's claim for the held body stays as it is, so a body is counted
  twice.

  A claim the budget cannot take is tried again every `@retry_ms` until
  the wait given runs out (`claim/2`), then refused as the instance's
  load (`:busy`). A claim larger than the budget's whole limit as set
  (before memory pressure lowers it, `HeldBytesBudget.scale_limit/2`)
  never fits and is refused at once as the bodies' size (`:size`).

  The runner gives a step's task the wait it may spend on a claim
  (`put_wait/1`), at most a second and half the step's time; a claim the
  plugin host makes for the step (`Plugin.Host.claim_held_bytes/1`) waits
  what is left of it (`wait_left/0`).
  """

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.Proxy.HeldBytesBudget
  alias AlterneraProxy.Proxy.Streaming.BodyRewrite.Unheld

  @factor 10
  @floor_bytes 8 * 1_048_576
  @retry_ms 25

  @typedoc "Why a claim was refused, with what it asked and the limit it met."
  @type refusal :: %{
          kind: :size | :busy,
          bytes: pos_integer(),
          loaded: non_neg_integer(),
          limit: non_neg_integer()
        }

  @doc "The bytes claimed for bodies of `loaded` bytes; 0 within the inline threshold."
  @spec bytes(non_neg_integer()) :: non_neg_integer()
  def bytes(loaded) when is_integer(loaded) and loaded >= 0 do
    if loaded > BodyStorage.inline_threshold(),
      do: max(@factor * loaded, @floor_bytes),
      else: 0
  end

  @doc """
  Claims for bodies of `loaded` bytes in the calling process, waiting up
  to `wait_ms` for room. `{:ok, nil}` when nothing is claimed.
  """
  @spec claim(non_neg_integer(), non_neg_integer()) ::
          {:ok, HeldBytesBudget.claim()} | {:error, refusal()}
  def claim(loaded, wait_ms) do
    case bytes(loaded) do
      0 -> {:ok, nil}
      bytes -> claim_until(bytes, loaded, System.monotonic_time(:millisecond) + wait_ms)
    end
  end

  defp claim_until(bytes, loaded, deadline) do
    case HeldBytesBudget.claim(bytes) do
      {:ok, claim} ->
        {:ok, claim}

      # Whether it could ever fit is judged against the limit as set, not
      # the share of it memory pressure leaves in force: a claim refused
      # only while the instance is short is its load, never the size.
      {:error, :budget_exhausted} ->
        stats = HeldBytesBudget.stats()
        limit = Map.get(stats, :base_limit_bytes, stats.limit_bytes)

        cond do
          limit > 0 and bytes > limit ->
            {:error, %{kind: :size, bytes: bytes, loaded: loaded, limit: limit}}

          System.monotonic_time(:millisecond) + @retry_ms > deadline ->
            {:error, %{kind: :busy, bytes: bytes, loaded: loaded, limit: limit}}

          true ->
            Process.sleep(@retry_ms)
            claim_until(bytes, loaded, deadline)
        end
    end
  end

  @wait_key {__MODULE__, :wait_until}
  @default_wait_ms 1_000

  @doc """
  Sets how long claims in the calling process may wait for room, from
  now: the runner's step task, with the step's time left.
  """
  @spec put_wait(non_neg_integer()) :: :ok
  def put_wait(wait_ms) do
    Process.put(@wait_key, System.monotonic_time(:millisecond) + wait_ms)
    :ok
  end

  @doc """
  What is left of the wait `put_wait/1` set in the calling process, or a
  second when none was set.
  """
  @spec wait_left() :: non_neg_integer()
  def wait_left do
    case Process.get(@wait_key) do
      nil -> @default_wait_ms
      until -> max(until - System.monotonic_time(:millisecond), 0)
    end
  end

  @doc "Gives a claim back (`claim/2`)."
  @spec release(HeldBytesBudget.claim()) :: :ok
  defdelegate release(claim), to: HeldBytesBudget

  @doc """
  The step error a refusal of `kind` is in `phase`, for the runner and the
  plugins that claim through the host (`Plugin.Host.claim_refusal/2`): a
  claim that could never fit is the body's size (`body_too_large`, 413 for
  a request, 502 for a response), one refused for the instance's load is
  `memory_limit`, 503 with the budget's `Retry-After` for a request and 502
  for a response.
  """
  @spec answer(:size | :busy, atom()) :: %{
          required(:type) => String.t(),
          required(:status) => pos_integer(),
          optional(:retry_after_ms) => pos_integer()
        }
  def answer(kind, phase) do
    request? = phase in [:request, :request_body]

    case kind do
      :size ->
        %{type: "body_too_large", status: if(request?, do: 413, else: 502)}

      :busy when request? ->
        %{
          type: "memory_limit",
          status: 503,
          retry_after_ms: Unheld.retry_after_ms(Unheld.budget(), :request)
        }

      :busy ->
        %{type: "memory_limit", status: 502}
    end
  end

  @doc "What a refusal says, for the step's error."
  @spec message(refusal(), String.t()) :: String.t()
  def message(%{kind: :size} = refusal, what) do
    "#{what} would hold about #{mib(refusal.bytes)} MiB for #{refusal.loaded} body bytes, " <>
      "more than the proxy's whole held-bytes budget of #{mib(refusal.limit)} MiB"
  end

  def message(%{kind: :busy} = refusal, what) do
    "the proxy's held-bytes budget could not take the #{mib(refusal.bytes)} MiB " <>
      "#{what} would hold for #{refusal.loaded} body bytes"
  end

  defp mib(bytes), do: Float.round(bytes / 1_048_576, 1)
end
