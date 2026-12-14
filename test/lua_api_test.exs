defmodule SootGhost.LuaApiTest do
  use ExUnit.Case, async: true

  alias Epix.Lua.Sandbox
  alias SootGhost.Lua.SootApi
  alias SootGhost.Test.FakeDevice
  alias SootGhost.Tools

  defp sandbox(device, extra \\ %{}) do
    test = self()

    ctx =
      Map.merge(
        %{device: device, budget: :counters.new(1, []), on_effect: &send(test, {:effect, &1})},
        extra
      )

    {:ok, sandbox} = Sandbox.start_link(apis: [{SootApi, ctx}])
    sandbox
  end

  describe "the soot table" do
    test "calls an action with a Lua table as payload and returns its result" do
      device = FakeDevice.start()
      sandbox = sandbox(device)

      assert {:ok, json} =
               Sandbox.eval(
                 sandbox,
                 ~s|return soot.call("claim_config", {slot = 1, tags = {"a", "b"}})|
               )

      assert Jason.decode!(json) == %{"echo" => %{"slot" => 1, "tags" => ["a", "b"]}}

      assert [["claim_config", %{"slot" => 1, "tags" => ["a", "b"]}, [timeout: 4000]]] =
               FakeDevice.calls(device, :call_action)

      assert_received {:effect,
                       %{op: :call, name: "claim_config", ok: true, payload: %{"slot" => 1}}}
    end

    test "an action without a result returns true; a payload is optional" do
      device = FakeDevice.start()
      FakeDevice.stub_action(device, "report_fault", :ok)
      assert {:ok, "true"} = Sandbox.eval(sandbox(device), ~s|return soot.call("report_fault")|)
      assert [["report_fault", %{}, _]] = FakeDevice.calls(device, :call_action)
    end

    test "a failure is a Lua error the model can read, and is recorded" do
      device = FakeDevice.start()

      FakeDevice.stub_action(
        device,
        "claim_config",
        {:error, {:action_failed, %{"class" => "invalid"}}}
      )

      sandbox = sandbox(device)

      assert {:error, message} = Sandbox.eval(sandbox, ~s|return soot.call("claim_config", {})|)
      assert message =~ "soot.call claim_config"
      assert message =~ "action_failed"
      assert {:error, unknown} = Sandbox.eval(sandbox, ~s|return soot.call("nope")|)
      assert unknown =~ "unknown_action"
      assert_received {:effect, %{name: "claim_config", ok: false}}
    end

    test "reads and the other operations reach the device" do
      device = FakeDevice.start()
      sandbox = sandbox(device)

      assert {:ok, ~s({"mode":"auto"})} = Sandbox.eval(sandbox, "return soot.shadow()")
      assert {:ok, health} = Sandbox.eval(sandbox, "return soot.health().level")
      assert health == ~s("ok")
      assert {:ok, actions} = Sandbox.eval(sandbox, "return soot.actions()")
      assert Jason.decode!(actions) == ["claim_config", "report_fault"]
      assert {:ok, ~s("TEST-0001")} = Sandbox.eval(sandbox, "return soot.describe().name")

      assert {:ok, _} =
               Sandbox.eval(sandbox, ~s|return soot.report("door", {open = true, ms = 5200})|)

      assert {:ok, "true"} =
               Sandbox.eval(
                 sandbox,
                 ~s|return soot.measure("environment", {temperature_c = 21.5})|
               )

      assert {:ok, "true"} =
               Sandbox.eval(sandbox, ~s|return soot.publish("events", {door = "open"})|)

      assert {:ok, _} = Sandbox.eval(sandbox, ~s|return soot.shadow_report("mode", "eco")|)

      assert [["door", %{"open" => true, "ms" => 5200}]] = FakeDevice.calls(device, :report)
      assert [["environment", %{"temperature_c" => 21.5}]] = FakeDevice.calls(device, :measure)
      assert [["events", %{"door" => "open"}]] = FakeDevice.calls(device, :publish)
      assert [["mode", "eco"]] = FakeDevice.calls(device, :shadow_report)
    end

    test "wrong arguments are a readable error" do
      sandbox = sandbox(FakeDevice.start())
      assert {:error, message} = Sandbox.eval(sandbox, "return soot.call(42)")
      assert message =~ "soot.call: wrong arguments"
      assert {:error, row} = Sandbox.eval(sandbox, ~s|return soot.report("door", 5)|)
      assert row =~ "must be a table"
    end
  end

  describe "guard rails" do
    test "the policy can block an operation; the device is not touched" do
      device = FakeDevice.start()

      policy = fn
        :call, "claim_config", _payload -> {:block, "config is frozen"}
        _op, _name, _payload -> :ok
      end

      sandbox = sandbox(device, %{policy: policy})

      assert {:error, message} = Sandbox.eval(sandbox, ~s|return soot.call("claim_config")|)
      assert message =~ "not allowed: config is frozen"
      assert FakeDevice.calls(device, :call_action) == []
      assert_received {:effect, %{ok: false, result: "blocked: config is frozen"}}
      assert {:ok, _} = Sandbox.eval(sandbox, ~s|return soot.publish("events", {})|)
    end

    test "a policy that answers nonsense blocks" do
      sandbox = sandbox(FakeDevice.start(), %{policy: fn _, _, _ -> true end})
      assert {:error, message} = Sandbox.eval(sandbox, ~s|return soot.call("claim_config")|)
      assert message =~ "not allowed"
    end

    test "changing calls are limited per wake; reads are not" do
      device = FakeDevice.start()
      sandbox = sandbox(device, %{max_effects: 2})

      code = ~s|for i = 1, 5 do soot.publish("events", {n = i}) end return "done"|
      assert {:error, message} = Sandbox.eval(sandbox, code)
      assert message =~ "limit of 2 changing calls"
      assert length(FakeDevice.calls(device, :publish)) == 2
      assert {:ok, _} = Sandbox.eval(sandbox, "return soot.shadow()")
    end
  end

  describe "ready-made tools" do
    test "one per action, plus what the device has something for" do
      device = FakeDevice.start()

      names =
        device
        |> SootGhost.Device.call(:describe, [])
        |> Tools.definitions(["ghost_activity"])
        |> Enum.map(& &1.name)

      assert names ==
               ~w(action_claim_config action_report_fault report measure publish shadow_get shadow_report health describe note wake_in)
    end

    test "the ghost's own stream is not offered, and empty categories are left out" do
      {_, agent} = device = FakeDevice.start(%{actions: [], topics: [], shadow: nil})
      _ = agent

      definitions =
        device |> SootGhost.Device.call(:describe, []) |> Tools.definitions(["ghost_activity"])

      assert Enum.map(definitions, & &1.name) == ~w(report measure health describe note wake_in)
      refute Enum.find(definitions, &(&1.name == "report")).description =~ "ghost_activity"
    end

    test "they compile, run by name, and reach the device" do
      device = FakeDevice.start(%{actions: [%{name: ~s(odd "name"-1)}, %{name: "claim_config"}]})
      sandbox = sandbox(device)
      definitions = device |> SootGhost.Device.call(:describe, []) |> Tools.definitions()

      assert Tools.sync(sandbox, definitions) == []

      assert {:ok, json} =
               Sandbox.run_tool(sandbox, "action_claim_config", %{"payload" => %{"slot" => 2}})

      assert Jason.decode!(json) == %{"echo" => %{"slot" => 2}}

      # A name that is not an identifier still gets a tool, and no payload is an empty one.
      assert {:ok, _} = Sandbox.run_tool(sandbox, "action_odd__name__1", %{})
      assert [_, [~s(odd "name"-1), %{}, _]] = FakeDevice.calls(device, :call_action)

      assert {:ok, _} =
               Sandbox.run_tool(sandbox, "report", %{
                 "stream" => "door",
                 "row" => %{"open" => false}
               })

      assert [["door", %{"open" => false}]] = FakeDevice.calls(device, :report)
    end
  end
end
