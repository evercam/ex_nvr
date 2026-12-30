defmodule ExNVR.Elements.CVSBuffererTest do
  @moduledoc false

  use ExUnit.Case

  alias ExNVR.Elements.CVSBufferer

  @ctx %{}
  @stream_format %Membrane.H264{width: 1080, height: 720}

  test "Buffer CVS (coded video sequence)" do
    assert {[], state} = CVSBufferer.handle_init(@ctx, nil)

    assert {[], %{decoder: decoder} = state} =
             CVSBufferer.handle_stream_format(:input, @stream_format, @ctx, state)

    assert is_reference(decoder)

    Enum.reduce(1..10, {state, []}, fn idx, {state, buffers} ->
      key_frame? = rem(idx, 4) == 0
      buffer = generate_buffer(key_frame?)

      buffers = if key_frame?, do: [buffer], else: [buffer | buffers]

      assert {[], %{cvs: ^buffers} = state} =
               CVSBufferer.handle_buffer(:input, buffer, @ctx, state)

      {state, buffers}
    end)
  end

  test "Return an error if no keyframe is received yet" do
    assert {[], state} = CVSBufferer.handle_init(@ctx, nil)

    assert {[notify_parent: {:snapshot, {:error, :no_keyframe}}], ^state} =
             CVSBufferer.handle_parent_notification(:snapshot, @ctx, state)

    assert {[], state} = CVSBufferer.handle_buffer(:input, generate_buffer(false), @ctx, state)

    assert {[notify_parent: {:snapshot, {:error, :no_keyframe}}], ^state} =
             CVSBufferer.handle_parent_notification(:snapshot, @ctx, state)
  end

  defp generate_buffer(key_frame?) do
    %Membrane.Buffer{
      payload: UUID.uuid4(),
      dts: 0,
      pts: 0,
      metadata: %{
        h264: %{
          key_frame?: key_frame?
        }
      }
    }
  end
end
