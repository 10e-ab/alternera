defmodule AlterneraProxy.BodyPatternsLimitTest do
  @moduledoc """
  A tenant's mask or redaction pattern that runs past the match limit on a
  body. `Regex.replace/3` reports that as "nothing matched" and returns the
  body as it was, so the value the pattern was written to hide was stored,
  shown and searchable. The body is the client's or the upstream's, so
  whoever sends it chooses whether the pattern finishes.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.BodyPatterns

  @pattern "secret=(a+)+$"
  @body "secret=" <> String.duplicate("a", 40) <> "!"
  @warning "[test] pattern failed."

  setup do
    Logger.put_module_level(BodyPatterns, :warning)
    on_exit(fn -> Logger.delete_module_level(BodyPatterns) end)
  end

  test "substitute/4 gives the token for the whole body, and says so" do
    log =
      capture_log(fn ->
        assert BodyPatterns.substitute(@body, [@pattern], "[REDACTED]", @warning) ==
                 "[REDACTED]"
      end)

    assert log =~ "match_limit"
    assert log =~ @pattern
  end

  test "substitute/4 still applies the patterns that finish" do
    assert BodyPatterns.substitute("k=1 secret=aaa", ["secret=a+$"], "***", @warning) ==
             "k=1 secret=***"
  end

  test "remove/3 leaves nothing to search" do
    capture_log(fn -> assert BodyPatterns.remove(@body, [@pattern], @warning) == "" end)
  end

  test "any_match?/3 counts the body as holding masked data" do
    capture_log(fn -> assert BodyPatterns.any_match?(@body, [@pattern], @warning) end)
  end
end
