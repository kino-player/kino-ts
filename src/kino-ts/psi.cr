module Kino::TS
  module PSI
    struct PAT
      getter transport_stream_id : UInt16
      getter version_number : UInt8
      getter programs : Hash(UInt16, UInt16)

      def initialize(
        @transport_stream_id : UInt16,
        @version_number : UInt8,
        @programs : Hash(UInt16, UInt16),
      )
      end
    end

    struct PMT
      getter program_number : UInt16
      getter version_number : UInt8
      getter pcr_pid : UInt16
      getter program_descriptors : Array(Descriptor)
      getter tracks : Array(Track)

      def initialize(
        @program_number : UInt16,
        @version_number : UInt8,
        @pcr_pid : UInt16,
        @program_descriptors : Array(Descriptor),
        @tracks : Array(Track),
      )
      end
    end

    # Reassembles a PSI section that may span one or more TS packets.
    class SectionAssembler
      @buffer = IO::Memory.new
      @expected_length : Int32? = nil
      @started = false

      def reset : Nil
        @buffer.clear
        @expected_length = nil
        @started = false
      end

      # Feeds TS packet payload bytes into the assembler. Returns a complete
      # section `Bytes` (from `table_id` through the 4-byte CRC-32) when ready.
      def feed(payload : Bytes, pusi : Bool) : Bytes?
        return nil if payload.empty?

        data = payload
        if pusi
          pointer = payload[0].to_i32
          start = 1 + pointer
          return nil if start >= payload.size
          reset
          @started = true
          data = payload[start..]
        elsif !@started
          return nil
        end

        @buffer.write(data)
        buf = @buffer.to_slice

        if @expected_length.nil? && buf.size >= 3
          section_length = ((buf[1].to_i32 & 0x0F) << 8) | buf[2].to_i32
          @expected_length = 3 + section_length
        end

        if expected = @expected_length
          if buf.size >= expected
            section = Bytes.new(expected)
            section.copy_from(buf[0, expected])
            reset
            return section
          end
        end

        nil
      end
    end

    # Validates the CRC-32/MPEG-2 of a complete PSI section.
    def self.valid_crc?(section : Bytes) : Bool
      return false if section.size < 4
      expected = IO::ByteFormat::BigEndian.decode(UInt32, section[section.size - 4, 4])
      actual = CRC32.checksum(section[0, section.size - 4])
      actual == expected
    end

    # Parses a Program Association Table (PAT) section.
    def self.parse_pat(section : Bytes, verify_crc : Bool = true) : PAT
      raise Error.new("PAT section too short: #{section.size}") if section.size < 12
      raise Error.new("Invalid PAT table_id: 0x#{section[0].to_s(16)}") unless section[0] == TableID::PAT

      section_length = ((section[1].to_i32 & 0x0F) << 8) | section[2].to_i32
      total_len = 3 + section_length
      raise Error.new("Truncated PAT section") if total_len > section.size || total_len < 12

      slice = section[0, total_len]
      if verify_crc && !valid_crc?(slice)
        raise Error.new("PAT CRC-32/MPEG-2 mismatch")
      end

      ts_id = IO::ByteFormat::BigEndian.decode(UInt16, slice[3, 2])
      version = (slice[5] >> 1) & 0x1F_u8

      programs = {} of UInt16 => UInt16
      pos = 8
      end_pos = total_len - 4
      while pos + 4 <= end_pos
        program_number = IO::ByteFormat::BigEndian.decode(UInt16, slice[pos, 2])
        pid = (((slice[pos + 2] & 0x1F_u8).to_u16 << 8) | slice[pos + 3].to_u16)
        # Program number 0 is the Network Information Table (NIT), not a PMT.
        if program_number != 0_u16
          programs[program_number] = pid
        end
        pos += 4
      end

      PAT.new(ts_id, version, programs)
    end

    # Parses a Program Map Table (PMT) section.
    def self.parse_pmt(section : Bytes, verify_crc : Bool = true) : PMT
      raise Error.new("PMT section too short: #{section.size}") if section.size < 16
      raise Error.new("Invalid PMT table_id: 0x#{section[0].to_s(16)}") unless section[0] == TableID::PMT

      section_length = ((section[1].to_i32 & 0x0F) << 8) | section[2].to_i32
      total_len = 3 + section_length
      raise Error.new("Truncated PMT section") if total_len > section.size || total_len < 16

      slice = section[0, total_len]
      if verify_crc && !valid_crc?(slice)
        raise Error.new("PMT CRC-32/MPEG-2 mismatch")
      end

      program_number = IO::ByteFormat::BigEndian.decode(UInt16, slice[3, 2])
      version = (slice[5] >> 1) & 0x1F_u8
      pcr_pid = (((slice[8] & 0x1F_u8).to_u16 << 8) | slice[9].to_u16)
      program_info_length = ((slice[10].to_i32 & 0x0F) << 8) | slice[11].to_i32

      pos = 12
      end_pos = total_len - 4
      raise Error.new("Invalid PMT program_info_length") if pos + program_info_length > end_pos

      program_descriptors = parse_descriptors(slice[pos, program_info_length])
      pos += program_info_length

      tracks = [] of Track
      while pos + 5 <= end_pos
        stream_type = slice[pos]
        es_pid = (((slice[pos + 1] & 0x1F_u8).to_u16 << 8) | slice[pos + 2].to_u16)
        es_info_length = ((slice[pos + 3].to_i32 & 0x0F) << 8) | slice[pos + 4].to_i32
        pos += 5

        if pos + es_info_length > end_pos
          es_info_length = end_pos - pos
        end

        descriptors = parse_descriptors(slice[pos, es_info_length])
        pos += es_info_length

        codec, media_type, language = resolve_stream_metadata(stream_type, descriptors)
        tracks << Track.new(
          pid: es_pid,
          stream_type: stream_type,
          codec: codec,
          media_type: media_type,
          language: language,
          program_number: program_number,
          descriptors: descriptors,
        )
      end

      PMT.new(program_number, version, pcr_pid, program_descriptors, tracks)
    end

    def self.parse_descriptors(data : Bytes) : Array(Descriptor)
      descriptors = [] of Descriptor
      pos = 0
      while pos + 2 <= data.size
        tag = data[pos]
        len = data[pos + 1].to_i32
        pos += 2
        break if pos + len > data.size

        copy = Bytes.new(len)
        copy.copy_from(data[pos, len])
        descriptors << Descriptor.new(tag, copy)
        pos += len
      end
      descriptors
    end

    private def self.resolve_stream_metadata(
      stream_type : UInt8,
      descriptors : Array(Descriptor),
    ) : {String, MediaType, String}
      codec = StreamType.codec_name(stream_type)
      media_type = StreamType.media_type(stream_type)
      language = "und"

      descriptors.each do |desc|
        if lang = desc.language
          language = lang
        end

        if stream_type == StreamType::PRIVATE_DATA
          case desc.tag
          when DescriptorTag::DVB_SUBTITLE
            codec = "dvbsub"
            media_type = MediaType::Subtitle
          when DescriptorTag::TELETEXT
            codec = "teletext"
            media_type = MediaType::Subtitle
          when DescriptorTag::AC3
            codec = "ac3"
            media_type = MediaType::Audio
          when DescriptorTag::EAC3
            codec = "eac3"
            media_type = MediaType::Audio
          when DescriptorTag::DTS
            codec = "dts"
            media_type = MediaType::Audio
          when DescriptorTag::REGISTRATION
            case desc.registration_id
            when "AC-3"
              codec = "ac3"
              media_type = MediaType::Audio
            when "EAC3"
              codec = "eac3"
              media_type = MediaType::Audio
            when "Opus"
              codec = "opus"
              media_type = MediaType::Audio
            when "DTS1", "DTS2", "DTS3"
              codec = "dts"
              media_type = MediaType::Audio
            when "mlpa"
              codec = "truehd"
              media_type = MediaType::Audio
            when "HEVC"
              codec = "hevc"
              media_type = MediaType::Video
            when "CUEI"
              codec = "scte35"
              media_type = MediaType::Data
            end
          end
        end
      end

      {codec, media_type, language}
    end

    # Encodes a complete PAT section including its 4-byte CRC-32/MPEG-2.
    def self.encode_pat(
      transport_stream_id : UInt16,
      programs : Hash(UInt16, UInt16),
      version : UInt8 = 0_u8,
    ) : Bytes
      body_size = 5 + programs.size * 4 + 4 # header_after_len + entries + crc
      section = Bytes.new(3 + body_size)

      section[0] = TableID::PAT
      section[1] = (0xB0_u8 | ((body_size >> 8) & 0x0F)).to_u8
      section[2] = (body_size & 0xFF).to_u8
      IO::ByteFormat::BigEndian.encode(transport_stream_id, section[3, 2])
      section[5] = (0xC1_u8 | ((version & 0x1F_u8) << 1))
      section[6] = 0x00_u8 # section_number
      section[7] = 0x00_u8 # last_section_number

      pos = 8
      programs.each do |program_number, pmt_pid|
        IO::ByteFormat::BigEndian.encode(program_number, section[pos, 2])
        section[pos + 2] = (0xE0_u8 | ((pmt_pid >> 8) & 0x1F)).to_u8
        section[pos + 3] = (pmt_pid & 0xFF).to_u8
        pos += 4
      end

      crc = CRC32.checksum(section[0, pos])
      IO::ByteFormat::BigEndian.encode(crc, section[pos, 4])
      section
    end

    # Encodes a complete PMT section including descriptors and 4-byte CRC-32/MPEG-2.
    def self.encode_pmt(
      program_number : UInt16,
      pcr_pid : UInt16,
      tracks : Array(Track),
      version : UInt8 = 0_u8,
    ) : Bytes
      io = IO::Memory.new
      tracks.each do |track|
        desc_io = IO::Memory.new
        has_lang_desc = track.descriptors.any? { |d| d.tag == DescriptorTag::ISO_639_LANG }
        if !has_lang_desc && track.language.bytesize == 3 && track.language != "und"
          desc_io.write_byte(DescriptorTag::ISO_639_LANG)
          desc_io.write_byte(4_u8)
          desc_io.write(track.language.to_slice)
          desc_io.write_byte(0x00_u8) # audio_type: undefined
        end
        track.descriptors.each do |desc|
          desc_io.write_byte(desc.tag)
          desc_io.write_byte(desc.data.size.to_u8)
          desc_io.write(desc.data)
        end
        desc_bytes = desc_io.to_slice

        io.write_byte(track.stream_type)
        io.write_byte((0xE0_u8 | ((track.pid >> 8) & 0x1F)).to_u8)
        io.write_byte((track.pid & 0xFF).to_u8)
        io.write_byte((0xF0_u8 | ((desc_bytes.size >> 8) & 0x0F)).to_u8)
        io.write_byte((desc_bytes.size & 0xFF).to_u8)
        io.write(desc_bytes)
      end

      es_bytes = io.to_slice
      body_size = 9 + es_bytes.size + 4 # 5 + 4 (pcr/prog_info) + es + crc
      section = Bytes.new(3 + body_size)

      section[0] = TableID::PMT
      section[1] = (0xB0_u8 | ((body_size >> 8) & 0x0F)).to_u8
      section[2] = (body_size & 0xFF).to_u8
      IO::ByteFormat::BigEndian.encode(program_number, section[3, 2])
      section[5] = (0xC1_u8 | ((version & 0x1F_u8) << 1))
      section[6] = 0x00_u8
      section[7] = 0x00_u8
      section[8] = (0xE0_u8 | ((pcr_pid >> 8) & 0x1F)).to_u8
      section[9] = (pcr_pid & 0xFF).to_u8
      section[10] = 0xF0_u8 # program_info_length = 0
      section[11] = 0x00_u8

      es_bytes.copy_to(section + 12)
      pos = 12 + es_bytes.size

      crc = CRC32.checksum(section[0, pos])
      IO::ByteFormat::BigEndian.encode(crc, section[pos, 4])
      section
    end
  end
end
