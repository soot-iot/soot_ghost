defmodule SootGhost.Test.FakeDevice do
  @moduledoc false
  # A `SootGhost.Device` held in an Agent: records every call, answers from a
  # description the test supplies, and can deliver commands to listeners.

  @behaviour SootGhost.Device

  def start(overrides \\ %{}) do
    description =
      Map.merge(
        %{
          name: "TEST-0001",
          actions: [%{name: "claim_config", reply: true}, %{name: "report_fault", reply: false}],
          streams: [
            %{name: "door", mode: :immediate},
            %{name: "environment", mode: :batch},
            %{name: "ghost_activity", mode: :immediate}
          ],
          topics: [
            %{name: "events", direction: :outbound},
            %{name: "notices", direction: :inbound}
          ],
          shadow: %{desired: ["mode"], reported: ["mode", "ghost_status"]},
          commands: ["ask"]
        },
        overrides
      )

    {:ok, agent} =
      Agent.start_link(fn ->
        %{
          description: description,
          calls: [],
          shadow: %{"mode" => "auto"},
          listeners: %{},
          results: %{}
        }
      end)

    {__MODULE__, agent}
  end

  def calls({__MODULE__, agent}), do: Agent.get(agent, &Enum.reverse(&1.calls))
  def calls(device, op), do: for({^op, args} <- calls(device), do: args)

  @doc "Makes `call_action(name, ...)` return `result`."
  def stub_action({__MODULE__, agent}, name, result),
    do: Agent.update(agent, &put_in(&1, [:results, name], result))

  @doc "Delivers something to a registered listener, returning what it returned."
  def deliver({__MODULE__, agent}, kind, name, payload) do
    case Agent.get(agent, & &1.listeners[{kind, name}]) do
      nil -> {:error, :no_listener}
      fun -> fun.(payload, %{name: name})
    end
  end

  defp record(agent, op, args), do: Agent.update(agent, &%{&1 | calls: [{op, args} | &1.calls]})

  @impl true
  def describe(agent), do: Agent.get(agent, & &1.description)

  @impl true
  def call_action(agent, name, payload, opts) do
    record(agent, :call_action, [name, payload, opts])

    Agent.get(agent, fn state ->
      cond do
        Map.has_key?(state.results, name) -> state.results[name]
        Enum.any?(state.description.actions, &(&1.name == name)) -> {:ok, %{"echo" => payload}}
        true -> {:error, :unknown_action}
      end
    end)
  end

  @impl true
  def report(agent, stream, row) do
    record(agent, :report, [stream, row])
    {:ok, 1}
  end

  @impl true
  def measure(agent, stream, measurements) do
    record(agent, :measure, [stream, measurements])
    :ok
  end

  @impl true
  def publish(agent, topic, payload) do
    record(agent, :publish, [topic, payload])
    :ok
  end

  @impl true
  def shadow(agent), do: {:ok, Agent.get(agent, & &1.shadow)}

  @impl true
  def shadow_report(agent, key, value) do
    record(agent, :shadow_report, [key, value])

    {:ok,
     Agent.get_and_update(agent, fn s ->
       shadow = Map.put(s.shadow, key, value)
       {shadow, %{s | shadow: shadow}}
     end)}
  end

  @impl true
  def health(_agent), do: {:ok, %{level: :ok, findings: []}}

  @impl true
  def listen(agent, kind, name, fun) do
    Agent.update(agent, &put_in(&1, [:listeners, {kind, name}], fun))
  end
end
