defmodule SootGhost.Test.FakeEngine do
  @moduledoc false
  # A scripted `SootGhost.Hailo.Engine`: "loading" a path gives a handle onto
  # an Agent named in the path's place; each generation plays back the next
  # completion, split into word tokens, and records the prompt.
  #
  # Tokens are counted as whitespace-separated words, capacity is 2048.

  @behaviour SootGhost.Hailo.Engine

  def start(completions, opts \\ []) do
    {:ok, agent} =
      Agent.start_link(fn ->
        %{completions: completions, prompts: [], capacity: opts[:capacity] || 2048, loads: 0}
      end)

    path = "/fake/#{:erlang.unique_integer([:positive])}.hef"
    :persistent_term.put({__MODULE__, path}, agent)
    path
  end

  def prompts(path), do: Agent.get(agent(path), &Enum.reverse(&1.prompts))
  def loads(path), do: Agent.get(agent(path), & &1.loads)

  defp agent(path), do: :persistent_term.get({__MODULE__, path})

  @impl true
  def load(path, _opts) do
    case :persistent_term.get({__MODULE__, path}, nil) do
      nil ->
        {:error, :no_such_hef}

      agent ->
        Agent.update(agent, &%{&1 | loads: &1.loads + 1})
        {:ok, agent}
    end
  end

  @impl true
  def unload(_agent), do: :ok

  @impl true
  def stream(agent, prompt, _opts) do
    completion =
      Agent.get_and_update(agent, fn state ->
        state = %{state | prompts: [prompt | state.prompts]}

        case state.completions do
          [next | rest] -> {next, %{state | completions: rest}}
          [] -> {"Nothing to do.", state}
        end
      end)

    # Word-ish tokens that concatenate back to the completion.
    Regex.scan(~r/\s*\S+\s*/, completion) |> List.flatten()
  end

  @impl true
  def count_tokens(_agent, text), do: {:ok, text |> String.split() |> length()}

  @impl true
  def context(agent) do
    capacity = Agent.get(agent, & &1.capacity)
    {:ok, %{used: 0, capacity: capacity, remaining: capacity}}
  end
end
