defmodule SootGhost.Activity do
  @moduledoc """
  What the agent did, as the rows that go to the backend.

  Everything the harness observes is turned into `%SootGhost.Activity{}`
  entries: the start of a wake and the events that caused it, each thing the
  model said, each piece of Lua it ran and what came back, each change it made
  to the device, each note, each error, and the end of the wake with its cost.
  Token-by-token streaming is not reported; a finished step is.

  | `kind` | when | `summary` | `detail` |
  | --- | --- | --- | --- |
  | `wake` | a wake starts | "3 events" + the first | the events, one per line |
  | `thought` | the model answered with text | the text | — |
  | `lua` | a Lua tool call finished | `tool: first line of code` | code, `-->`, result |
  | `tool` | another tool call finished | the tool name | its result |
  | `effect` | the agent changed something on the device | `call claim_config` | payload and result as JSON |
  | `note` | the agent kept a note | the note | — |
  | `error` | a model call or the run failed | the reason | — |
  | `compaction` | the conversation was summarized to fit | sizes | — |
  | `done` | the wake ended | the final answer | — |

  `tokens` and `duration_ms` are the model cost that led to the entry (on
  `done`, the wake's totals). `ok` is false for a failed Lua run, a blocked or
  failed effect, and an error.

  `fold/2` is the pure translation from harness inputs to entries; it keeps
  the little state needed to attach a model call's cost to what it produced.
  """

  alias SootGhost.{Memory, Prompt}

  @enforce_keys [:kind, :wake, :at]
  defstruct [:kind, :wake, :at, :summary, :detail, step: 0, ok: true, tokens: 0, duration_ms: 0]

  @type t :: %__MODULE__{
          kind: String.t(),
          wake: non_neg_integer(),
          step: non_neg_integer(),
          at: DateTime.t(),
          summary: String.t() | nil,
          detail: String.t() | nil,
          ok: boolean(),
          tokens: non_neg_integer(),
          duration_ms: non_neg_integer()
        }

  @summary_chars 200
  @detail_chars 2_000
  @lua_tools ~w(lua_eval lua_define_tool lua_run_tool)

  defmodule State do
    @moduledoc false
    defstruct wake: 0, step: 0, pending_tokens: 0, pending_ms: 0, total_tokens: 0, total_ms: 0

    @type t :: %__MODULE__{
            wake: non_neg_integer(),
            step: non_neg_integer(),
            pending_tokens: non_neg_integer(),
            pending_ms: non_neg_integer(),
            total_tokens: non_neg_integer(),
            total_ms: non_neg_integer()
          }
  end

  @type input ::
          {:wake_started, pos_integer(), [SootGhost.Inbox.Event.t()], non_neg_integer()}
          | {:event, Epix.Event.t()}
          | {:effect, map()}
          | {:note, String.t()}
          | {:wake_done, Epix.Loop.result(), non_neg_integer()}

  @spec new() :: State.t()
  def new, do: %State{}

  @doc "Folds one harness input into the entries it produces."
  @spec fold(State.t(), input()) :: {[t()], State.t()}
  def fold(%State{}, {:wake_started, wake, events, dropped}) do
    state = %State{wake: wake}
    lines = Enum.map(events, &Prompt.event_line/1)
    lost = if dropped > 0, do: ["(#{dropped} dropped)"], else: []
    count = length(events)

    summary =
      "#{count} event#{if count == 1, do: "", else: "s"}" <>
        if(lines == [], do: "", else: ": " <> hd(lines))

    {[entry(state, "wake", summary, Enum.join(lines ++ lost, "\n"))], state}
  end

  def fold(%State{} = state, {:event, {:request, %{step: step}}}), do: {[], %{state | step: step}}

  def fold(%State{} = state, {:event, {:response, %{ms: ms, tokens: tokens}}}) do
    {[],
     %{
       state
       | pending_tokens: state.pending_tokens + tokens,
         pending_ms: state.pending_ms + ms,
         total_tokens: state.total_tokens + tokens,
         total_ms: state.total_ms + ms
     }}
  end

  def fold(%State{} = state, {:event, {:assistant, %{text: text}}}) when is_binary(text) do
    if String.trim(text) == "", do: {[], state}, else: costed(state, "thought", text, nil, true)
  end

  def fold(
        %State{} = state,
        {:event, {:lua_result, %{tool: tool, code: code, result: result, ok: ok}}}
      ) do
    first = code |> String.split("\n", trim: true) |> List.first() |> Kernel.||("")
    costed(state, "lua", "#{tool}: #{first}", code <> "\n--> " <> result, ok)
  end

  def fold(%State{} = state, {:event, {:tool_result, %{name: name, body: body}}})
      when name not in @lua_tools do
    costed(state, "tool", name, body, not String.starts_with?(body, ["ERROR", "Tool "]))
  end

  def fold(%State{} = state, {:event, {:error, reason}}),
    do: {[%{entry(state, "error", SootGhost.Lua.Value.reason(reason), nil) | ok: false}], state}

  def fold(%State{} = state, {:event, {:cancelled, _}}),
    do: {[%{entry(state, "error", "cancelled", nil) | ok: false}], state}

  def fold(
        %State{} = state,
        {:event, {:compaction, %{reason: reason, before: before, after: after_}}}
      ),
      do: {[entry(state, "compaction", "#{reason}: #{before} -> #{after_} tokens", nil)], state}

  def fold(%State{} = state, {:event, _other}), do: {[], state}

  def fold(%State{} = state, {:effect, %{op: op, name: name, ok: ok} = effect}) do
    detail = Jason.encode!(%{payload: plain(effect[:payload]), result: plain(effect[:result])})
    {[%{entry(state, "effect", "#{op} #{name}", detail) | ok: ok}], state}
  end

  def fold(%State{} = state, {:note, text}), do: {[entry(state, "note", text, nil)], state}

  def fold(%State{} = state, {:wake_done, result, elapsed_ms}) do
    {ok, text} =
      case result do
        {:ok, text} -> {true, text || "(no answer)"}
        {:error, reason} -> {false, "failed: " <> SootGhost.Lua.Value.reason(reason)}
      end

    done = %{
      entry(state, "done", text, nil)
      | ok: ok,
        tokens: state.total_tokens,
        duration_ms: elapsed_ms
    }

    {[done], state}
  end

  # An entry that the pending model cost is attributed to.
  defp costed(state, kind, summary, detail, ok) do
    entry = %{
      entry(state, kind, summary, detail)
      | ok: ok,
        tokens: state.pending_tokens,
        duration_ms: state.pending_ms
    }

    {[entry], %{state | pending_tokens: 0, pending_ms: 0}}
  end

  defp entry(%State{} = state, kind, summary, detail) do
    %__MODULE__{
      kind: kind,
      wake: state.wake,
      step: state.step,
      at: DateTime.utc_now(),
      summary: Memory.clip(summary || "", @summary_chars),
      detail: detail && cut(detail, @detail_chars)
    }
  end

  defp cut(text, max) do
    if String.length(text) > max, do: String.slice(text, 0, max - 1) <> "…", else: text
  end

  defp plain(value), do: SootGhost.Lua.Value.plain(value)

  @doc "The entry as a string-keyed row for a telemetry stream or a JSON payload."
  @spec to_row(t()) :: map()
  def to_row(%__MODULE__{} = a) do
    %{
      "kind" => a.kind,
      "wake" => a.wake,
      "step" => a.step,
      "summary" => a.summary || "",
      "detail" => a.detail,
      "ok" => a.ok,
      "tokens" => a.tokens,
      "duration_ms" => a.duration_ms
    }
  end
end
