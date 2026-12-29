module Kino::TS
  # Pure-Crystal streaming MPEG-TS (188-byte) and M2TS (192-byte) container
  # demuxer operating on any Crystal `IO`.
  class Reader
    private INITIAL_PROBE_SIZE = 2048
    private MAX_PSI_SCAN       = 4096
    private MAX_EARLY_PACKETS  = 2048
    private SEEK_SCAN_PACKETS  = 1024

    private class PesAssembler
      property buffer : IO::Memory = IO::Memory.new
      property? started : Bool = false
      property? keyframe : Bool = false
      property pcr : Int64? = nil

      def reset : Nil
        @buffer.clear
        @started = false
        @keyframe = false
        @pcr = nil
      end
    end

    getter tracks : Array(Track) = [] of Track
    getter pcr_pid : UInt16? = nil
    getter packet_size : Int32 = PACKET_SIZE
    getter? seekable : Bool = false

    @io : IO
    @sync_offset : Int32 = 0
    @stream_start : Int64 = 0_i64
    @eof : Bool = false
    @flushed : Bool = false

    @buf = IO::Memory.new
    @buf_pos : Int32 = 0

    @pat_assembler = PSI::SectionAssembler.new
    @pmt_assemblers = {} of UInt16 => PSI::SectionAssembler
    @pmt_pids = Set(UInt16).new
    @parsed_pmt_pids = Set(UInt16).new
    @pat_parsed : Bool = false

    @tracks_by_pid = {} of UInt16 => Track
    @pes_assemblers = {} of UInt16 => PesAssembler
    @pending_packets = Deque(Packet).new
    @early_packets = [] of Bytes

    def initialize(@io : IO)
      @seekable = probe_seekable(@io)
      @stream_start = @seekable ? @io.pos.to_i64 : 0_i64
      detect_packet_format
      scan_initial_psi
    end

    def m2ts? : Bool
      @packet_size == M2TS_PACKET_SIZE
    end

    def video_tracks : Array(Track)
      @tracks.select(&.video?)
    end

    def audio_tracks : Array(Track)
      @tracks.select(&.audio?)
    end

    def subtitle_tracks : Array(Track)
      @tracks.select(&.subtitle?)
    end

    def first_video_track : Track?
      @tracks.find(&.video?)
    end

    def first_audio_track : Track?
      @tracks.find(&.audio?)
    end

    def track(pid : UInt16) : Track?
      @tracks_by_pid[pid]?
    end

    # Reads the next demuxed elementary stream PES packet, or `nil` at EOF.
    def read_packet : Packet?
      loop do
        return @pending_packets.shift unless @pending_packets.empty?
        if @eof
          flush_assemblers unless @flushed
          return @pending_packets.shift?
        end

        raw = read_ts_packet
        if raw.nil?
          @eof = true
          next
        end

        process_ts_packet(raw)
      end
    end

    # Yields each remaining elementary stream PES packet until EOF.
    def each_packet(& : Packet ->) : Nil
      while packet = read_packet
        yield packet
      end
    end

    # Seeks to the nearest packet position at or before *seconds* (based on
    # 90 kHz PTS timestamps). Requires a seekable `IO`; returns `false` on
    # non-seekable streams or negative timestamps.
    def seek(seconds : Float64) : Bool
      return false unless @seekable
      return false if seconds < 0.0

      target_pts = (seconds * CLOCK_RATE.to_f64).to_i64

      @io.seek(0, IO::Seek::End)
      file_end = @io.pos.to_i64
      total_bytes = file_end - @stream_start
      total_packets = total_bytes // @packet_size.to_i64
      return false if total_packets <= 0

      if target_pts == 0_i64
        seek_to_packet_index(0_i64)
        return true
      end

      low = 0_i64
      high = total_packets - 1_i64
      best_index = 0_i64

      # Binary search over packet indices to find the highest packet index
      # whose first observable PES PTS is <= target_pts.
      while low <= high
        mid = low + (high - low) // 2_i64
        pts = probe_pts_at_packet(mid)
        if pts.nil?
          high = mid - 1_i64
        elsif pts <= target_pts
          best_index = mid
          low = mid + 1_i64
        else
          high = mid - 1_i64
        end
      end

      seek_to_packet_index(best_index)
      true
    end

    private def seek_to_packet_index(packet_index : Int64) : Nil
      offset = @stream_start + packet_index * @packet_size.to_i64
      @io.seek(offset, IO::Seek::Set)
      @buf.clear
      @buf_pos = 0
      @pending_packets.clear
      @pes_assemblers.each_value(&.reset)
      @pat_assembler.reset
      @pmt_assemblers.each_value(&.reset)
      @eof = false
      @flushed = false
    end

    private def probe_pts_at_packet(packet_index : Int64) : Int64?
      offset = @stream_start + packet_index * @packet_size.to_i64
      @io.seek(offset, IO::Seek::Set)

      packet_buf = Bytes.new(@packet_size)
      SEEK_SCAN_PACKETS.times do
        read = read_exact(@io, packet_buf)
        break if read < @packet_size

        ts = packet_buf[@sync_offset, PACKET_SIZE]
        next unless ts[0] == SYNC_BYTE

        header = TSHeader.parse(ts)
        next if header.tei? || !header.pusi? || !header.has_payload?
        next unless @tracks_by_pid.has_key?(header.pid)

        payload = ts[header.payload_offset, PACKET_SIZE - header.payload_offset]
        if pes = PES.parse(payload)
          return pes.pts if pes.pts >= 0
        end
      end

      nil
    end

    private def probe_seekable(io : IO) : Bool
      if io.responds_to?(:seek) && io.responds_to?(:pos)
        io.seek(0, IO::Seek::Current)
        true
      else
        false
      end
    rescue IO::Error | NotImplementedError
      false
    end

    private def detect_packet_format : Nil
      fill_buffer(INITIAL_PROBE_SIZE)
      slice = available_bytes
      return if slice.empty?

      # Prefer 3 consecutive sync bytes at 188-byte or 192-byte stride.
      if idx = find_sync_stride(slice, PACKET_SIZE, 3)
        @packet_size = PACKET_SIZE
        @sync_offset = 0
        advance_buffer(idx)
        return
      end

      if idx = find_sync_stride(slice, M2TS_PACKET_SIZE, 3)
        @packet_size = M2TS_PACKET_SIZE
        @sync_offset = 4
        # If the first sync byte is at >= 4, the 192-byte M2TS packet begins 4 bytes earlier.
        start_idx = idx >= 4 ? idx - 4 : idx
        if idx < 4
          @sync_offset = 0
          @packet_size = PACKET_SIZE
        end
        advance_buffer(start_idx)
        return
      end

      # Fallback for short streams (1-2 packets): check 2 consecutive sync bytes.
      if idx = find_sync_stride(slice, PACKET_SIZE, 2)
        @packet_size = PACKET_SIZE
        @sync_offset = 0
        advance_buffer(idx)
        return
      end

      if idx = find_sync_stride(slice, M2TS_PACKET_SIZE, 2)
        if idx >= 4
          @packet_size = M2TS_PACKET_SIZE
          @sync_offset = 4
          advance_buffer(idx - 4)
          return
        end
      end

      # Single-packet fallback.
      if slice.size >= M2TS_PACKET_SIZE && slice[0] != SYNC_BYTE && slice[4] == SYNC_BYTE
        @packet_size = M2TS_PACKET_SIZE
        @sync_offset = 4
      elsif idx = slice.index(SYNC_BYTE)
        @packet_size = PACKET_SIZE
        @sync_offset = 0
        advance_buffer(idx)
      end
    end

    private def find_sync_stride(slice : Bytes, stride : Int32, count : Int32) : Int32?
      limit = slice.size - stride * (count - 1)
      return nil if limit <= 0

      (0...limit).each do |i|
        next unless slice[i] == SYNC_BYTE
        matched = true
        (1...count).each do |k|
          if slice[i + k * stride] != SYNC_BYTE
            matched = false
            break
          end
        end
        return i if matched
      end

      nil
    end

    private def scan_initial_psi : Nil
      packets_scanned = 0
      while packets_scanned < MAX_PSI_SCAN
        raw = read_ts_packet
        if raw.nil?
          @eof = true
          break
        end
        packets_scanned += 1

        process_ts_packet(raw, buffering_early: true)

        if @pat_parsed && !@pmt_pids.empty? && @parsed_pmt_pids.size >= @pmt_pids.size
          break
        end
      end

      # Replay any elementary stream packets seen before PMT was discovered.
      unless @early_packets.empty?
        early = @early_packets
        @early_packets = [] of Bytes
        early.each do |pkt|
          process_ts_packet(pkt, buffering_early: false)
        end
      end
    end

    private def process_ts_packet(ts : Bytes, buffering_early : Bool = false) : Nil
      header = TSHeader.parse(ts)
      return if header.tei? || header.pid == NULL_PID || !header.has_payload?

      payload = ts[header.payload_offset, PACKET_SIZE - header.payload_offset]

      if header.pid == PAT_PID
        if section = @pat_assembler.feed(payload, header.pusi?)
          handle_pat(section)
        end
        return
      end

      if @pmt_pids.includes?(header.pid)
        assembler = @pmt_assemblers[header.pid] ||= PSI::SectionAssembler.new
        if section = assembler.feed(payload, header.pusi?)
          handle_pmt(header.pid, section)
        end
        return
      end

      if track = @tracks_by_pid[header.pid]?
        handle_es_packet(track, header, payload)
      elsif buffering_early && !@pat_parsed || (buffering_early && @parsed_pmt_pids.empty?)
        if @early_packets.size < MAX_EARLY_PACKETS
          copy = Bytes.new(PACKET_SIZE)
          copy.copy_from(ts)
          @early_packets << copy
        end
      end
    end

    private def handle_pat(section : Bytes) : Nil
      pat = PSI.parse_pat(section)
      @pat_parsed = true
      pat.programs.each_value do |pmt_pid|
        @pmt_pids << pmt_pid
      end
    rescue Error
      # Ignore corrupt PAT section and continue scanning.
    end

    private def handle_pmt(pmt_pid : UInt16, section : Bytes) : Nil
      pmt = PSI.parse_pmt(section)
      @parsed_pmt_pids << pmt_pid
      @pcr_pid ||= pmt.pcr_pid

      pmt.tracks.each do |track|
        unless @tracks_by_pid.has_key?(track.pid)
          @tracks_by_pid[track.pid] = track
          @tracks << track
        end
      end
    rescue Error
      # Ignore corrupt PMT section and continue scanning.
    end

    private def handle_es_packet(track : Track, header : TSHeader, payload : Bytes) : Nil
      assembler = @pes_assemblers[track.pid] ||= PesAssembler.new

      if header.pusi?
        emit_pes(track, assembler) if assembler.started?
        assembler.reset
        assembler.started = true
        assembler.keyframe = header.random_access?
        assembler.pcr = header.pcr
        assembler.buffer.write(payload)
      elsif assembler.started?
        assembler.buffer.write(payload)
      end
    end

    private def emit_pes(track : Track, assembler : PesAssembler) : Nil
      slice = assembler.buffer.to_slice
      return if slice.empty?

      if parsed = PES.parse(slice)
        @pending_packets << Packet.new(
          pid: track.pid,
          stream_id: parsed.stream_id,
          stream_type: track.stream_type,
          codec: track.codec,
          data: parsed.payload,
          pts: parsed.pts,
          dts: parsed.dts,
          keyframe: assembler.keyframe?,
          pcr: assembler.pcr,
        )
      end
    end

    private def flush_assemblers : Nil
      @flushed = true
      @tracks.each do |track|
        if assembler = @pes_assemblers[track.pid]?
          emit_pes(track, assembler) if assembler.started?
          assembler.reset
        end
      end
    end

    private def read_ts_packet : Bytes?
      loop do
        fill_buffer(@packet_size * 2) if available_size < @packet_size
        return nil if available_size < @packet_size

        slice = available_bytes
        if slice[@sync_offset] == SYNC_BYTE
          packet = Bytes.new(PACKET_SIZE)
          packet.copy_from(slice[@sync_offset, PACKET_SIZE])
          advance_buffer(@packet_size)
          return packet
        end

        # Lost sync: search forward for next sync byte.
        next_sync = slice[1..].index(SYNC_BYTE)
        if next_sync
          advance_buffer(next_sync + 1 - @sync_offset)
        else
          advance_buffer(slice.size)
        end
      end
    end

    private def available_size : Int32
      @buf.bytesize - @buf_pos
    end

    private def available_bytes : Bytes
      @buf.to_slice[@buf_pos..]
    end

    private def advance_buffer(n : Int32) : Nil
      return if n <= 0
      @buf_pos += n
      if @buf_pos >= @buf.bytesize
        @buf.clear
        @buf_pos = 0
      elsif @buf_pos >= 8192
        remaining = @buf.to_slice[@buf_pos..]
        compact = Bytes.new(remaining.size)
        compact.copy_from(remaining)
        @buf.clear
        @buf.write(compact)
        @buf_pos = 0
      end
    end

    private def fill_buffer(target : Int32) : Nil
      chunk = uninitialized UInt8[4096]
      while available_size < target
        n = @io.read(chunk.to_slice)
        break if n == 0
        @buf.write(chunk.to_slice[0, n])
      end
    end

    private def read_exact(io : IO, buf : Bytes) : Int32
      total = 0
      while total < buf.size
        n = io.read(buf[total..])
        break if n == 0
        total += n
      end
      total
    end
  end
end
