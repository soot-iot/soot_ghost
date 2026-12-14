defmodule SootGhost.Hailo.ChatMLTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias SootGhost.Hailo.ChatML

  @tools ["lua_run_tool", "lua_eval"]

  describe "parse/2" do
    test "a well-formed call" do
      raw =
        ~s(<tool_call>\n{"name": "lua_eval", "arguments": {"code": "return 1+1"}}\n</tool_call><|im_end|>)

      assert %{text: nil, calls: [{"lua_eval", %{"code" => "return 1+1"}}]} =
               ChatML.parse(raw, @tools)
    end

    test "the opening tag missing (what Qwen3-1.7B does)" do
      raw = ~s({"name": "lua_eval", "arguments": {"code": "return {a = 1}"}}\n</tool_call>)
      assert %{calls: [{"lua_eval", %{"code" => "return {a = 1}"}}]} = ChatML.parse(raw, @tools)
    end

    test "the closing tag missing" do
      raw = ~s(<tool_call>\n{"name": "lua_eval", "arguments": {"code": "return 2"}})
      assert %{text: nil, calls: [{"lua_eval", _}]} = ChatML.parse(raw, @tools)
    end

    test "nothing but JSON, bare or fenced, with parameters or string arguments" do
      assert %{calls: [{"lua_eval", %{"code" => "return 3"}}]} =
               ChatML.parse(~s({"name": "lua_eval", "parameters": {"code": "return 3"}}), @tools)

      fenced =
        "```json\n{\"name\": \"lua_eval\", \"arguments\": \"{\\\"code\\\": \\\"return 4\\\"}\"}\n```"

      assert %{text: nil, calls: [{"lua_eval", %{"code" => "return 4"}}]} =
               ChatML.parse(fenced, @tools)
    end

    test "a ready-made tool called by its own name becomes lua_run_tool" do
      raw = ~s(<tool_call>{"name": "note", "arguments": {"text": "door is flaky"}}</tool_call>)

      assert %{
               calls: [
                 {"lua_run_tool",
                  %{"name" => "note", "arguments" => %{"text" => "door is flaky"}}}
               ]
             } =
               ChatML.parse(raw, @tools)

      # Without lua_run_tool on offer the name is left for the loop to reject.
      assert %{calls: [{"note", _}]} = ChatML.parse(raw, ["lua_eval"])
    end

    test "text around calls is kept, several calls are read in order" do
      raw =
        ~s(Checking.\n<tool_call>{"name": "lua_eval", "arguments": {"code": "return 1"}}</tool_call>\n<tool_call>{"name": "lua_eval", "arguments": {"code": "return 2"}}</tool_call>)

      assert %{
               text: "Checking.",
               calls: [{_, %{"code" => "return 1"}}, {_, %{"code" => "return 2"}}]
             } = ChatML.parse(raw, @tools)
    end

    test "plain answers, think blocks and control tokens" do
      assert %{text: "All quiet.", calls: []} =
               ChatML.parse("<think>\nhmm\n</think>\n\nAll quiet.<|im_end|>junk", @tools)

      assert %{text: nil, calls: []} = ChatML.parse("<think>never finished", @tools)
      assert %{text: "{not json}", calls: []} = ChatML.parse("{not json}", @tools)
      assert %{text: nil, calls: []} = ChatML.parse("", @tools)
    end
  end

  describe "render/3" do
    setup do
      messages = [Context.system("Be brief."), Context.user("What happened?")]
      %{messages: messages, tools: SootGhost.Tools.specs(:embedded)}
    end

    test "system, tools, turns and an open assistant turn", %{messages: messages, tools: tools} do
      prompt = ChatML.render(messages, tools)

      assert String.starts_with?(prompt, "<|im_start|>system\nBe brief.\n\n# Tools")
      assert prompt =~ ~s("name":"lua_run_tool")
      assert prompt =~ "<|im_start|>user\nWhat happened?<|im_end|>\n"
      assert String.ends_with?(prompt, "<|im_start|>assistant\n")
    end

    test "a tool round trip is rendered in Qwen's convention", %{messages: messages} do
      call = ReqLLM.ToolCall.new("c1", "lua_eval", ~s({"code":"return 1"}))

      assistant = %ReqLLM.Message{
        role: :assistant,
        content: [],
        tool_calls: [call],
        metadata: %{}
      }

      prompt = ChatML.render(messages ++ [assistant, Context.tool_result("c1", "1")], [])

      assert prompt =~
               ~s(<|im_start|>assistant\n<tool_call>\n{"arguments":{"code":"return 1"},"name":"lua_eval"}\n</tool_call><|im_end|>)

      assert prompt =~ "<|im_start|>user\n<tool_response>\n1\n</tool_response><|im_end|>"
    end

    test "the no-think switches", %{messages: messages} do
      assert ChatML.render(messages, [], :soft) =~ "What happened? /no_think<|im_end|>"
      assert String.ends_with?(ChatML.render(messages, [], :prefill), "<think>\n\n</think>\n\n")
    end
  end
end
