defmodule ExNVR.Elements.CVSBufferer do
  @moduledoc """
  Element that buffers the last Coded Video Sequence (CVS) and sent it whenever
  an output pad is linked

  A use case of this element, is when we want to get a live snapshot from a
  stream, so instead of decoding the whole stream, we'll buffer the last CVS and
  decode it to get the latest snapshot
  """

  use Membrane.Sink

  require ExNVR.Utils

  import ExNVR.MediaUtils, only: [to_annexb: 1]

  alias ExNVR.AV.{Decoder, VideoProcessor}
  alias ExNVR.Utils
  alias Membrane.{H264, H265}

  def_input_pad :input,
    flow_control: :auto,
    accepted_format:
      any_of(
        %H264{alignment: :au},
        %H265{alignment: :au}
      ),
    availability: :always

  @impl true
  def handle_init(_ctx, _options) do
    {[], %{cvs: [], decoder: nil, width: 0, height: 0}}
  end

  @impl true
  def handle_stream_format(:input, stream_format, _ctx, state) do
    codec =
      case stream_format do
        %H264{} -> :h264
        %H265{} -> :hevc
      end

    {[], %{state | decoder: Decoder.new(codec, out_format: :yuvj420p)}}
  end

  @impl true
  def handle_buffer(:input, buffer, _ctx, state) when Utils.keyframe(buffer) do
    {[], %{state | cvs: [buffer]}}
  end

  @impl true
  def handle_buffer(:input, %Membrane.Buffer{} = buffer, _ctx, state) do
    {[], %{state | cvs: [buffer | state.cvs]}}
  end

  @impl true
  def handle_parent_notification(:snapshot, _ctx, state) do
    {[notify_parent: {:snapshot, snapshot(List.last(state.cvs), state)}], state}
  end

  # Nothing can be decoded until the first keyframe is received
  defp snapshot(first_buffer, state) when Utils.keyframe(first_buffer) do
    state.cvs
    |> Enum.reduce([], &[%{&1 | payload: to_annexb(&1.payload)} | &2])
    |> ExNVR.MediaUtils.decode_last(state.decoder)
    |> VideoProcessor.encode_to_jpeg()
    |> then(&{:ok, &1})
  end

  defp snapshot(_first_buffer, _state), do: {:error, :no_keyframe}
end
