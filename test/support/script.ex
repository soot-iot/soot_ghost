defmodule SootGhost.Test.Script do
  @moduledoc false
  # A scripted model: an Epix `model_fun` that plays back turns, and records
  # the prompts it was given.

  alias Epix.Loop.Turn
  alias ReqLLM.Message.ContentPart

  def start(turns) do
    {:ok, agent} = Agent.start_link(fn -> %{turns: turns, seen: []} end)
    agent
  end

  @doc "The contexts the model was called with, oldest first."
  def seen(agent), do: Agent.get(agent, &Enum.reverse(&1.seen))

  @doc "The text of the last user message of the nth model call (1-based)."
  def prompt(agent, n) do
    context = Enum.at(seen(agent), n - 1)

    context.messages
    |> Enum.filter(&(&1.role == :user))
    |> List.last()
    |> SootGhost.Hailo.ChatML.text()
  end

  def model_fun(agent) do
    fn context, _config, _ctx -> Agent.get_and_update(agent, &next(&1, context)) end
  end

  defp next(state, context) do
    state = %{state | seen: [context | state.seen]}

    case state.turns do
      [turn | rest] -> {{:ok, build(turn)}, %{state | turns: rest}}
      [] -> {{:ok, build("Nothing to do.")}, state}
    end
  end

  defp build(text) when is_binary(text) do
    %Turn{
      message: %ReqLLM.Message{role: :assistant, content: [ContentPart.text(text)], metadata: %{}},
      text: text,
      finish_reason: :stop,
      usage: %{total_tokens: 10}
    }
  end

  defp build({name, arguments}) do
    call = ReqLLM.ToolCall.new(nil, name, Jason.encode!(arguments))

    %Turn{
      message: %ReqLLM.Message{role: :assistant, content: [], tool_calls: [call], metadata: %{}},
      tool_calls: [call],
      finish_reason: :tool_calls,
      usage: %{total_tokens: 20}
    }
  end
end
