defmodule Instructor.Adapters.Anthropic do
  @moduledoc """
  Anthropic adapter for Instructor.

  ## Configuration

  ```elixir
  config :instructor, adapter: Instructor.Adapters.Anthropic, anthropic: [
    api_key: "your_api_key" # Will use ANTHROPIC_API_KEY environment variable if not provided
  ]
  ```

  or at runtime:

  ```elixir
  Instructor.chat_completion(..., [
    adapter: Instructor.Adapters.Anthropic,
    api_key: "your_api_key" # Will use ANTHROPIC_API_KEY environment variable if not provided
  ])
  ```

  To get an Anthropic API key, see [Anthropic](https://console.anthropic.com/settings/keys).
  """

  @behaviour Instructor.Adapter
  alias Instructor.SSEStreamParser

  @impl true
  def chat_completion(params, user_config \\ nil) do
    config = config(user_config)

    # Peel off instructor only parameters
    {_, params} = Keyword.pop(params, :response_model)
    {_, params} = Keyword.pop(params, :validation_context)
    {_, params} = Keyword.pop(params, :max_retries)
    {mode, params} = Keyword.pop(params, :mode)
    stream = Keyword.get(params, :stream, false)
    params = Enum.into(params, %{})

    # Remove OpenAI-specific parameters that Anthropic doesn't support
    params =
      params
      |> Map.delete(:response_format)
      |> Map.delete(:stop)

    {system_prompt, messages} = params.messages |> Enum.split_with(&(&1[:role] == "system"))
    system_prompt = system_prompt |> Enum.map(& &1[:content]) |> Enum.join("\n")

    # Only process tools if they exist (for :tools mode)
    params =
      if Map.has_key?(params, :tools) && params.tools != nil do
        [tool] = params.tools
        tool = tool.function

        tool =
          tool
          |> Map.put("input_schema", tool["parameters"])
          |> Map.delete("parameters")

        params
        |> Map.put(:messages, messages)
        |> Map.put(:tools, [tool])
        |> Map.put(:tool_choice, %{"type" => "tool", "name" => tool["name"]})
        |> Map.put(:system, system_prompt)
      else
        # For non-tools modes (:json, :md_json), just update messages and system
        params
        |> Map.put(:messages, messages)
        |> Map.put(:system, system_prompt)
      end

    if stream do
      do_streaming_chat_completion(mode, params, config)
    else
      do_chat_completion(mode, params, config)
    end
  end

  @impl true
  def reask_messages(raw_response, params, _config) do
    reask_messages_for_mode(params[:mode], raw_response)
  end

  defp reask_messages_for_mode(:tools, %{
         "content" => [%{"input" => args, "type" => "tool_use", "id" => id, "name" => name}]
       }) do
    [
      %{
        role: "assistant",
        content: [
          %{
            type: "tool_use",
            id: id,
            name: name,
            input: args
          }
        ]
      },
      %{
        role: "user",
        content: [
          %{
            type: "tool_result",
            tool_use_id: id,
            content: Jason.encode!(args)
          }
        ]
      }
    ]
  end

  defp reask_messages_for_mode(_mode, _raw_response) do
    []
  end

  defp do_chat_completion(mode, params, config) do
    options = get_anthropic_http_opts(config) |> Keyword.merge(json: params)

    case Req.post(url(config), options) do
      {:ok, %Req.Response{status: 200, body: body} = response} ->
        {:ok, response, parse_response_for_mode(mode, body)}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, "Unexpected HTTP response code: #{status}\n#{inspect(body)}"}

      e ->
        e
    end
  end

  defp do_streaming_chat_completion(mode, params, config) do
    pid = self()
    options = get_anthropic_http_opts(config) |> Keyword.merge(json: params)

    Stream.resource(
      fn ->
        Task.async(fn ->
          options =
            Keyword.merge(options,
              into: fn {:data, data}, {req, resp} ->
                send(pid, data)
                {:cont, {req, resp}}
              end
            )

          Req.post!(url(config), options)
          send(pid, :done)
        end)
      end,
      fn task ->
        receive do
          :done ->
            {:halt, task}

          data ->
            {[data], task}
        after
          15_000 ->
            {:halt, task}
        end
      end,
      fn _ -> nil end
    )
    |> SSEStreamParser.parse()
    |> Stream.map(fn chunk -> parse_stream_chunk_for_mode(mode, chunk) end)
  end

  defp get_anthropic_http_opts(config) do
    Keyword.merge(http_options(config),
      headers: [{"x-api-key", api_key(config)}, {"anthropic-version", " 2023-06-01"}]
    )
  end

  defp parse_stream_chunk_for_mode(:tools, %{"type" => event})
       when event in [
              "message_start",
              "ping",
              "content_block_start",
              "content_block_stop",
              "message_stop",
              "message_delta",
              "completion"
            ] do
    ""
  end

  defp parse_stream_chunk_for_mode(:tools, %{
         "type" => "content_block_delta",
         "delta" => %{"partial_json" => delta, "type" => "input_json_delta"}
       }) do
    delta
  end

  defp parse_response_for_mode(:tools, %{"content" => [%{"input" => args, "type" => "tool_use"}]}) do
    args
  end

  defp parse_response_for_mode(:json, %{"content" => [%{"text" => text, "type" => "text"}]}) do
    Jason.decode!(text)
  end

  defp parse_response_for_mode(:md_json, %{"content" => [%{"text" => text, "type" => "text"}]}) do
    # Extract JSON from markdown code block
    text
    |> String.trim()
    |> String.replace(~r/^```json?\s*\n?/, "")
    |> String.replace(~r/\n?```\s*$/, "")
    |> Jason.decode!()
  end

  defp url(config), do: api_url(config) <> "/v1/messages"

  defp api_url(config), do: Keyword.fetch!(config, :api_url)
  defp api_key(config), do: Keyword.fetch!(config, :api_key)
  defp http_options(config), do: Keyword.fetch!(config, :http_options)

  defp config(nil), do: config(Application.get_env(:instructor, :anthropic, []))

  defp config(base_config) do
    default_config = [
      api_url: "https://api.anthropic.com/",
      api_key: System.get_env("ANTHROPIC_API_KEY"),
      http_options: [receive_timeout: 60_000]
    ]

    Keyword.merge(default_config, base_config)
  end
end
