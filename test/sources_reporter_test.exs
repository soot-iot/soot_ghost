defmodule SootGhost.SourcesReporterTest do
  use ExUnit.Case, async: true

  alias SootGhost.{Activity, Sources}
  alias SootGhost.Test.{Collector, FakeDevice, Script}

  defp start_ghost(turns, opts) do
    device = FakeDevice.start()
    script = Script.start(turns)
    name = :"src_ghost_#{:erlang.unique_integer([:positive])}"

    start_supervised!(
      {SootGhost,
       [
         name: name,
         device: device,
         provider: {:session, model_fun: Script.model_fun(script)},
         boot_event: false,
         settle_ms: 20
       ] ++ opts}
    )

    %{ghost: name, device: device, script: script}
  end

  describe "sources" do
    test "the device runtime's telemetry events reach the agent, coalesced" do
      %{ghost: ghost, script: script} =
        start_ghost(["Network blip, nothing to do."], sources: [telemetry: :default])

      :telemetry.execute([:soot_device, :mqtt, :disconnect], %{}, %{reason: :tcp_closed})
      :telemetry.execute([:soot_device, :mqtt, :connect], %{}, %{transport: Fake})

      :telemetry.execute([:soot_device, :contract, :refresh, :stop], %{duration_ms: 3}, %{
        result: :unchanged
      })

      :telemetry.execute([:soot_device, :pipeline, :drop], %{rows: 4}, %{
        stream: "door",
        reason: :outbox_full
      })

      :telemetry.execute([:soot_device, :pipeline, :drop], %{rows: 1}, %{
        stream: "ghost_activity",
        reason: :outbox_full
      })

      assert :ok = SootGhost.settle(ghost)
      prompt = Script.prompt(script, 1)

      assert prompt =~ "mqtt: MQTT connected to the broker. (x2)"
      assert prompt =~ "telemetry: 4 telemetry rows of door were dropped: outbox_full."
      refute prompt =~ "ghost_activity"
      refute prompt =~ "contract"
    end

    test "translations of the health and contract events" do
      finding = %{
        message: "memory is climbing",
        kind: :trend,
        metric: "vm.memory_kb",
        severity: :warning
      }

      assert {:health, "Health finding raised: memory is climbing (vm.memory_kb, warning).",
              key: _} =
               Sources.translate(
                 [:mobius_smarts, :finding, :raised],
                 %{},
                 %{finding: finding},
                 []
               )

      assert {:health, "Device health went from ok to degraded.", _} =
               Sources.translate(
                 [:mobius_smarts, :health, :level_changed],
                 %{},
                 %{level: :degraded, previous: :ok},
                 []
               )

      assert {:contract, "The backend published a new contract" <> _, _} =
               Sources.translate(
                 [:soot_device, :contract, :refresh, :stop],
                 %{},
                 %{result: :updated},
                 []
               )

      assert {:enrollment, "Enrollment failed: " <> _, _} =
               Sources.translate(
                 [:soot_device, :enrollment, :stop],
                 %{},
                 %{result: {:error, :econnrefused}},
                 []
               )
    end

    test "a custom telemetry event with its own wording" do
      event = [:greenhouse, :vent, :"stuck_#{:erlang.unique_integer([:positive])}"]
      wording = fn %{celsius: c}, _meta -> {:vent, "The north vent is stuck at #{c} C."} end

      %{ghost: ghost, script: script} =
        start_ghost(["Noted."], sources: [telemetry: [{event, wording}]])

      :telemetry.execute(event, %{celsius: 3}, %{})
      assert :ok = SootGhost.settle(ghost)
      assert Script.prompt(script, 1) =~ "vent: The north vent is stuck at 3 C."
    end

    test "commands, desired shadow values and topic messages are passed on" do
      %{ghost: ghost, device: device, script: script} =
        start_ghost(["Understood."],
          sources: [commands: [:ask], shadow: [:mode], topics: [:notices]]
        )

      # Registration happens once the sources process has started.
      assert eventually(fn ->
               FakeDevice.deliver(device, :command, "ask", %{"text" => "how are you?"}) == :ok
             end)

      assert :ok = FakeDevice.deliver(device, :shadow, "mode", "eco")
      assert :ok = FakeDevice.deliver(device, :topic, "notices", %{"maintenance" => "tonight"})

      assert :ok = SootGhost.settle(ghost)
      prompt = Script.prompt(script, 1)
      assert prompt =~ ~s(command: The backend sent the command "ask". {"text":"how are you?"})
      assert prompt =~ ~s(shadow: The backend wants mode to be: "eco")
      assert prompt =~ ~s(topic: A message arrived on notices. {"maintenance":"tonight"})
    end
  end

  describe "the Soot reporter" do
    test "each entry is a row on the activity stream, with the model's name" do
      device = FakeDevice.start()

      script =
        Script.start([{"lua_run_tool", %{"name" => "health", "arguments" => %{}}}, "Healthy."])

      name = :"rep_ghost_#{:erlang.unique_integer([:positive])}"

      start_supervised!(
        {SootGhost,
         name: name,
         device: device,
         provider: {:session, model_fun: Script.model_fun(script), model_name: "scripted"},
         reporters: [
           {SootGhost.Reporter.Soot, device: device, topic: "events", shadow_key: "ghost_status"},
           {Collector, self()}
         ],
         boot_event: false,
         settle_ms: 20}
      )

      SootGhost.notify(:tick, "Routine check.", ghost: name)
      assert :ok = SootGhost.settle(name)

      rows = for ["ghost_activity", row] <- FakeDevice.calls(device, :report), do: row
      assert Enum.map(rows, & &1["kind"]) == ~w(wake lua thought done)
      assert Enum.all?(rows, &(&1["model"] == "scripted" and &1["wake"] == 1))

      lua = Enum.at(rows, 1)
      assert lua["ok"] == true and lua["tokens"] == 20
      assert lua["detail"] =~ "return soot.health()"
      # No nil columns are sent, and the same entries go out on the topic with a time.
      refute Map.has_key?(Enum.at(rows, 2), "detail")
      published = for ["events", payload] <- FakeDevice.calls(device, :publish), do: payload
      assert length(published) == 4
      assert {:ok, _, _} = DateTime.from_iso8601(hd(published)["at"])

      # The reporter's own writes are not the agent's: nothing counted as an effect.
      refute "effect" in Enum.map(Collector.drain(), & &1.kind)

      assert [["ghost_status", "thinking"], ["ghost_status", "idle"]] =
               FakeDevice.calls(device, :shadow_report)
    end

    test "a reporter that fails or raises does not stop the others or the agent" do
      defmodule Broken do
        @behaviour SootGhost.Reporter
        def report(:raise, _activity), do: raise("no network")
        def report(:error, _activity), do: {:error, :enoent}
      end

      script = Script.start(["Fine."])
      name = :"broken_ghost_#{:erlang.unique_integer([:positive])}"

      start_supervised!(
        {SootGhost,
         name: name,
         provider: {:session, model_fun: Script.model_fun(script)},
         reporters: [{Broken, :raise}, {Broken, :error}, {Collector, self()}],
         boot_event: false,
         settle_ms: 10}
      )

      ExUnit.CaptureLog.capture_log(fn ->
        SootGhost.notify(:tick, "Routine check.", ghost: name)
        assert :ok = SootGhost.settle(name)
      end)

      assert Enum.map(Collector.drain(), & &1.kind) == ~w(wake thought done)
    end
  end

  test "activity entries are clipped to what a row should carry" do
    {[entry], _} =
      Activity.fold(
        %Activity.State{wake: 2},
        {:event,
         {:lua_result,
          %{tool: "lua_eval", code: String.duplicate("x = 1\n", 2000), result: "ok", ok: true}}}
      )

    assert String.length(entry.detail) == 2000
    assert entry.summary == "lua_eval: x = 1"
  end

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end
end
