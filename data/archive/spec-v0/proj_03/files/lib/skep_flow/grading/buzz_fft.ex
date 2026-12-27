defmodule SkepFlow.Grading.BuzzFft do
  @moduledoc false
  use Rustler, otp_app: :skep_flow, crate: "buzz_fft"

  require Logger

  @sample_rate_hz 48_000
  @max_pcm_bytes 2_880_000
  @min_pcm_bytes 19_200
  @dispute_arb_enabled Application.compile_env(:skep_flow, :buzz_fft_dispute_arbitration, false)

  @type acoustic_grade :: %{
          brood_band_db: float(),
          stress_band_db: float(),
          peak_hz: float(),
          estimated_frames: float(),
          queen_right_prob: float()
        }

  # NIF entrypoint implemented in native/buzz_fft/src/lib.rs
  def analyze_pcm_nif(_pcm_le_i16, _sample_rate), do: :erlang.nif_error(:nif_not_loaded)

  @spec grade_hive_recording(binary()) :: {:ok, acoustic_grade()} | {:error, atom()}
  def grade_hive_recording(wav_binary) when is_binary(wav_binary) do
    with {:ok, pcm_payload} <- sanitize_sonim_wav(wav_binary) do
      task =
        Task.Supervisor.async_nolink(SkepFlow.AcousticTaskSupervisor, fn ->
          analyze_pcm_nif(pcm_payload, @sample_rate_hz)
        end)

      case Task.yield(task, 2_500) || Task.shutdown(task, :brutal_kill) do
        {:ok, {:ok, {brood_db, stress_db, peak_hz, frames}}} ->
          {:ok,
           %{
             brood_band_db: Float.round(brood_db, 2),
             stress_band_db: Float.round(stress_db, 2),
             peak_hz: Float.round(peak_hz, 1),
             estimated_frames: Float.round(frames, 1),
             queen_right_prob: queen_right_probability(brood_db, stress_db)
           }}

        {:ok, {:error, reason}} ->
          {:error, reason}

        nil ->
          Logger.error("buzz_fft NIF timed out; killed worker to protect BEAM scheduler")
          {:error, :fft_timeout}
      end
    end
  end

  # Workaround: ruggedized Sonim XP8/XP10 field phones occasionally emit truncated RIFF
  # headers or odd-byte PCM tails on low battery, which previously leaked memory in Rust.
  defp sanitize_sonim_wav(<<"RIFF", _size::little-32, "WAVE", rest::binary>>) do
    case extract_data_chunk(rest) do
      {:ok, pcm} when byte_size(pcm) < @min_pcm_bytes ->
        {:error, :recording_too_short}

      {:ok, pcm} when byte_size(pcm) > @max_pcm_bytes ->
        trimmed = binary_part(pcm, 0, @max_pcm_bytes)
        {:ok, ensure_even_pcm(trimmed)}

      {:ok, pcm} ->
        {:ok, ensure_even_pcm(pcm)}

      {:error, _} = err ->
        err
    end
  end

  defp sanitize_sonim_wav(_invalid), do: {:error, :invalid_wav_header}

  defp extract_data_chunk(<<"data", chunk_len::little-32, payload::binary>>) do
    available = byte_size(payload)
    usable = min(chunk_len, available)
    {:ok, binary_part(payload, 0, usable)}
  end

  defp extract_data_chunk(<<_tag::binary-4, chunk_len::little-32, rest::binary>>) do
    if byte_size(rest) > chunk_len do
      <<_skip::binary-size(chunk_len), next::binary>> = rest
      extract_data_chunk(next)
    else
      {:error, :missing_data_chunk}
    end
  end

  defp extract_data_chunk(_), do: {:error, :malformed_riff_chunks}

  defp ensure_even_pcm(pcm) do
    rem_bytes = rem(byte_size(pcm), 2)
    if rem_bytes == 0, do: pcm, else: binary_part(pcm, 0, byte_size(pcm) - 1)
  end

  defp queen_right_probability(brood_db, stress_db) do
    delta = brood_db - stress_db
    prob = 1.0 / (1.0 + :math.exp(-0.35 * (delta - 4.0)))
    Float.round(prob, 3)
  end

  # TODO: Roadmap - compare drop-off vs pick-up buzz_fft scores for grower escrow disputes
  def compare_drop_vs_pickup(drop_score, pickup_score) when @dispute_arb_enabled do
    %{frame_delta: Float.round(pickup_score.estimated_frames - drop_score.estimated_frames, 2)}
  end

  def compare_drop_vs_pickup(_drop, _pickup), do: {:error, :feature_disabled}
end
