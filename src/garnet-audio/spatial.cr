require "./falloff"
require "garnet-math/vec"

struct Kino::Mixer::Session::Position
  def self.new(vector : Garnet::Math::Vec3) : self
    from(vector)
  end

  def to_vec3 : Garnet::Math::Vec3
    Garnet::Math::Vec3.new(x, y, z)
  end
end

module Garnet::Audio
  alias AttenuationModel = Kino::Mixer::Spatial::AttenuationModel
  alias Emitter = Kino::Mixer::Spatial::Emitter
  alias Position = Kino::Mixer::Session::Position
  alias PositionLike = Position | Garnet::Math::Vec3
  alias Listener = Kino::Mixer::Session::Listener
  alias SpatialCue = Kino::Mixer::Session::SpatialCue
  alias SpatialMixer = Kino::Mixer::Session::SpatialPlayback(Mixer, AcousticMap)

  # Predict placement on the World thread without accessing the mixer.
  def self.mix_at(listeners : Enumerable(Listener), position : PositionLike, range : Number, falloff : Falloff = Falloff.new) : Tuple(Float32, Float32)
    Kino::Mixer::Session.mix_at(listeners, position, range, falloff)
  end

  # Computes a Doppler pitch multiplier from relative listener/source positions
  # and velocities along the line of sight. Approaching sources raise pitch (> 1);
  # receding sources lower pitch (< 1).
  def self.doppler_pitch(listener_pos : Position | Garnet::Math::Vec3,
                         listener_vel : Position | Garnet::Math::Vec3,
                         source_pos : Position | Garnet::Math::Vec3,
                         source_vel : Position | Garnet::Math::Vec3, *,
                         speed_of_sound : Float64 = 343.0,
                         factor : Float64 = 1.0,
                         min_pitch : Float32 = 0.25_f32,
                         max_pitch : Float32 = 4.0_f32) : Float32
    Kino::Mixer::Spatial.doppler_pitch(
      Position.from(listener_pos).to_kino_vec3,
      Position.from(listener_vel).to_kino_vec3,
      Position.from(source_pos).to_kino_vec3,
      Position.from(source_vel).to_kino_vec3,
      speed_of_sound: speed_of_sound,
      factor: factor,
      min_pitch: min_pitch,
      max_pitch: max_pitch,
    )
  end

  # Converts an occlusion factor in `0.0..1.0` (0 = unobstructed, 1 = fully occluded)
  # into `{gain_scale, lowpass_cutoff_hz}` for pairing with a bus `BiquadFilter`.
  def self.occlusion_params(occlusion : Number, *,
                            min_cutoff_hz : Float64 = 450.0,
                            max_cutoff_hz : Float64 = 20_000.0,
                            min_gain : Float32 = 0.15_f32) : Tuple(Float32, Float64)
    Kino::Mixer::Spatial.occlusion_params(
      occlusion,
      min_cutoff_hz: min_cutoff_hz,
      max_cutoff_hz: max_cutoff_hz,
      min_gain: min_gain,
    )
  end
end
