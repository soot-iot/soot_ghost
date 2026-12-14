defmodule SootGhost.SootE2ETest do
  @moduledoc """
  The ghost in a real Soot device, against the in-process backend that
  `soot_device_protocol` ships for tests: the device enrolls, fetches a signed
  contract bundle and speaks MQTT over an in-memory transport. Only the model
  is scripted.
  """

  use ExUnit.Case, async: false

  alias SootDevice.Runtime
  alias SootDeviceProtocol.{MQTT, Shadow, Storage}
  alias SootDeviceProtocol.MQTT.Transport.Test, as: TestTransport
  alias SootDeviceProtocol.Test.{Backend, Ingest, PKI, PlugHTTP}
  alias SootGhost.Test.{GhostDevice, Script}

  @activity %{
    "fields" => [
      %{"name" => "ts", "type" => "timestamp_us", "required" => true},
      %{"name" => "ingest_ts", "type" => "timestamp_us", "server_set" => true},
      %{
        "name" => "device_id",
        "type" => "string",
        "dictionary" => true,
        "server_set" => true,
        "required" => true
      },
      %{
        "name" => "tenant_id",
        "type" => "string",
        "dictionary" => true,
        "server_set" => true,
        "required" => true
      },
      %{"name" => "sequence", "type" => "uint64", "monotonic" => true},
      %{"name" => "kind", "type" => "string", "dictionary" => true, "required" => true},
      %{"name" => "wake", "type" => "uint32"},
      %{"name" => "step", "type" => "uint16"},
      %{"name" => "summary", "type" => "string"},
      %{"name" => "detail", "type" => "string"},
      %{"name" => "ok", "type" => "bool"},
      %{"name" => "tokens", "type" => "uint32"},
      %{"name" => "duration_ms", "type" => "uint32"},
      %{"name" => "model", "type" => "string", "dictionary" => true}
    ]
  }

  @door %{
    "fields" => [
      %{"name" => "ts", "type" => "timestamp_us", "required" => true},
      %{"name" => "sequence", "type" => "uint64", "monotonic" => true},
      %{"name" => "open", "type" => "bool"}
    ]
  }

  setup do
    dir = Path.join(System.tmp_dir!(), "soot_ghost_e2e_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    ca = PKI.build_ca()
    bootstrap = PKI.issue(ca, "/CN=GHOST-TEST-0001")

    {:ok, backend} =
      Backend.start(
        ca: ca,
        streams: [%{name: "ghost_activity", schema: @activity}, %{name: "door", schema: @door}],
        bundle: [
          broker: [host: "mqtt.backend.test"],
          commands: [%{name: "ask"}],
          actions: [%{name: "claim_config", reply: true}, %{name: "report_fault"}],
          topics: [
            %{
              pattern: "tenants/:tenant_id/devices/:device_id/events",
              as: "events",
              direction: "outbound"
            }
          ],
          shadow: [desired_attributes: ["mode"], reported_attributes: ["mode", "ghost_status"]]
        ]
      )

    start_supervised!(
      {GhostDevice,
       storage: Storage.Memory.open!(),
       enrollment_token: "TOKEN",
       bootstrap_cert: bootstrap.cert_pem,
       bootstrap_key: bootstrap.key_pem,
       trust_pems: [ca.cert_pem],
       http_client: PlugHTTP,
       http_opts: [plug: {Backend, backend: backend}],
       mqtt: [transport: TestTransport, transport_opts: [notify: self()]],
       mobius: [persistence_dir: dir]}
    )

    assert_receive {:test_transport_connected, mqtt}, 5_000
    wait_until(fn -> Shadow.Sync.declaration(Runtime.name(GhostDevice, :shadow)) != nil end)

    wait_until(fn ->
      SootDeviceProtocol.Actions.list(Runtime.name(GhostDevice, :actions)) != []
    end)

    [%{device_id: device_id, tenant_id: tenant_id}] = Backend.devices(backend)

    {:ok,
     mqtt: mqtt,
     ingest: Backend.ingest(backend),
     topics: "tenants/#{tenant_id}/devices/#{device_id}"}
  end

  test "the adapter describes what the contract and the device module offer" do
    description = SootGhost.Device.Soot.describe(GhostDevice)

    assert description.name == "GHOST-TEST-0001"
    assert Enum.map(description.actions, & &1.name) == ["claim_config", "report_fault"]
    assert %{name: "ghost_activity", mode: :immediate} in description.streams
    assert [%{name: "events", direction: :outbound}] = description.topics
    assert description.shadow == %{desired: ["mode"], reported: ["mode", "ghost_status"]}
    assert description.commands == ["ask"]

    names = description |> SootGhost.Tools.definitions(["ghost_activity"]) |> Enum.map(& &1.name)
    assert "action_claim_config" in names and "publish" in names and "shadow_report" in names
  end

  test "a command from the backend wakes the agent; it calls an action, reports a row, and its activity is ingested",
       ctx do
    script =
      Script.start([
        {"lua_run_tool",
         %{"name" => "action_claim_config", "arguments" => %{"payload" => %{"slot" => 2}}}},
        {"lua_eval",
         %{
           "code" => """
           soot.report("door", {open = true})
           soot.publish("events", {claimed = 2})
           soot.shadow_report("mode", "eco")
           return soot.health().level
           """
         }},
        "Claimed config slot 2 as the operator asked."
      ])

    start_supervised!({
      SootGhost,
      # Only the command: with `telemetry: :default` the health findings a
      # freshly booted device raises would wake the agent first.
      device: GhostDevice,
      provider: {:session, model_fun: Script.model_fun(script), model_name: "scripted"},
      reporters: [{SootGhost.Reporter.Soot, device: GhostDevice, shadow_key: :ghost_status}],
      sources: [commands: [:ask]],
      boot_event: false,
      settle_ms: 20
    })

    # The backend sends the command the ghost listens for. (The sources
    # process registers with the device's dispatcher as it starts.)
    Process.sleep(100)

    TestTransport.deliver(
      ctx.mqtt,
      MQTT.Message.new(ctx.topics <> "/cmd/ask", ~s({"text":"claim slot 2"}))
    )

    # The agent's action call arrives at the backend, which answers it.
    action_topic = ctx.topics <> "/actions/claim_config"

    wait_until(fn ->
      Enum.any?(TestTransport.published(ctx.mqtt), &(&1.topic == action_topic))
    end)

    request = Enum.find(TestTransport.published(ctx.mqtt), &(&1.topic == action_topic))
    assert Jason.decode!(request.payload) == %{"slot" => 2}

    TestTransport.deliver(
      ctx.mqtt,
      MQTT.Message.new(request.response_topic, ~s({"ok":true,"result":{"config":"v7"}}),
        correlation_data: request.correlation_data
      )
    )

    assert :ok = SootGhost.settle(SootGhost, 10_000)

    assert Script.prompt(script, 1) =~
             ~s(command: The backend sent the command "ask". {"text":"claim slot 2"})

    # What the agent did reached the backend as rows of its activity stream.
    wait_until(fn -> length(rows(ctx.ingest, "ghost_activity")) >= 9 end)
    activity = rows(ctx.ingest, "ghost_activity")

    assert Enum.map(activity, & &1["kind"]) ==
             ~w(wake effect lua effect effect effect lua thought done)

    assert Enum.map(activity, & &1["sequence"]) == Enum.to_list(1..9)
    assert Enum.all?(activity, &(&1["model"] == "scripted" and is_integer(&1["ts"])))

    [_wake, claim, claim_lua | _] = activity
    assert claim["summary"] == "call claim_config"
    assert Jason.decode!(claim["detail"])["result"] == %{"config" => "v7"}
    assert claim_lua["detail"] =~ ~s(--> {"config":"v7"})
    assert List.last(activity)["summary"] == "Claimed config slot 2 as the operator asked."

    # And the other operations went where Soot sends them.
    assert [%{"open" => true}] = rows(ctx.ingest, "door")

    assert Enum.any?(TestTransport.published(ctx.mqtt), fn message ->
             message.topic == ctx.topics <> "/events" and
               Jason.decode!(message.payload) == %{"claimed" => 2}
           end)

    shadow = Shadow.Sync.current(Runtime.name(GhostDevice, :shadow))
    assert shadow["mode"] == "eco"
    assert shadow["ghost_status"] == "idle"
  end

  defp rows(ingest, stream) do
    ingest
    |> Ingest.accepted()
    |> Enum.filter(&(&1.stream == stream))
    |> Enum.flat_map(&Ingest.rows/1)
    |> Enum.sort_by(& &1["sequence"])
  end

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition not met in time")
      true -> Process.sleep(50) && wait_until(fun, attempts - 1)
    end
  end
end
