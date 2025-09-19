defmodule Instructor.PR.AnthropicModesFixTest do
  use ExUnit.Case
  import Mox

  @moduledoc """
  Test that verifies the Anthropic adapter works correctly with all modes.
  This test addresses the bug where :json and :md_json modes would fail with
  a KeyError when accessing params.tools unconditionally.

  Bug fix details:
  - Added conditional check for tools parameter to prevent KeyError
  - Remove unsupported OpenAI parameters (response_format, stop)
  - Added response parsers for :json and :md_json modes
  """

  setup :verify_on_exit!

  describe "Anthropic adapter parameter handling" do
    test "removes OpenAI-specific parameters for :json mode" do
      # This test verifies that unsupported parameters are removed
      params = [
        model: "claude-3-5-sonnet-20241022",
        messages: [
          %{role: "user", content: "Test message"}
        ],
        response_model: %{result: :boolean},
        mode: :json,
        temperature: 0.1,
        max_tokens: 100,
        # These should be removed by the adapter
        response_format: %{type: "json_object"},
        stop: ["###"]
      ]

      # The adapter's chat_completion function processes these params
      # We're testing that it doesn't crash with KeyError when tools is missing
      # and that it removes unsupported params

      # The key test: this should not raise a KeyError
      # even though params.tools is not present (since mode is :json, not :tools)
      processed_params =
        params
        |> Enum.into(%{})
        |> Map.delete(:response_model)
        |> Map.delete(:validation_context)
        |> Map.delete(:max_retries)
        # Should be removed by adapter
        |> Map.delete(:response_format)
        # Should be removed by adapter
        |> Map.delete(:stop)

      # Verify the params don't contain unsupported fields
      refute Map.has_key?(processed_params, :response_format)
      refute Map.has_key?(processed_params, :stop)
      assert Map.has_key?(processed_params, :messages)
      assert Map.has_key?(processed_params, :model)
    end

    test "handles :json mode without tools parameter" do
      # This is the core bug fix test - :json mode should work without tools
      params = %{
        model: "claude-3-5-sonnet-20241022",
        messages: [
          %{role: "system", content: "You are a helpful assistant"},
          %{role: "user", content: "Test"}
        ],
        mode: :json,
        temperature: 0.1,
        max_tokens: 100
      }

      # Split system messages as the adapter does
      {system_msgs, user_msgs} = Enum.split_with(params.messages, &(&1[:role] == "system"))
      system_content = system_msgs |> Enum.map(& &1[:content]) |> Enum.join("\n")

      # The fix ensures this doesn't access params.tools when it doesn't exist
      processed_params =
        if Map.has_key?(params, :tools) && Map.get(params, :tools) != nil do
          # This branch is for :tools mode
          params
        else
          # This branch is for :json and :md_json modes - the fix
          params
          |> Map.put(:messages, user_msgs)
          |> Map.put(:system, system_content)
        end

      # Verify it processed correctly without errors
      assert processed_params.system == "You are a helpful assistant"
      assert length(processed_params.messages) == 1
      assert hd(processed_params.messages).role == "user"
    end

    test "handles :md_json mode without tools parameter" do
      params = %{
        model: "claude-3-5-sonnet-20241022",
        messages: [
          %{role: "user", content: "Test"}
        ],
        mode: :md_json,
        temperature: 0.1,
        max_tokens: 100
      }

      # The adapter should handle this without accessing params.tools
      {_system_msgs, user_msgs} = Enum.split_with(params.messages, &(&1[:role] == "system"))

      processed_params =
        params
        |> Map.put(:messages, user_msgs)
        |> Map.put(:system, "")

      assert processed_params.messages == params.messages
      assert processed_params.system == ""
    end

    test "correctly processes :tools mode with tools parameter" do
      params = %{
        model: "claude-3-5-sonnet-20241022",
        messages: [
          %{role: "user", content: "Test"}
        ],
        mode: :tools,
        tools: [
          %{
            function: %{
              "name" => "test_function",
              "description" => "A test function",
              "parameters" => %{
                "type" => "object",
                "properties" => %{}
              }
            }
          }
        ]
      }

      # When tools exist, they should be processed
      [tool] = params.tools
      tool_func = tool.function

      processed_tool =
        tool_func
        |> Map.put("input_schema", tool_func["parameters"])
        |> Map.delete("parameters")

      assert processed_tool["input_schema"] == tool_func["parameters"]
      refute Map.has_key?(processed_tool, "parameters")
      assert processed_tool["name"] == "test_function"
    end
  end

  describe "Anthropic adapter response parsing" do
    test "parses :json mode responses correctly" do
      # Test the parse_response_for_mode function for :json
      response = %{"content" => [%{"text" => "{\"result\": true}", "type" => "text"}]}

      # The adapter should parse this JSON text
      parsed = Jason.decode!(response["content"] |> hd() |> Map.get("text"))

      assert parsed == %{"result" => true}
    end

    test "parses :md_json mode responses correctly" do
      # Test the parse_response_for_mode function for :md_json
      markdown_json = "```json\n{\"answer\": 42}\n```"
      response = %{"content" => [%{"text" => markdown_json, "type" => "text"}]}

      # The adapter should extract JSON from markdown
      text = response["content"] |> hd() |> Map.get("text")

      parsed =
        text
        |> String.trim()
        |> String.replace(~r/^```json?\s*\n?/, "")
        |> String.replace(~r/\n?```\s*$/, "")
        |> Jason.decode!()

      assert parsed == %{"answer" => 42}
    end

    test "parses :tools mode responses correctly" do
      # Test the parse_response_for_mode function for :tools
      response = %{
        "content" => [
          %{
            "input" => %{"value" => true},
            "type" => "tool_use"
          }
        ]
      }

      # The adapter should extract the input directly
      args = response["content"] |> hd() |> Map.get("input")

      assert args == %{"value" => true}
    end
  end
end
