module Garnet::Audio
  alias PatchStream = MelodyBay::PatchStream

  # `MelodyBay::PatchStream` backed by `Kino::Audio::Decoder` for streaming
  # audio files on disk into `PatchSource` clip nodes.
  class FilePatchStream < MelodyBay::PatchStream
    getter path : String

    def initialize(@path : String)
      raise ArgumentError.new("Invalid patch clip path") if @path.includes?('\0')
    end

    def open(sample_rate : Int32) : Reader
      FileReader.new(@path, sample_rate)
    end

    private class FileReader < Reader
      @file : File
      @decoder : Kino::Audio::Decoder

      def initialize(@path : String, sample_rate : Int32)
        file = begin
          File.open(@path, "rb")
        rescue ex : IO::Error
          raise MelodyBay::Error.new("Could not open patch clip: #{@path} (#{ex.message})")
        end
        @file = file
        @decoder = begin
          Kino::Audio::Decoder.new(file, sample_rate: sample_rate, channels: 2)
        rescue ex : IO::Error | Kino::Audio::Error
          file.close
          raise MelodyBay::Error.new("Could not open patch clip: #{@path} (#{ex.message})")
        end
      end

      def read(buffer : Slice(Float32)) : Int32
        @decoder.read(buffer)
      rescue ex : IO::Error | Kino::Audio::Error
        raise MelodyBay::Error.new("Could not read patch clip: #{@path} (#{ex.message})")
      end

      def seek(frame : Int64) : Nil
        @decoder.seek(frame)
      rescue ex : IO::Error | Kino::Audio::Error
        raise MelodyBay::Error.new("Could not seek patch clip: #{@path} (#{ex.message})")
      end

      def close : Nil
        @file.close unless @file.closed?
      end
    end
  end
end
