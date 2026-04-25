defmodule Instructor.SSEStreamParser do
  @moduledoc false

  def parse(stream) do
    stream
    |> ServerSentEvents.decode_stream()
    |> Stream.flat_map(fn
      %{data: "[DONE]"} -> []
      %{data: json} -> [decode_json!(json)]
    end)
  end

  defp decode_json!(data) do
    case Jason.decode(data) do
      {:ok, decoded} -> decoded
      {:error, err} -> raise "Error decoding: #{inspect(err)} \n\n #{inspect(data)}"
    end
  end
end
