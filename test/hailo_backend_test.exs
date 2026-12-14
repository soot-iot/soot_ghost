defmodule SootGhost.HailoBackendTest do
  use ExUnit.Case, async: true

  alias SootGhost.Test.{Collector, FakeDevice, FakeEngine}

  # The whole on-device path on the host: SootGhost with the :hailo provider,
  # the real backend, prompt rendering, fitting and parsing, against a
  # scripted engine in place of HailoRT.
  defp start_ghost(completions, opts \\ []) do
    hef = FakeEngine.start(completions, Keyword.take(opts, [:capacity]))
    device = FakeDevice.start()
    name = :"hailo_ghost_#{:erlang.unique_integer([:positive])}"
    server = :"#{name}_llm"

    start_supervised!(
      {SootGhost,
       [
         name: name,
         device: device,
         provider:
           {:hailo,
            [hef: hef, engine: FakeEngine, server: server] ++ Keyword.get(opts, :provider, [])},
         reporters: [{Collector, self()}],
         boot_event: false,
         settle_ms: 20,
         min_interval_ms: 10
       ] ++ Keyword.drop(opts, [:capacity, :provider])}
    )

    %{ghost: name, device: device, hef: hef, server: server}
  end

  test "a wake runs on the resident model: tool call, tool result, answer" do
    %{ghost: ghost, device: device, hef: hef} =
      start_ghost([
        # As the 1.7B writes it: no opening tag, and the ready-made tool by its own name.
        ~s({"name": "action_claim_config", "arguments": {"payload": {"slot": 7}}}\n</tool_call><|im_end|>),
        "<think>\ndone\n</think>\n\nClaimed slot 7.<|im_end|>"
      ])

    SootGhost.notify(:command, "Claim config slot 7.", ghost: ghost)
    assert :ok = SootGhost.settle(ghost)

    assert [["claim_config", %{"slot" => 7}, _]] = FakeDevice.calls(device, :call_action)

    [first, second] = FakeEngine.prompts(hef)
    assert first =~ "<|im_start|>system\nYou are the ghost in TEST-0001"
    assert first =~ ~s("name":"lua_run_tool")
    assert first =~ "command: Claim config slot 7."
    assert String.ends_with?(first, "<|im_start|>assistant\n")
    # The second call carries the call and its result back, in Qwen's convention.
    assert second =~
             ~s(<tool_call>\n{"arguments":{"arguments":{"payload":{"slot":7}},"name":"action_claim_config"},"name":"lua_run_tool"}\n</tool_call>)

    assert second =~ ~s(<tool_response>\n{"echo":{"slot":7}}\n</tool_response>)

    entries = Collector.drain()
    assert Enum.map(entries, & &1.kind) == ~w(wake effect lua thought done)
    assert List.last(entries).summary == "Claimed slot 7."
    # Tokens are the fake tokenizer's count of prompt plus completion.
    assert List.last(entries).tokens > 100
    assert FakeEngine.loads(hef) == 1
  end

  test "the embedded prompt leaves the model most of its window" do
    %{ghost: ghost, hef: hef} = start_ghost(["All quiet."])

    for n <- 1..6,
        do:
          SootGhost.notify(:sensor, "Reading #{n} arrived from the greenhouse probe.",
            ghost: ghost
          )

    SootGhost.note("the north vent sticks when it is cold", ghost)
    assert :ok = SootGhost.settle(ghost)

    [prompt] = FakeEngine.prompts(hef)
    # Characters over four is the usual rough token count for English and JSON.
    assert div(String.length(prompt), 4) < 1000
  end

  test "an empty generation is resampled" do
    %{ghost: ghost, hef: hef} = start_ghost(["<|im_end|>", "", "The door is fine."])

    SootGhost.notify(:door, "The door opened.", ghost: ghost)
    assert :ok = SootGhost.settle(ghost)

    assert length(FakeEngine.prompts(hef)) == 3
    assert %{summary: "The door is fine."} = List.last(Collector.drain())
  end

  test "a prompt that does not fit is cut down to the window before generating" do
    # 300 tokens of window, 64 kept for the answer: the system prompt and tool
    # schemas alone are more, so the backend has to cut.
    %{ghost: ghost, hef: hef} =
      start_ghost(["Too much to read, nothing done."],
        capacity: 300,
        provider: [max_tokens: 64],
        event_chars: 4000
      )

    SootGhost.notify(:log, String.duplicate("the pump cycled again ", 80),
      ghost: ghost,
      event_chars: 4000
    )

    assert :ok = SootGhost.settle(ghost)

    [prompt] = FakeEngine.prompts(hef)
    assert length(String.split(prompt)) <= 300 - 64
    assert prompt =~ "[...cut to fit...]"
    assert String.ends_with?(prompt, "<|im_start|>assistant\n")

    entries = Collector.drain()
    assert %{summary: "overflow: " <> _} = Enum.find(entries, &(&1.kind == "compaction"))
    assert %{ok: true} = List.last(entries)
  end

  test "an answer longer than max_tokens is cut off" do
    long = Enum.map_join(1..50, " ", &"word#{&1}")
    %{ghost: ghost} = start_ghost([long], provider: [max_tokens: 5])

    SootGhost.notify(:door, "The door opened.", ghost: ghost)
    assert :ok = SootGhost.settle(ghost)
    assert %{summary: "word1 word2 word3 word4 word5"} = List.last(Collector.drain())
  end

  test "a HEF that does not load fails the wake with the reason" do
    name = :"hailo_ghost_#{:erlang.unique_integer([:positive])}"

    start_supervised!(
      {SootGhost,
       name: name,
       provider: {:hailo, hef: "/nowhere/model.hef", engine: FakeEngine, server: :"#{name}_llm"},
       reporters: [{Collector, self()}],
       boot_event: false,
       settle_ms: 10}
    )

    SootGhost.notify(:door, "The door opened.", ghost: name)
    assert :ok = SootGhost.settle(name)
    assert %{kind: "done", ok: false, summary: summary} = List.last(Collector.drain())
    assert summary =~ "load_failed"
  end

  test "the catalog resolves a model id to its HEF and URL" do
    model =
      SootGhost.Hailo.Model.resolve(
        model: "qwen3-4b",
        model_dir: "/data/models",
        params: :catalog
      )

    assert model.hef == "/data/models/Qwen3-4B-Instruct-2507.hef"
    assert model.params == %{temperature: 0.7, top_p: 0.8, top_k: 20}

    assert SootGhost.Hailo.Models.url("qwen3-4b") ==
             "https://dev-public.hailo.ai/v5.5.0/blob/Qwen3-4B-Instruct-2507.hef"

    assert SootGhost.Hailo.Models.url("qwen3-1.7b", version: "v5.5.0") =~
             "/v5.5.0/blob/Qwen3-1.7B-Instruct.hef"

    assert_raise ArgumentError, fn -> SootGhost.Hailo.Model.resolve(model: "gpt-9") end
  end
end
