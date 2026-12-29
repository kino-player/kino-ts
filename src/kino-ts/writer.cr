module Kino::TS
  # Pure-Crystal MPEG-TS (188-byte) container muxer writing to any Crystal `IO`.
  class Writer
    getter program_number : UInt16
    getter pmt_pid : UInt16
    getter transport_stream_id : UInt16
    getter tracks : Array(Track) = [] of Track
    property pcr_pid : UInt16? = nil
    getter packets_written : Int64 = 0_i64

    @io : IO
    @pat_pmt_interval : Int32
    @next_pid : UInt16 = 0x0100_u16
    @tracks_by_pid = {} of UInt16 => Track
    @continuity_counters = {} of UInt16 => UInt8
    @psi_written : Bool = false
    @packets_since_psi : Int32 = 0

    def initialize(
      @io : IO,
      @program_number : UInt16 = 1_u16,
      @pmt_pid : UInt16 = 0x1000_u16,
      @transport_stream_id : UInt16 = 1_u16,
      @pat_pmt_interval : Int32 = 200,
    )
    end

    # Registers an elementary stream track and returns its assigned PID.
    def add_track(
      stream_type : UInt8,
      pid : UInt16? = nil,
      language : String = "und",
      descriptors : Array(Descriptor) = [] of Descriptor,
    ) : UInt16
      assigned_pid = pid || allocate_pid
      raise Error.new("PID 0x#{assigned_pid.to_s(16)} is already registered") if @tracks_by_pid.has_key?(assigned_pid)

      codec = StreamType.codec_name(stream_type)
      media_type = StreamType.media_type(stream_type)

      track = Track.new(
        pid: assigned_pid,
        stream_type: stream_type,
        codec: codec,
        media_type: media_type,
        language: language,
        program_number: @program_number,
        descriptors: descriptors,
      )

      @tracks << track
      @tracks_by_pid[assigned_pid] = track

      # Prefer the first video track as PCR PID, falling back to the first track.
      if @pcr_pid.nil? || (track.video? && !@tracks_by_pid[@pcr_pid.not_nil!].video?)
        @pcr_pid = assigned_pid
      end

      assigned_pid
    end

    # Writes PAT and PMT PSI packets immediately.
    def write_pat_pmt : Nil
      raise Error.new("Cannot write PAT/PMT without at least one track") if @tracks.empty?

      pcr_pid = @pcr_pid || @tracks.first.pid
      pat_section = PSI.encode_pat(@transport_stream_id, {@program_number => @pmt_pid})
      pmt_section = PSI.encode_pmt(@program_number, pcr_pid, @tracks)

      write_psi_section(PAT_PID, pat_section)
      write_psi_section(@pmt_pid, pmt_section)

      @psi_written = true
      @packets_since_psi = 0
    end

    # Packetizes an elementary stream payload into a PES packet and writes
    # 188-byte MPEG-TS packets to the underlying `IO`.
    def write_packet(
      pid : UInt16,
      data : Bytes,
      pts : Int64 = NO_PTS,
      dts : Int64? = nil,
      keyframe : Bool = false,
    ) : Nil
      track = @tracks_by_pid[pid]?
      raise Error.new("Unknown track PID: 0x#{pid.to_s(16)}") unless track

      if !@psi_written || (@pat_pmt_interval > 0 && @packets_since_psi >= @pat_pmt_interval)
        write_pat_pmt
      end

      stream_id = StreamType.default_stream_id(track.stream_type)
      pes_header = PES.build_header(
        stream_id: stream_id,
        payload_size: data.size,
        pts: pts,
        dts: dts,
        unbounded: track.video?,
      )

      pcr_value : Int64? = nil
      if pid == @pcr_pid
        base_ts = dts || (pts >= 0 ? pts : 0_i64)
        pcr_value = (base_ts & PTS_MASK) * 300_i64
      end

      write_pes_packets(pid, pes_header, data, keyframe, pcr_value)
    end

    def flush : Nil
      @io.flush
    end

    private def allocate_pid : UInt16
      while @tracks_by_pid.has_key?(@next_pid) || @next_pid == @pmt_pid || @next_pid == PAT_PID
        @next_pid += 1_u16
      end
      pid = @next_pid
      @next_pid += 1_u16
      pid
    end

    private def next_continuity_counter(pid : UInt16) : UInt8
      cc = @continuity_counters[pid]? || 0_u8
      @continuity_counters[pid] = (cc + 1_u8) & 0x0F_u8
      cc
    end

    private def write_psi_section(pid : UInt16, section : Bytes) : Nil
      offset = 0
      first = true

      while offset < section.size
        pkt = Bytes.new(PACKET_SIZE, 0xFF_u8)
        pkt[0] = SYNC_BYTE
        pkt[1] = ((first ? 0x40_u8 : 0x00_u8) | ((pid >> 8) & 0x1F_u16).to_u8)
        pkt[2] = (pid & 0xFF_u16).to_u8
        pkt[3] = (0x10_u8 | next_continuity_counter(pid))

        pos = 4
        if first
          pkt[pos] = 0x00_u8 # pointer_field
          pos += 1
          first = false
        end

        avail = PACKET_SIZE - pos
        chunk = Math.min(avail, section.size - offset)
        section[offset, chunk].copy_to(pkt + pos)
        offset += chunk

        @io.write(pkt)
        @packets_written += 1
        @packets_since_psi += 1
      end
    end

    private def write_pes_packets(
      pid : UInt16,
      pes_header : Bytes,
      data : Bytes,
      keyframe : Bool,
      pcr : Int64?,
    ) : Nil
      total_size = pes_header.size + data.size
      offset = 0
      first = true

      loop do
        remaining = total_size - offset
        break if remaining == 0 && !first

        pkt = Bytes.new(PACKET_SIZE, 0xFF_u8)
        pkt[0] = SYNC_BYTE
        pkt[1] = ((first ? 0x40_u8 : 0x00_u8) | ((pid >> 8) & 0x1F_u16).to_u8)
        pkt[2] = (pid & 0xFF_u16).to_u8

        need_af = first && (keyframe || !pcr.nil?)
        af_base_len = 0
        if need_af
          # 1 byte flags + optional 6 bytes PCR
          af_base_len = 1 + (pcr.nil? ? 0 : 6)
        end

        max_payload = if need_af
                        PACKET_SIZE - 4 - 1 - af_base_len
                      else
                        PACKET_SIZE - 4
                      end

        payload_len = Math.min(remaining, max_payload)
        stuffing = max_payload - payload_len

        cc = next_continuity_counter(pid)
        payload_start = 4

        if need_af
          pkt[3] = (0x30_u8 | cc) # adaptation + payload
          af_len = af_base_len + stuffing
          pkt[4] = af_len.to_u8
          flags = 0x00_u8
          flags |= 0x40_u8 if keyframe
          flags |= 0x10_u8 unless pcr.nil?
          pkt[5] = flags

          if pcr_val = pcr
            pcr_base = pcr_val // 300_i64
            pcr_ext = pcr_val % 300_i64
            pkt[6] = ((pcr_base >> 25) & 0xFF_i64).to_u8
            pkt[7] = ((pcr_base >> 17) & 0xFF_i64).to_u8
            pkt[8] = ((pcr_base >> 9) & 0xFF_i64).to_u8
            pkt[9] = ((pcr_base >> 1) & 0xFF_i64).to_u8
            pkt[10] = (((pcr_base & 0x01_i64) << 7) | 0x7E_i64 | ((pcr_ext >> 8) & 0x01_i64)).to_u8
            pkt[11] = (pcr_ext & 0xFF_i64).to_u8
          end
          # Stuffing bytes are already 0xFF from Bytes.new(PACKET_SIZE, 0xFF_u8)
          payload_start = 5 + af_len
        elsif stuffing > 0
          pkt[3] = (0x30_u8 | cc) # adaptation + payload
          if stuffing == 1
            pkt[4] = 0x00_u8
            payload_start = 5
          else
            af_len = stuffing - 1
            pkt[4] = af_len.to_u8
            pkt[5] = 0x00_u8 # flags
            # Remaining (af_len - 1) stuffing bytes are already 0xFF
            payload_start = 5 + af_len
          end
        else
          pkt[3] = (0x10_u8 | cc) # payload only
          payload_start = 4
        end

        copy_pes_slice(pes_header, data, offset, pkt + payload_start, payload_len)
        offset += payload_len
        first = false

        @io.write(pkt)
        @packets_written += 1
        @packets_since_psi += 1

        break if offset >= total_size
      end
    end

    private def copy_pes_slice(
      pes_header : Bytes,
      data : Bytes,
      offset : Int32,
      dest : Bytes,
      length : Int32,
    ) : Nil
      return if length <= 0

      written = 0
      if offset < pes_header.size
        hdr_avail = pes_header.size - offset
        hdr_copy = Math.min(hdr_avail, length)
        pes_header[offset, hdr_copy].copy_to(dest)
        written += hdr_copy
      end

      if written < length
        data_offset = Math.max(0, offset - pes_header.size)
        data_copy = length - written
        data[data_offset, data_copy].copy_to(dest + written)
      end
    end
  end
end
