defmodule AlterneraProxy.Logging.FileLogFormatTest do
  @moduledoc """
  The rotating file handlers must render the same request metadata the
  console does. Their template used to be `time level msg`, so `con_id`,
  `ten_id`, `request_id` and `exch_id` never reached `logs/`.
  """
  use ExUnit.Case, async: false

  # The handler test raises this module's log level to punch through the test
  # env's `level: :none`, which also lets the event reach the default console
  # handler and prints it in the middle of a suite run. Capturing keeps the
  # output for a failure and off the screen otherwise; the file handler the
  # test installs receives the event either way.
  @moduletag :capture_log

  require Logger

  alias AlterneraProxy.Logging.FileLogFormat

  test "the template carries every console metadata key" do
    console_keys = Application.get_env(:logger, :default_formatter)[:metadata]
    assert is_list(console_keys) and console_keys != []
    assert FileLogFormat.metadata_keys() == console_keys

    template_keys = for {key, _if_exists, _else} <- FileLogFormat.template(), do: key
    assert template_keys == console_keys
  end

  test "the exchange's trace is one of the keys, next to exch_id (spec 054)" do
    keys = FileLogFormat.metadata_keys()
    assert :trace_id in keys

    assert Enum.find_index(keys, &(&1 == :trace_id)) ==
             Enum.find_index(keys, &(&1 == :exch_id)) + 1
  end

  test "renders present keys as key=value and omits absent ones" do
    config = FileLogFormat.formatter_config()

    event = %{
      level: :info,
      msg: {:string, "proxied request"},
      meta: %{time: 1_700_000_000_000_000, con_id: 42, ten_id: "tenant-1"}
    }

    line = event |> FileLogFormat.format(config) |> IO.chardata_to_string()

    assert line =~ " info "
    assert line =~ "con_id=42 "
    assert line =~ "ten_id=tenant-1 "
    refute line =~ "request_id="
    refute line =~ "exch_id="
    assert String.ends_with?(line, "proxied request\n")
  end

  test "the formatter config passes :logger_formatter's own check" do
    assert FileLogFormat.check_config(FileLogFormat.formatter_config()) == :ok
  end

  test "a line without any request metadata stays time level msg" do
    config = FileLogFormat.formatter_config()

    event = %{
      level: :error,
      msg: {:string, "boot"},
      meta: %{time: 1_700_000_000_000_000}
    }

    line = event |> FileLogFormat.format(config) |> IO.chardata_to_string()
    assert line =~ ~r/^\S+ error boot\n$/
  end

  test "a real :logger_std_h handler using the formatter writes the metadata to its file" do
    dir = Path.join(System.tmp_dir!(), "file_log_format_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    file = Path.join(dir, "test.log")
    handler_id = :file_log_format_test_handler

    :ok =
      :logger.add_handler(handler_id, :logger_std_h, %{
        config: %{file: String.to_charlist(file)},
        level: :info,
        formatter: {FileLogFormat, FileLogFormat.formatter_config()}
      })

    # The test env runs the primary level at :none; a module-level override
    # lets this module's events through to the handler.
    :ok = Logger.put_module_level(__MODULE__, :info)

    on_exit(fn ->
      Logger.delete_module_level(__MODULE__)
      :logger.remove_handler(handler_id)
      File.rm_rf!(dir)
    end)

    marker = "file-log-format-#{System.unique_integer([:positive])}"
    Logger.info(marker, con_id: 77, ten_id: "tenant-abc", exch_id: "ex-1")
    :ok = :logger_std_h.filesync(handler_id)

    assert [line] =
             file
             |> File.read!()
             |> String.split("\n", trim: true)
             |> Enum.filter(&(&1 =~ marker))

    assert line =~ "con_id=77 "
    assert line =~ "ten_id=tenant-abc "
    assert line =~ "exch_id=ex-1 "
    assert String.ends_with?(line, marker)
  end
end
