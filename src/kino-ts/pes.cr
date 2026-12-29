module Kino::TS
  module PES
    struct ParsedPES
      getter stream_id : UInt8
      getter pts : Int64
      getter dts : Int64
      getter payload : Bytes

      def initialize(
        @stream_id : UInt8,
        @pts : Int64,
        @dts : Int64,
        @payload : Bytes,
      )
      end
    end

    # Returns true if the given PES `stream_id` carries an optional PES header
    # (ISO/IEC 13818-1 Table 2-21).
    def self.has_optional_header?(stream_id : UInt8) : Bool
      case stream_id
      when 0xBC_u8, 0xBE_u8, 0xBF_u8, 0xF0_u8, 0xF1_u8, 0xF2_u8, 0xF8_u8, 0xFF_u8
        false
      else
        true
      end
    end

    # Decodes a 33-bit PTS or DTS timestamp from a 5-byte PES timestamp field.
    def self.decode_timestamp(bytes : Bytes) : Int64
      raise Error.new("PES timestamp requires 5 bytes") if bytes.size < 5
      ((bytes[0].to_i64 & 0x0E_i64) << 29) |
        (bytes[1].to_i64 << 22) |
        ((bytes[2].to_i64 & 0xFE_i64) << 14) |
        (bytes[3].to_i64 << 7) |
        (bytes[4].to_i64 >> 1)
    end

    # Encodes a 33-bit PTS or DTS timestamp into 5 bytes with the given
    # 4-bit prefix nibble (`0x20` for PTS only, `0x30` for PTS with DTS,
    # `0x10` for DTS).
    def self.encode_timestamp(value : Int64, prefix : UInt8) : Bytes
      ts = value & PTS_MASK
      out = Bytes.new(5)
      out[0] = (prefix | (((ts >> 30) & 0x07_i64) << 1) | 0x01_i64).to_u8
      out[1] = ((ts >> 22) & 0xFF_i64).to_u8
      out[2] = ((((ts >> 15) & 0x7F_i64) << 1) | 0x01_i64).to_u8
      out[3] = ((ts >> 7) & 0xFF_i64).to_u8
      out[4] = (((ts & 0x7F_i64) << 1) | 0x01_i64).to_u8
      out
    end

    # Parses a complete PES packet buffer, returning `nil` if the buffer does
    # not start with a valid `00 00 01` PES start code prefix.
    def self.parse(data : Bytes) : ParsedPES?
      return nil if data.size < 6
      return nil unless data[0] == 0x00_u8 && data[1] == 0x00_u8 && data[2] == 0x01_u8

      stream_id = data[3]
      pes_packet_length = IO::ByteFormat::BigEndian.decode(UInt16, data[4, 2]).to_i32

      end_offset = data.size
      if pes_packet_length > 0 && 6 + pes_packet_length < end_offset
        end_offset = 6 + pes_packet_length
      end

      unless has_optional_header?(stream_id)
        payload = Bytes.new(end_offset - 6)
        payload.copy_from(data[6, payload.size]) if payload.size > 0
        return ParsedPES.new(stream_id, NO_PTS, NO_PTS, payload)
      end

      return nil if end_offset < 9

      pts_dts_flags = (data[7] >> 6) & 0x03_u8
      header_data_length = data[8].to_i32
      payload_start = 9 + header_data_length
      return nil if payload_start > end_offset

      pts = NO_PTS
      dts = NO_PTS

      if pts_dts_flags == 0b10_u8 && header_data_length >= 5 && 14 <= end_offset
        pts = decode_timestamp(data[9, 5])
        dts = pts
      elsif pts_dts_flags == 0b11_u8 && header_data_length >= 10 && 19 <= end_offset
        pts = decode_timestamp(data[9, 5])
        dts = decode_timestamp(data[14, 5])
      end

      payload_len = end_offset - payload_start
      payload = Bytes.new(payload_len)
      payload.copy_from(data[payload_start, payload_len]) if payload_len > 0

      ParsedPES.new(stream_id, pts, dts, payload)
    end

    # Builds a PES header for muxing an elementary stream payload.
    def self.build_header(
      stream_id : UInt8,
      payload_size : Int32,
      pts : Int64 = NO_PTS,
      dts : Int64? = nil,
      unbounded : Bool = false,
    ) : Bytes
      has_pts = pts >= 0
      has_dts = has_pts && !dts.nil? && dts != pts && dts >= 0

      pts_dts_flags = if has_dts
                        0b11_u8
                      elsif has_pts
                        0b10_u8
                      else
                        0b00_u8
                      end

      header_data_length = if has_dts
                             10_u8
                           elsif has_pts
                             5_u8
                           else
                             0_u8
                           end

      total_after_len = 3 + header_data_length.to_i32 + payload_size
      pes_length = if unbounded || total_after_len > 0xFFFF
                     0_u16
                   else
                     total_after_len.to_u16
                   end

      header = Bytes.new(9 + header_data_length.to_i32)
      header[0] = 0x00_u8
      header[1] = 0x00_u8
      header[2] = 0x01_u8
      header[3] = stream_id
      IO::ByteFormat::BigEndian.encode(pes_length, header[4, 2])
      header[6] = 0x80_u8 # '10' marker bits
      header[7] = (pts_dts_flags << 6)
      header[8] = header_data_length

      if has_dts
        encode_timestamp(pts, 0x30_u8).copy_to(header + 9)
        encode_timestamp(dts.not_nil!, 0x10_u8).copy_to(header + 14)
      elsif has_pts
        encode_timestamp(pts, 0x20_u8).copy_to(header + 9)
      end

      header
    end
  end
end
