defmodule SootGhost.Lua.SootApi do
  @moduledoc """
  The `soot` table: the device, from inside the agent's Lua.

      soot.describe()                  -- what is on offer right now
      soot.actions()                   -- names of the backend's actions
      soot.call(name, payload)         -- call a backend action
      soot.report(stream, row)         -- a row on an immediate telemetry stream
      soot.measure(stream, values)     -- measurements for a stream's metrics
      soot.publish(topic, payload)     -- publish on a plain topic
      soot.shadow()                    -- the reported shadow state
      soot.shadow_report(key, value)   -- set one reported shadow attribute
      soot.health()                    -- the device's health status

  Each function is one `SootGhost.Device` operation. A failure is raised as a
  Lua error whose message is the reason, so the model reads
  `ERROR: ... unknown_action` as the tool result and can react.

  ## Guard rails

  The agent is an experiment with its hands on a real device, so every
  operation that changes something (`call`, `report`, `measure`, `publish`,
  `shadow_report`) passes two checks first:

    * `:policy` — `(op, name, payload) -> :ok | {:block, reason}`. The default
      allows everything. `op` is `:call | :report | :measure | :publish |
      :shadow_report`.
    * a budget of `:max_effects` such operations per wake (default 8), so a
      model stuck in a loop stops at eight calls, not eight hundred.

  And each one, allowed, blocked or failed, is handed to `:on_effect`, which is
  how it reaches the backend's activity log even when it happened deep inside a
  Lua script the model wrote.

  The functions run in the sandbox process, whose callers wait five seconds;
  `:action_timeout` (default 4000 ms) caps how long an action's reply is
  waited for so a slow backend is a readable timeout, not a crashed tool.
  """

  @behaviour Epix.Lua.Api

  alias SootGhost.Device
  alias SootGhost.Lua.Value

  @type ctx :: %{
          required(:device) => Device.t(),
          optional(:policy) => (atom(), String.t(), term() -> :ok | {:block, String.t()}),
          optional(:budget) => :counters.counters_ref(),
          optional(:max_effects) => pos_integer(),
          optional(:action_timeout) => pos_integer(),
          optional(:on_effect) => (map() -> any())
        }

  @impl true
  def install(%Lua{} = lua, %{device: _} = ctx) do
    lua
    |> set("describe", fn [], lua -> ok(lua, describe(ctx)) end)
    |> set("actions", fn [], lua -> ok(lua, Enum.map(describe(ctx).actions, & &1.name)) end)
    |> set("call", fn args, lua -> call(ctx, lua, args) end)
    |> set("report", fn args, lua -> named(ctx, lua, :report, args, &is_map/1, "a table") end)
    |> set("measure", fn args, lua -> named(ctx, lua, :measure, args, &is_map/1, "a table") end)
    |> set("publish", fn args, lua -> named(ctx, lua, :publish, args, &always/1, "a value") end)
    |> set("shadow", fn [], lua -> read(ctx, lua, :shadow) end)
    |> set("shadow_report", fn args, lua -> shadow_report(ctx, lua, args) end)
    |> set("health", fn [], lua -> read(ctx, lua, :health) end)
  end

  @impl true
  def docs(_ctx) do
    """
    - `soot.describe()` — what this device offers right now: `actions`, `streams`, `topics`, `shadow`, `commands`.
    - `soot.actions()` — the names of the backend actions you can call.
    - `soot.call(name, payload)` — call a backend action. `payload` is a table (default empty). Returns the action's result, or true when it has none.
    - `soot.report(stream, row)` — send one row (a table of field = value) on an immediate telemetry stream.
    - `soot.measure(stream, values)` — record numeric measurements (field = number) for a stream's metrics.
    - `soot.publish(topic, payload)` — publish a payload on one of the device's outbound topics.
    - `soot.shadow()` — the device's reported shadow state, as a table.
    - `soot.shadow_report(key, value)` — set one reported shadow attribute.
    - `soot.health()` — the device's health: `level` and current `findings`.

    A call that fails raises an error naming the reason. You may make a limited
    number of changing calls per wake.
    """
  end

  defp set(lua, name, fun) do
    Lua.set!(lua, ["soot", name], fn
      args, lua ->
        try do
          fun.(args, lua)
        rescue
          FunctionClauseError ->
            reraise Lua.RuntimeException, "soot.#{name}: wrong arguments", __STACKTRACE__
        end
    end)
  end

  defp always(_value), do: true

  defp describe(%{device: device}), do: Device.call(device, :describe, [])

  # soot.call(name [, payload])
  defp call(ctx, lua, [name]) when is_binary(name), do: call(ctx, lua, [name, nil])

  defp call(ctx, lua, [name, payload]) when is_binary(name) do
    payload = if is_nil(payload), do: %{}, else: Value.from_lua(lua, payload)
    timeout = Map.get(ctx, :action_timeout, 4_000)

    effect(ctx, lua, :call, name, payload, fn ->
      Device.call(ctx.device, :call_action, [name, payload, [timeout: timeout]])
    end)
  end

  # soot.report / soot.measure / soot.publish (name, payload)
  defp named(ctx, lua, op, [name, payload], valid?, expected) when is_binary(name) do
    payload = Value.from_lua(lua, payload)

    if valid?.(payload) do
      effect(ctx, lua, op, name, payload, fn -> Device.call(ctx.device, op, [name, payload]) end)
    else
      raise Lua.RuntimeException, "soot.#{op}: the second argument must be #{expected}"
    end
  end

  defp shadow_report(ctx, lua, [key, value]) when is_binary(key) do
    value = Value.from_lua(lua, value)

    effect(ctx, lua, :shadow_report, key, value, fn ->
      Device.call(ctx.device, :shadow_report, [key, value])
    end)
  end

  defp read(ctx, lua, op) do
    case Device.call(ctx.device, op, []) do
      {:ok, value} -> ok(lua, value)
      {:error, reason} -> raise Lua.RuntimeException, "soot.#{op}: #{Value.reason(reason)}"
    end
  end

  # One changing operation: policy, budget, the call itself, and the record.
  defp effect(ctx, lua, op, name, payload, fun) do
    outcome =
      with :ok <- allowed(ctx, op, name, payload),
           :ok <- within_budget(ctx) do
        fun.()
      end

    record(ctx, op, name, payload, outcome)

    case outcome do
      :ok ->
        {[true], lua}

      {:ok, nil} ->
        {[true], lua}

      {:ok, value} ->
        ok(lua, value)

      {:block, reason} ->
        raise Lua.RuntimeException, "soot.#{op} #{name}: not allowed: #{reason}"

      {:error, reason} ->
        raise Lua.RuntimeException, "soot.#{op} #{name}: #{Value.reason(reason)}"
    end
  end

  defp allowed(%{policy: policy}, op, name, payload) when is_function(policy, 3) do
    case policy.(op, name, payload) do
      :ok -> :ok
      {:block, reason} -> {:block, to_string(reason)}
      # A policy that answers anything else is broken: fail closed.
      other -> {:block, "policy returned #{inspect(other)}"}
    end
  end

  defp allowed(_ctx, _op, _name, _payload), do: :ok

  defp within_budget(%{budget: budget} = ctx) when not is_nil(budget) do
    max = Map.get(ctx, :max_effects, 8)
    :counters.add(budget, 1, 1)

    if :counters.get(budget, 1) > max,
      do: {:block, "the limit of #{max} changing calls per wake is used up"},
      else: :ok
  end

  defp within_budget(_ctx), do: :ok

  defp record(%{on_effect: on_effect}, op, name, payload, outcome)
       when is_function(on_effect, 1) do
    {ok?, result} =
      case outcome do
        :ok -> {true, nil}
        {:ok, value} -> {true, Value.plain(value)}
        {:block, reason} -> {false, "blocked: " <> reason}
        {:error, reason} -> {false, Value.reason(reason)}
      end

    on_effect.(%{op: op, name: name, payload: payload, ok: ok?, result: result})
  end

  defp record(_ctx, _op, _name, _payload, _outcome), do: :ok

  defp ok(lua, value) do
    {encoded, lua} = Value.to_lua(lua, value)
    {[encoded], lua}
  end
end
