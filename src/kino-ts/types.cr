module Kino::TS
  enum MediaType
    Video
    Audio
    Subtitle
    Data
  end

  # A PSI descriptor attached to a program or elementary stream in PMT.
  struct Descriptor
    getter tag : UInt8
    getter data : Bytes

    def initialize(@tag : UInt8, @data : Bytes)
    end

    # Parses the 3-character ISO 639 language code from an `0x0A` or `0x59` descriptor.
    def language : String?
      return unless (@tag == DescriptorTag::ISO_639_LANG || @tag == DescriptorTag::DVB_SUBTITLE) && @data.size >= 3
      String.new(@data[0, 3])
    end

    # Parses the 4-byte format identifier from a Registration descriptor (`0x05`).
    def registration_id : String?
      return unless @tag == DescriptorTag::REGISTRATION && @data.size >= 4
      String.new(@data[0, 4])
    end
  end

  # Metadata describing an elementary stream discovered from PMT.
  struct Track
    getter pid : UInt16
    getter stream_type : UInt8
    getter codec : String
    getter media_type : MediaType
    getter language : String
    getter program_number : UInt16
    getter descriptors : Array(Descriptor)

    def initialize(
      @pid : UInt16,
      @stream_type : UInt8,
      @codec : String,
      @media_type : MediaType,
      @language : String = "und",
      @program_number : UInt16 = 1_u16,
      @descriptors : Array(Descriptor) = [] of Descriptor,
    )
    end

    def video? : Bool
      @media_type.video?
    end

    def audio? : Bool
      @media_type.audio?
    end

    def subtitle? : Bool
      @media_type.subtitle?
    end

    def data? : Bool
      @media_type.data?
    end
  end

  # A parsed 188-byte MPEG-TS packet header and optional adaptation field info.
  struct TSHeader
    getter? tei : Bool
    getter? pusi : Bool
    getter? priority : Bool
    getter pid : UInt16
    getter scrambling_control : UInt8
    getter adaptation_field_control : UInt8
    getter continuity_counter : UInt8
    getter? discontinuity : Bool
    getter? random_access : Bool
    getter pcr : Int64?
    getter payload_offset : Int32

    def initialize(
      @tei : Bool,
      @pusi : Bool,
      @priority : Bool,
      @pid : UInt16,
      @scrambling_control : UInt8,
      @adaptation_field_control : UInt8,
      @continuity_counter : UInt8,
      @discontinuity : Bool,
      @random_access : Bool,
      @pcr : Int64?,
      @payload_offset : Int32,
    )
    end

    def has_adaptation_field? : Bool
      (@adaptation_field_control & 0b10_u8) != 0
    end

    def has_payload? : Bool
      (@adaptation_field_control & 0b01_u8) != 0 && @payload_offset < PACKET_SIZE
    end

    # Parses a 188-byte TS packet header and adaptation field.
    def self.parse(packet : Bytes) : TSHeader
      raise Error.new("Invalid TS packet size: #{packet.size}") if packet.size < PACKET_SIZE
      raise Error.new("Missing TS sync byte 0x47 (got 0x#{packet[0].to_s(16)})") unless packet[0] == SYNC_BYTE

      b1 = packet[1]
      b2 = packet[2]
      b3 = packet[3]

      tei = (b1 & 0x80_u8) != 0
      pusi = (b1 & 0x40_u8) != 0
      priority = (b1 & 0x20_u8) != 0
      pid = (((b1 & 0x1F_u8).to_u16 << 8) | b2.to_u16)
      scrambling = (b3 >> 6) & 0x03_u8
      afc = (b3 >> 4) & 0x03_u8
      cc = b3 & 0x0F_u8

      discontinuity = false
      random_access = false
      pcr : Int64? = nil
      payload_offset = 4

      if (afc & 0b10_u8) != 0
        af_len = packet[4].to_i32
        payload_offset = 5 + af_len
        if payload_offset > PACKET_SIZE
          payload_offset = PACKET_SIZE
        end

        if af_len > 0 && 5 < PACKET_SIZE
          flags = packet[5]
          discontinuity = (flags & 0x80_u8) != 0
          random_access = (flags & 0x40_u8) != 0
          pcr_flag = (flags & 0x10_u8) != 0

          if pcr_flag && af_len >= 7 && 12 <= PACKET_SIZE
            pcr_base = (packet[6].to_i64 << 25) |
                       (packet[7].to_i64 << 17) |
                       (packet[8].to_i64 << 9) |
                       (packet[9].to_i64 << 1) |
                       (packet[10].to_i64 >> 7)
            pcr_ext = ((packet[10].to_i64 & 0x01_i64) << 8) | packet[11].to_i64
            pcr = pcr_base * 300_i64 + pcr_ext
          end
        end
      end

      new(
        tei: tei,
        pusi: pusi,
        priority: priority,
        pid: pid,
        scrambling_control: scrambling,
        adaptation_field_control: afc,
        continuity_counter: cc,
        discontinuity: discontinuity,
        random_access: random_access,
        pcr: pcr,
        payload_offset: payload_offset,
      )
    end
  end

  # A demuxed elementary stream PES packet with timing and payload.
  struct Packet
    getter pid : UInt16
    getter stream_id : UInt8
    getter stream_type : UInt8
    getter codec : String
    getter data : Bytes
    getter pts : Int64
    getter dts : Int64
    getter? keyframe : Bool
    getter pcr : Int64?

    def initialize(
      @pid : UInt16,
      @stream_id : UInt8,
      @stream_type : UInt8,
      @codec : String,
      @data : Bytes,
      @pts : Int64 = NO_PTS,
      @dts : Int64 = NO_PTS,
      @keyframe : Bool = false,
      @pcr : Int64? = nil,
    )
    end

    def has_pts? : Bool
      @pts >= 0
    end

    def has_dts? : Bool
      @dts >= 0
    end

    def pts_seconds : Float64
      return 0.0 if @pts < 0
      @pts.to_f64 / CLOCK_RATE.to_f64
    end

    def dts_seconds : Float64
      return 0.0 if @dts < 0
      @dts.to_f64 / CLOCK_RATE.to_f64
    end
  end
end
