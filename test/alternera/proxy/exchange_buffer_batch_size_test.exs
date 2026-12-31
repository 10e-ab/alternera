defmodule Alternera.Proxy.ExchangeBufferBatchSizeTest do
  @moduledoc """
  `EXCHANGE_BUFFER_BATCH_SIZE` in `config/runtime.exs`, and the limit it
  keeps: a full batch has to fit in one PostgreSQL statement.
  """
  # async: false — reading the runtime config means changing the environment.
  use Alternera.DataCase, async: false

  @moduletag :use_traffic_repo

  @env "EXCHANGE_BUFFER_BATCH_SIZE"
  @max_batch_size 800
  @max_parameters 65_535

  setup do
    saved = System.get_env(@env)
    System.delete_env(@env)

    on_exit(fn ->
      if saved, do: System.put_env(@env, saved), else: System.delete_env(@env)
    end)
  end

  defp configured do
    "config/runtime.exs"
    |> Config.Reader.read!(env: :test)
    |> get_in([:alternera, :exchange_buffer])
  end

  test "unset leaves the default of config.exs, 500" do
    assert configured() == nil

    assert "config/config.exs"
           |> Config.Reader.read!(env: :test)
           |> get_in([:alternera, :exchange_buffer, :flush_batch_size]) == 500
  end

  test "a size is used as given" do
    for size <- [1, 100, @max_batch_size] do
      System.put_env(@env, to_string(size))
      assert configured() == [flush_batch_size: size]
    end
  end

  test "a size that cannot work stops the boot" do
    for value <- ["", "0", "-1", "many", "#{@max_batch_size + 1}"] do
      System.put_env(@env, value)
      assert_raise ArgumentError, ~r/#{@env}/, fn -> configured() end
    end
  end

  test "the largest batch fits in one statement with every column bound" do
    %{rows: [[columns]]} =
      Alternera.TrafficRepo.query!("""
      SELECT count(*) FROM information_schema.columns
      WHERE table_name = 'http_exchanges' AND table_schema = current_schema()
      """)

    assert columns > 0
    assert @max_batch_size * columns <= @max_parameters
  end
end
