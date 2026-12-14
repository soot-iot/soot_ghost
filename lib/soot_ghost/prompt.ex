defmodule SootGhost.Prompt do
  @moduledoc """
  The two texts the model reads: the standing system prompt and the prompt for
  one wake.

  Both are written for a model with a 2048-token window. With the `:embedded`
  profile the system prompt, the two tool schemas and a wake with six events,
  eight notes and a dozen ready-made tools come to roughly 900 tokens, which
  leaves the model about half its window to act in. Every list is capped
  (`wake/2` options) so a noisy device cannot push the instructions out.

  The wake prompt carries everything that changes: the events, the agent's
  notes and recent answers, and the ready-made tools (they follow the contract
  bundle, so they are not in the system prompt).
  """

  alias SootGhost.Inbox.Event
  alias SootGhost.{Memory, Tools}

  @doc """
  The system prompt. `opts`: `:profile` (`:embedded` or `:full`), `:name` (what
  the device is called), `:persona` (extra standing instructions, appended).
  """
  @spec system(keyword()) :: String.t()
  def system(opts \\ []) do
    name = opts[:name] || "this device"

    base = """
    You are the ghost in #{name}: an autonomous agent living inside an IoT device. \
    Nobody is chatting with you. The device wakes you when something happens and \
    shows you the events.

    At each wake: read the events, decide whether anything needs doing, do it with \
    your tools, then answer with ONE short sentence saying what you did, or why \
    nothing was needed. Most events need no action.

    Rules:
    - Act only on the events shown. Do not invent events, readings or tool results.
    - Use a tool only when it helps. One or two calls is normal.
    - You forget everything between wakes except your notes. Save a fact you will \
    need later with the `note` tool.
    - If a tool returns an ERROR, read it; retry once differently or stop and say so.
    """

    [String.trim_trailing(base), tools_section(opts[:profile] || :embedded), opts[:persona]]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n\n")
  end

  defp tools_section(:embedded) do
    """
    Tools:
    - lua_run_tool: run a ready-made tool, e.g. {"name": "note", "arguments": {"text": "door sensor is flaky"}}. \
    The ready-made tools are listed at each wake.
    - lua_eval: run Lua you write, for arithmetic or several steps at once; end with `return <value>`. \
    Inside Lua the same operations are `soot.call(name, payload)`, `soot.report(stream, row)`, \
    `soot.publish(topic, payload)`, `soot.shadow()`, `soot.shadow_report(key, value)`, \
    `soot.health()`, `soot.describe()`, `ghost.note(text)`, `ghost.wake_in(seconds, reason)`.\
    """
  end

  defp tools_section(:full) do
    """
    You work by writing sandboxed Lua. The standard `string`, `table` and `math` \
    libraries are available; `os`, `io` and `package` are not.

    Function tools: `lua_eval(code)` runs a snippet (end with `return <value>`); \
    `lua_run_tool(name, arguments)` runs a ready-made or self-defined tool; \
    `lua_define_tool(name, description, params, code)` saves a reusable one; \
    `lua_list_tools()` lists them. The ready-made tools for this device are listed at \
    each wake.

    Inside Lua:

    #{SootGhost.Lua.SootApi.docs(nil) |> String.trim_trailing()}
    #{SootGhost.Lua.GhostApi.docs(nil) |> String.trim_trailing()}
    - `time.now()` — current Unix time in seconds.\
    """
  end

  @doc """
  The prompt for one wake.

  `wake` is `%{number:, at:, events:, dropped:, memory:, tools:}`; `tools` is a
  list of `SootGhost.Tools` definitions, or `nil` to leave the list out (it is
  unchanged and the conversation still has it).

  Options (the caps): `:event_chars` (default 240) per event, `:tools_max`
  (default 16) ready-made tools listed.
  """
  @spec wake(map(), keyword()) :: String.t()
  def wake(
        %{number: number, at: at, events: events, memory: %Memory{} = memory} = wake,
        opts \\ []
      ) do
    event_chars = Keyword.get(opts, :event_chars, 240)

    [
      "Wake ##{number} at #{stamp(at)}.",
      events_section(events, Map.get(wake, :dropped, 0), event_chars),
      notes_section(memory.notes),
      outcomes_section(memory.outcomes),
      tools_list(Map.get(wake, :tools), Keyword.get(opts, :tools_max, 16)),
      "Decide what to do now."
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  defp events_section(events, dropped, chars) do
    lines =
      events
      |> Enum.with_index(1)
      |> Enum.map(fn {event, index} -> "#{index}. #{event_line(event, chars)}" end)

    lost =
      if dropped > 0,
        do: [
          "(#{dropped} older event#{if dropped > 1, do: "s were", else: " was"} dropped unseen)"
        ],
        else: []

    Enum.join(["Events, oldest first:" | lines] ++ lost, "\n")
  end

  @doc "One event as a prompt line: `[12:04:55] kind: text {data} (x3)`."
  @spec event_line(Event.t(), pos_integer()) :: String.t()
  def event_line(%Event{} = event, chars \\ 240) do
    data = if is_nil(event.data), do: "", else: " " <> json(event.data)
    count = if event.count > 1, do: " (x#{event.count})", else: ""
    "[#{clock(event.at)}] #{event.kind}: " <> Memory.clip(event.text <> data, chars) <> count
  end

  defp notes_section([]), do: "Your notes: none."

  defp notes_section(notes) do
    lines = notes |> Enum.with_index(1) |> Enum.map(fn {n, i} -> "#{i}. #{n.text}" end)
    Enum.join(["Your notes:" | lines], "\n")
  end

  defp outcomes_section([]), do: nil

  defp outcomes_section(outcomes) do
    lines = Enum.map(outcomes, fn o -> "- ##{o.wake}: #{o.text}" end)
    Enum.join(["What you said at recent wakes:" | lines], "\n")
  end

  defp tools_list(nil, _max), do: nil
  defp tools_list([], _max), do: nil

  defp tools_list(tools, max) do
    {shown, rest} = Enum.split(tools, max)
    more = if rest == [], do: "", else: "\n(and #{length(rest)} more; run `describe`)"
    "Ready-made tools (run with lua_run_tool):\n" <> Tools.render(shown) <> more
  end

  defp json(data) do
    case Jason.encode(SootGhost.Lua.Value.plain(data)) do
      {:ok, json} -> json
      _ -> inspect(data)
    end
  end

  defp stamp(%DateTime{} = at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp clock(%DateTime{} = at),
    do: at |> DateTime.to_time() |> Time.truncate(:second) |> Time.to_string()
end
