defmodule SootGhost.Device.Soot do
  @moduledoc """
  `SootGhost.Device` for a module that `use`s `SootDevice`.

      {SootGhost, device: MyApp.Device, ...}

  Everything the device module and the backend's contract bundle offer is
  reachable: the backend's actions, the device's telemetry streams, the plain
  topics, the shadow and health. Nothing is cached here: each call asks the
  running device, so a new contract bundle (new actions, new topics) is what
  the agent sees on its next wake.

  `soot_device` is not a dependency of `soot_ghost`; this module is used only
  from a firmware that has it. Before the device has started, or when it runs
  without MQTT, the calls return `{:error, :not_running}` and `describe/1`
  lists what it can.

  ## Being told about commands, shadow changes and topic messages

  `listen/4` registers a handler with the running device
  (`SootDeviceProtocol.Commands.Dispatcher.register/3`,
  `SootDeviceProtocol.Shadow.Sync.register_handler/3`,
  `SootDeviceProtocol.Topics.subscribe/3`), replacing one the device module
  declared for the same name. The command dispatcher and the shadow only run
  when the device module has a `commands` / `shadow` block, so declare at
  least one handler there for the ghost to hook into.
  """

  @behaviour SootGhost.Device

  # soot_device and soot_device_protocol are the firmware's dependencies.
  @compile {:no_warn_undefined,
            [
              SootDevice,
              SootDevice.Info,
              SootDevice.Runtime,
              SootDeviceProtocol.Actions,
              SootDeviceProtocol.Topics,
              SootDeviceProtocol.Shadow.Sync,
              SootDeviceProtocol.Commands.Dispatcher
            ]}

  alias SootDeviceProtocol.{Actions, Topics}
  alias SootDeviceProtocol.Commands.Dispatcher
  alias SootDeviceProtocol.Shadow.Sync

  @impl true
  def describe(device) do
    %{
      name: device.__soot_device_opts__()[:serial],
      actions: actions(device),
      streams: streams(device),
      topics: topics(device),
      shadow: shadow_declaration(device),
      commands: safe([], fn -> Dispatcher.list(name(device, :commands)) end)
    }
  end

  @impl true
  def call_action(device, action, payload, opts),
    do: SootDevice.call_action(device, action, payload, opts)

  @impl true
  def report(device, stream, row) do
    with {:ok, stream} <- stream_name(device, stream), do: SootDevice.report(device, stream, row)
  end

  @impl true
  def measure(device, stream, measurements) do
    with {:ok, stream} <- stream_name(device, stream) do
      # Mobius metrics are bound by field atom; only fields the stream declares
      # exist as atoms, the rest could not be recorded anyway.
      measurements =
        for {key, value} <- measurements, atom = existing_atom(key), into: %{}, do: {atom, value}

      SootDevice.measure(device, stream, measurements)
    end
  end

  @impl true
  def publish(device, topic, payload), do: SootDevice.publish(device, topic, payload)

  @impl true
  def shadow(device) do
    safe({:error, :not_running}, fn -> {:ok, Sync.current(name(device, :shadow))} end)
  end

  @impl true
  def shadow_report(device, key, value) do
    safe({:error, :not_running}, fn -> Sync.report(name(device, :shadow), key, value) end)
  end

  @impl true
  def health(device), do: SootDevice.health(device)

  @impl true
  def listen(device, :command, command, fun) do
    safe({:error, :not_running}, fn ->
      Dispatcher.register(name(device, :commands), command, fun)
    end)
  end

  def listen(device, :shadow, key, fun) do
    safe({:error, :not_running}, fn -> Sync.register_handler(name(device, :shadow), key, fun) end)
  end

  def listen(device, :topic, topic, fun), do: SootDevice.subscribe(device, topic, fun)

  # ─── what is on offer ────────────────────────────────────────────────

  # The action caller offers names; whether an action replies is its business
  # (`call_action/4` returns `:ok` or `{:ok, result}` accordingly).
  defp actions(device) do
    safe([], fn -> Actions.list(name(device, :actions)) end) |> Enum.map(&%{name: &1})
  end

  defp streams(device) do
    safe([], fn ->
      for stream <- SootDevice.Info.streams(device) do
        %{name: Atom.to_string(stream.name), mode: stream.report.mode}
      end
    end)
  end

  defp topics(device) do
    safe([], fn ->
      for topic <- Topics.list(name(device, :topics)),
          do: %{name: topic.name, direction: topic.direction}
    end)
  end

  defp shadow_declaration(device) do
    safe(nil, fn ->
      case Sync.declaration(name(device, :shadow)) do
        %{desired_attributes: desired, reported_attributes: reported} ->
          %{desired: desired, reported: reported}

        _ ->
          nil
      end
    end)
  end

  # Streams are declared with atom names; never make atoms from model output.
  defp stream_name(device, stream) do
    wanted = to_string(stream)

    safe([], fn -> SootDevice.Info.streams(device) end)
    |> Enum.find(&(Atom.to_string(&1.name) == wanted))
    |> case do
      nil -> {:error, :unknown_stream}
      stream -> {:ok, stream.name}
    end
  end

  defp existing_atom(key) when is_atom(key), do: key

  defp existing_atom(key) when is_binary(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> nil
  end

  defp name(device, component), do: SootDevice.Runtime.name(device, component)

  defp safe(default, fun) do
    fun.()
  rescue
    _ -> default
  catch
    :exit, _ -> default
  end
end
