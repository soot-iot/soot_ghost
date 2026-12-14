defmodule SootGhost.Lua.GhostApi do
  @moduledoc """
  The `ghost` table: the agent's handle on itself.

      ghost.note(text)              -- keep a fact for later wakes
      ghost.notes()                 -- the notes kept so far
      ghost.forget(n)               -- drop note number n
      ghost.wake_in(seconds, why)   -- be woken again later

  The conversation does not survive a wake; `ghost.note` is the only way the
  agent remembers anything (see `SootGhost.Memory`). `ghost.wake_in` lets it
  come back to something ("check the temperature again in a minute") without
  the device having to produce an event.
  """

  @behaviour Epix.Lua.Api

  alias SootGhost.Lua.Value

  @impl true
  def install(%Lua{} = lua, %{brain: brain}) do
    lua
    |> Lua.set!(["ghost", "note"], fn
      [text], lua when is_binary(text) ->
        SootGhost.Brain.note(brain, text)
        {[true], lua}

      _args, _lua ->
        raise Lua.RuntimeException, "ghost.note expects (text)"
    end)
    |> Lua.set!(["ghost", "notes"], fn _args, lua ->
      {encoded, lua} = Value.to_lua(lua, Enum.map(SootGhost.Brain.notes(brain), & &1.text))
      {[encoded], lua}
    end)
    |> Lua.set!(["ghost", "forget"], fn
      [index], lua when is_number(index) ->
        SootGhost.Brain.forget(brain, trunc(index))
        {[true], lua}

      _args, _lua ->
        raise Lua.RuntimeException, "ghost.forget expects (note number)"
    end)
    |> Lua.set!(["ghost", "wake_in"], fn
      [seconds | rest], lua when is_number(seconds) ->
        why =
          if match?([text | _] when is_binary(text), rest),
            do: hd(rest),
            else: "you asked to be woken"

        case SootGhost.Brain.wake_in(brain, trunc(seconds), why) do
          :ok -> {[true], lua}
          {:error, reason} -> raise Lua.RuntimeException, "ghost.wake_in: #{reason}"
        end

      _args, _lua ->
        raise Lua.RuntimeException, "ghost.wake_in expects (seconds, reason)"
    end)
  end

  @impl true
  def docs(_ctx) do
    """
    - `ghost.note(text)` — remember one short fact. Your notes are shown to you at every wake; nothing else is remembered.
    - `ghost.notes()` — the notes you have.
    - `ghost.forget(n)` — drop note number n.
    - `ghost.wake_in(seconds, reason)` — wake yourself again after a delay, with the reason as the event.
    """
  end
end
