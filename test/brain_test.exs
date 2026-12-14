defmodule SootGhost.BrainTest do
  use ExUnit.Case, async: true

  alias SootGhost.Test.{Collector, FakeDevice, Script}

  defp start_ghost(turns, opts \\ []) do
    device = Keyword.get_lazy(opts, :device, fn -> FakeDevice.start() end)
    script = Script.start(turns)
    name = :"ghost_#{:erlang.unique_integer([:positive])}"

    ghost_opts =
      [
        name: name,
        device: device,
        provider: {:session, model_fun: Script.model_fun(script)},
        reporters: [{Collector, self()}],
        boot_event: false,
        settle_ms: 20,
        min_interval_ms: 10
      ]
      |> Keyword.merge(Keyword.drop(opts, [:device]))

    start_supervised!({SootGhost, ghost_opts})
    %{ghost: name, device: device, script: script}
  end

  defp kinds(entries), do: Enum.map(entries, & &1.kind)

  test "an event wakes the agent, it acts through a ready-made tool, and all of it is reported" do
    %{ghost: ghost, device: device, script: script} =
      start_ghost([
        {"lua_run_tool",
         %{"name" => "action_claim_config", "arguments" => %{"payload" => %{"slot" => 3}}}},
        "Claimed config slot 3 because the backend asked."
      ])

    SootGhost.notify(:command, "The backend sent the command \"ask\".",
      data: %{"text" => "claim slot 3"},
      ghost: ghost
    )

    assert :ok = SootGhost.settle(ghost)

    # The model saw the event, its (empty) notes and the tools on offer.
    prompt = Script.prompt(script, 1)
    assert prompt =~ "Wake #1"
    assert prompt =~ ~s(command: The backend sent the command "ask". {"text":"claim slot 3"})
    assert prompt =~ "Your notes: none."
    assert prompt =~ "- action_claim_config(payload) — Call the backend action \"claim_config\"."
    refute prompt =~ "ghost_activity"

    # It acted on the device.
    assert [["claim_config", %{"slot" => 3}, _]] = FakeDevice.calls(device, :call_action)

    # And everything was reported, in order.
    entries = Collector.drain()
    assert kinds(entries) == ~w(wake effect lua thought done)
    [wake, effect, lua, thought, done] = entries

    assert wake.summary =~ "1 event"
    assert effect.summary == "call claim_config"

    assert Jason.decode!(effect.detail) == %{
             "payload" => %{"slot" => 3},
             "result" => %{"echo" => %{"slot" => 3}}
           }

    assert lua.summary =~ "lua_run_tool: return soot.call"
    assert lua.detail =~ ~s(--> {"echo":{"slot":3}})
    assert lua.tokens == 20
    assert thought.summary == "Claimed config slot 3 because the backend asked."
    assert done.ok and done.tokens == 30
    assert Enum.all?(entries, &(&1.wake == 1))

    assert_received {:ghost_status, :thinking}
    assert_received {:ghost_status, :idle}

    assert %{
             state: :idle,
             wake: 1,
             queued: 0,
             outcomes: [%{wake: 1, text: "Claimed config" <> _}]
           } =
             SootGhost.status(ghost)
  end

  test "events arriving together are one wake; the conversation does not carry over" do
    %{ghost: ghost, script: script} = start_ghost(["Noted both.", "Second wake."])

    SootGhost.notify(:door, "The door opened.", ghost: ghost)
    SootGhost.notify(:door, "The door closed.", ghost: ghost)
    assert :ok = SootGhost.settle(ghost)

    SootGhost.notify(:tick, "Routine check.", ghost: ghost)
    assert :ok = SootGhost.settle(ghost)

    [first, second] = Script.seen(script)
    assert Script.prompt(script, 1) =~ "1. "
    assert Script.prompt(script, 1) =~ "2. "
    # System prompt plus this wake's prompt, nothing from the first wake...
    assert length(first.messages) == 2
    assert length(second.messages) == 2
    # ...except what memory carries.
    assert Script.prompt(script, 2) =~ "What you said at recent wakes:\n- #1: Noted both."
  end

  test "a note is remembered, shown at the next wake, reported and saved to disk" do
    path =
      Path.join(System.tmp_dir!(), "soot_ghost_memory_#{:erlang.unique_integer([:positive])}")

    on_exit(fn -> File.rm(path) end)

    %{ghost: ghost, script: script} =
      start_ghost(
        [
          {"lua_run_tool",
           %{"name" => "note", "arguments" => %{"text" => "the door sensor is flaky"}}},
          "Noted.",
          "Still flaky."
        ],
        memory_path: path
      )

    SootGhost.notify(:door, "The door opened 40 times in a minute.", ghost: ghost)
    assert :ok = SootGhost.settle(ghost)
    assert "note" in kinds(Collector.drain())

    SootGhost.notify(:door, "The door opened.", ghost: ghost)
    assert :ok = SootGhost.settle(ghost)

    assert Script.prompt(script, 3) =~ "Your notes:\n1. the door sensor is flaky"
    restored = SootGhost.Memory.load(SootGhost.Memory.new(), File.read!(path))
    assert [%{text: "the door sensor is flaky"}] = restored.notes
    assert restored.wake >= 1
  end

  test "a blocked operation is reported as failed and the agent is told why" do
    %{ghost: ghost, device: device, script: script} =
      start_ghost(
        [
          {"lua_eval", %{"code" => ~s|return soot.call("claim_config", {})|}},
          "I may not do that."
        ],
        policy: fn _op, _name, _payload -> {:block, "read-only demo"} end
      )

    SootGhost.notify(:command, "Claim a config.", ghost: ghost)
    assert :ok = SootGhost.settle(ghost)

    assert FakeDevice.calls(device, :call_action) == []
    entries = Collector.drain()
    assert %{ok: false, summary: "call claim_config"} = Enum.find(entries, &(&1.kind == "effect"))
    assert %{ok: false} = Enum.find(entries, &(&1.kind == "lua"))

    [_first, second] = Script.seen(script)
    tool_result = second.messages |> List.last() |> SootGhost.Hailo.ChatML.text()
    assert tool_result =~ "not allowed: read-only demo"
  end

  test "a failing model is reported and the next wake waits for the backoff" do
    script_error = fn _context, _config, _ctx -> {:error, "accelerator on fire"} end

    %{ghost: ghost} =
      start_ghost([], provider: {:session, model_fun: script_error}, error_backoff_ms: 50)

    SootGhost.notify(:door, "The door opened.", ghost: ghost)
    assert :ok = SootGhost.settle(ghost)

    entries = Collector.drain()
    assert %{kind: "done", ok: false, summary: "failed: accelerator on fire"} = List.last(entries)
    assert %{last: %{result: {:error, "accelerator on fire"}}} = SootGhost.status(ghost)
    assert [%{text: "failed: accelerator on fire"}] = SootGhost.status(ghost).outcomes
  end

  test "the agent can wake itself, a bounded number of times" do
    %{ghost: ghost} = start_ghost([])
    assert :ok = SootGhost.Brain.wake_in(ghost, 3600, "check the vents")
    for _ <- 1..3, do: assert(:ok = SootGhost.Brain.wake_in(ghost, 3600, "again"))
    assert {:error, "already 4" <> _} = SootGhost.Brain.wake_in(ghost, 3600, "too many")
  end

  test "a wake that overruns is cancelled and reported as a timeout" do
    slow = fn _context, _config, ctx ->
      # A model call that only ends when the run is cancelled.
      Stream.repeatedly(fn -> Process.sleep(10) end)
      |> Enum.find(fn _ -> Epix.Abort.cancelled?(ctx.abort) end)

      {:error, :cancelled}
    end

    %{ghost: ghost} = start_ghost([], provider: {:session, model_fun: slow}, wake_timeout_ms: 50)

    SootGhost.notify(:door, "The door opened.", ghost: ghost)
    assert :ok = SootGhost.settle(ghost)

    assert %{kind: "done", ok: false, summary: "failed: wake_timeout"} =
             List.last(Collector.drain())
  end

  test "the boot event and the tick wake the agent without anything happening" do
    %{ghost: ghost, script: script} =
      start_ghost(["Hello.", "Nothing."], boot_event: true, tick_interval_ms: 80)

    assert :ok = SootGhost.settle(ghost)
    assert Script.prompt(script, 1) =~ "boot: You just started"

    Process.sleep(120)
    assert :ok = SootGhost.settle(ghost)
    assert Script.prompt(script, 2) =~ "tick: Routine check"
  end
end
