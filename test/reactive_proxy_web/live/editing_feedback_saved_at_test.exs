defmodule ReactiveProxyWeb.EditingFeedbackSavedAtTest do
  @moduledoc """
  The time under *Saved outside this editor* reads in the viewer's timezone.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ReactiveProxyWeb.EditingFeedback

  @at ~U[2026-10-17 16:16:05Z]

  test "the viewer's timezone moves the time" do
    assert EditingFeedback.saved_at(@at, %{timezone: "Europe/Stockholm"}) == "18:16"
  end

  test "the draft's ISO string reads the same as a DateTime" do
    assert EditingFeedback.saved_at("2026-10-17T16:16:05.123456Z", %{timezone: "Europe/Stockholm"}) ==
             "18:16"
  end

  test "no user, or no timezone, reads UTC" do
    assert EditingFeedback.saved_at(@at, nil) == "16:16"
    assert EditingFeedback.saved_at(@at, %{timezone: nil}) == "16:16"
  end

  test "an unknown timezone says UTC" do
    capture_log(fn ->
      assert EditingFeedback.saved_at(@at, %{timezone: "Mars/Olympus"}) == "16:16 UTC"
    end)
  end

  test "an unknown time is nil" do
    assert EditingFeedback.saved_at(nil, %{timezone: "Europe/Stockholm"}) == nil

    capture_log(fn -> assert EditingFeedback.saved_at("soon", nil) == nil end)
  end
end
