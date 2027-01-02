require "./spec_helper"
require "file_utils"
require "json"

private class NonSeekableIO < IO
  def initialize(@inner : IO)
  end

  def read(slice : Bytes) : Int32
    @inner.read(slice)
  end

  def write(slice : Bytes) : Nil
    raise NotImplementedError.new("write")
  end
end

describe Kino::TS do
  describe "CRC32" do
    it "computes standard CRC-32/MPEG-2 check value for '123456789'" do
      Kino::TS.crc32("123456789".to_slice).should eq(0x0376_E6E7_u32)
    end

    it "supports incremental update" do
      crc = Kino::TS::CRC32.update(Kino::TS::CRC32::INITIAL, "1234".to_slice)
      crc = Kino::TS::CRC32.update(crc, "56789".to_slice)
      crc.should eq(0x0376_E6E7_u32)
    end
  end

  describe "PSI PAT & PMT" do
    it "encodes and parses PAT with CRC-32/MPEG-2 validation" do
      section = Kino::TS::PSI.encode_pat(0x1234_u16, {1_u16 => 0x1000_u16, 2_u16 => 0x1001_u16}, version: 3_u8)
      Kino::TS::PSI.valid_crc?(section).should be_true

      pat = Kino::TS::PSI.parse_pat(section)
      pat.transport_stream_id.should eq(0x1234_u16)
      pat.version_number.should eq(3_u8)
      pat.programs.should eq({1_u16 => 0x1000_u16, 2_u16 => 0x1001_u16})

      # Corrupt a byte and verify CRC rejection
      corrupted = section.dup
      corrupted[8] ^= 0xFF_u8
      expect_raises(Kino::TS::Error, /CRC/) do
        Kino::TS::PSI.parse_pat(corrupted)
      end
    end

    it "encodes and parses PMT with stream types, descriptors, and ISO 639 languages" do
      dvb_sub_desc = Kino::TS::Descriptor.new(
        Kino::TS::DescriptorTag::DVB_SUBTITLE,
        Bytes['f'.ord.to_u8, 'r'.ord.to_u8, 'a'.ord.to_u8, 0x10_u8, 0x00_u8, 0x01_u8, 0x00_u8, 0x01_u8]
      )
      opus_reg_desc = Kino::TS::Descriptor.new(
        Kino::TS::DescriptorTag::REGISTRATION,
        "Opus".to_slice
      )

      tracks = [
        Kino::TS::Track.new(0x0100_u16, Kino::TS::StreamType::H264, "h264", Kino::TS::MediaType::Video),
        Kino::TS::Track.new(0x0101_u16, Kino::TS::StreamType::AAC, "aac", Kino::TS::MediaType::Audio, language: "eng"),
        Kino::TS::Track.new(0x0102_u16, Kino::TS::StreamType::HEVC, "hevc", Kino::TS::MediaType::Video),
        Kino::TS::Track.new(0x0103_u16, Kino::TS::StreamType::AC3, "ac3", Kino::TS::MediaType::Audio, language: "spa"),
        Kino::TS::Track.new(0x0104_u16, Kino::TS::StreamType::PRIVATE_DATA, "dvbsub", Kino::TS::MediaType::Subtitle, descriptors: [dvb_sub_desc]),
        Kino::TS::Track.new(0x0105_u16, Kino::TS::StreamType::PRIVATE_DATA, "opus", Kino::TS::MediaType::Audio, descriptors: [opus_reg_desc]),
      ]

      section = Kino::TS::PSI.encode_pmt(1_u16, 0x0100_u16, tracks, version: 2_u8)
      Kino::TS::PSI.valid_crc?(section).should be_true

      pmt = Kino::TS::PSI.parse_pmt(section)
      pmt.program_number.should eq(1_u16)
      pmt.version_number.should eq(2_u8)
      pmt.pcr_pid.should eq(0x0100_u16)
      pmt.tracks.size.should eq(6)

      pmt.tracks[0].codec.should eq("h264")
      pmt.tracks[0].video?.should be_true

      pmt.tracks[1].codec.should eq("aac")
      pmt.tracks[1].audio?.should be_true
      pmt.tracks[1].language.should eq("eng")

      pmt.tracks[2].codec.should eq("hevc")
      pmt.tracks[2].video?.should be_true

      pmt.tracks[3].codec.should eq("ac3")
      pmt.tracks[3].audio?.should be_true
      pmt.tracks[3].language.should eq("spa")

      pmt.tracks[4].codec.should eq("dvbsub")
      pmt.tracks[4].subtitle?.should be_true
      pmt.tracks[4].language.should eq("fra")

      pmt.tracks[5].codec.should eq("opus")
      pmt.tracks[5].audio?.should be_true
    end

    it "maps standard MPEG-TS stream types to codec names" do
      Kino::TS::StreamType.codec_name(0x02_u8).should eq("mpeg2video")
      Kino::TS::StreamType.codec_name(0x03_u8).should eq("mp3")
      Kino::TS::StreamType.codec_name(0x04_u8).should eq("mp3")
      Kino::TS::StreamType.codec_name(0x06_u8).should eq("private")
      Kino::TS::StreamType.codec_name(0x0F_u8).should eq("aac")
      Kino::TS::StreamType.codec_name(0x11_u8).should eq("aac_latm")
      Kino::TS::StreamType.codec_name(0x1B_u8).should eq("h264")
      Kino::TS::StreamType.codec_name(0x24_u8).should eq("hevc")
      Kino::TS::StreamType.codec_name(0x81_u8).should eq("ac3")
    end
  end

  describe "PES" do
    it "encodes and decodes 33-bit PTS/DTS timestamps accurately" do
      test_values = [
        0_i64,
        1_i64,
        90_000_i64,
        126_000_i64,
        0x00FF_FFFF_i64,
        0x1_0000_0000_i64,
        0x1_FFFF_FFFF_i64,
      ]

      test_values.each do |val|
        encoded = Kino::TS::PES.encode_timestamp(val, 0x20_u8)
        encoded.size.should eq(5)
        (encoded[0] & 0xF0_u8).should eq(0x20_u8)
        (encoded[0] & 0x01_u8).should eq(0x01_u8)
        (encoded[2] & 0x01_u8).should eq(0x01_u8)
        (encoded[4] & 0x01_u8).should eq(0x01_u8)
        Kino::TS::PES.decode_timestamp(encoded).should eq(val)
      end
    end

    it "builds and parses PES headers with PTS only and PTS+DTS" do
      payload = Bytes[0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84]

      # PTS only
      hdr1 = Kino::TS::PES.build_header(0xC0_u8, payload.size, pts: 180_000_i64)
      buf1 = IO::Memory.new
      buf1.write(hdr1)
      buf1.write(payload)
      parsed1 = Kino::TS::PES.parse(buf1.to_slice).not_nil!
      parsed1.stream_id.should eq(0xC0_u8)
      parsed1.pts.should eq(180_000_i64)
      parsed1.dts.should eq(180_000_i64)
      parsed1.payload.should eq(payload)

      # PTS + DTS (e.g. B-frame reordering)
      hdr2 = Kino::TS::PES.build_header(0xE0_u8, payload.size, pts: 270_000_i64, dts: 267_000_i64, unbounded: true)
      buf2 = IO::Memory.new
      buf2.write(hdr2)
      buf2.write(payload)
      parsed2 = Kino::TS::PES.parse(buf2.to_slice).not_nil!
      parsed2.stream_id.should eq(0xE0_u8)
      parsed2.pts.should eq(270_000_i64)
      parsed2.dts.should eq(267_000_i64)
      parsed2.payload.should eq(payload)
    end
  end

  describe "Writer -> Reader round-trip" do
    it "muxes and demuxes multi-track streams with large payloads, PTS/DTS, keyframes, and EOF flush" do
      io = IO::Memory.new
      writer = Kino::TS::Writer.new(io, pat_pmt_interval: 10)
      v_pid = writer.add_track(Kino::TS::StreamType::H264)
      a_pid = writer.add_track(Kino::TS::StreamType::AAC, language: "eng")

      video_frame_1 = Bytes.new(500) { |i| (i & 0xFF).to_u8 }
      video_frame_2 = Bytes.new(120) { |i| ((i + 7) & 0xFF).to_u8 }
      video_frame_3 = Bytes.new(183) { |i| ((i + 13) & 0xFF).to_u8 } # tests exact/1-byte stuffing edge cases
      audio_frame_1 = Bytes.new(64) { |i| ((i * 3) & 0xFF).to_u8 }
      audio_frame_2 = Bytes.new(250) { |i| ((i * 5) & 0xFF).to_u8 }

      writer.write_packet(v_pid, video_frame_1, pts: 90_000_i64, dts: 90_000_i64, keyframe: true)
      writer.write_packet(a_pid, audio_frame_1, pts: 90_000_i64)
      writer.write_packet(v_pid, video_frame_2, pts: 96_000_i64, dts: 93_000_i64, keyframe: false)
      writer.write_packet(a_pid, audio_frame_2, pts: 92_160_i64)
      writer.write_packet(v_pid, video_frame_3, pts: 99_000_i64, dts: 96_000_i64, keyframe: false)
      writer.flush

      (io.bytesize % 188).should eq(0)

      io.rewind
      reader = Kino::TS::Reader.new(io)
      reader.m2ts?.should be_false
      reader.packet_size.should eq(188)
      reader.tracks.size.should eq(2)
      reader.video_tracks.size.should eq(1)
      reader.audio_tracks.size.should eq(1)
      reader.first_video_track.not_nil!.pid.should eq(v_pid)
      reader.first_video_track.not_nil!.codec.should eq("h264")
      reader.first_audio_track.not_nil!.pid.should eq(a_pid)
      reader.first_audio_track.not_nil!.codec.should eq("aac")
      reader.first_audio_track.not_nil!.language.should eq("eng")

      packets = [] of Kino::TS::Packet
      reader.each_packet { |pkt| packets << pkt }

      video_pkts = packets.select { |p| p.pid == v_pid }
      audio_pkts = packets.select { |p| p.pid == a_pid }

      video_pkts.size.should eq(3)
      audio_pkts.size.should eq(2)

      video_pkts[0].data.should eq(video_frame_1)
      video_pkts[0].pts.should eq(90_000_i64)
      video_pkts[0].dts.should eq(90_000_i64)
      video_pkts[0].pts_seconds.should be_close(1.0, 1e-6)
      video_pkts[0].keyframe?.should be_true
      video_pkts[0].pcr.should eq(90_000_i64 * 300_i64)

      video_pkts[1].data.should eq(video_frame_2)
      video_pkts[1].pts.should eq(96_000_i64)
      video_pkts[1].dts.should eq(93_000_i64)
      video_pkts[1].keyframe?.should be_false

      video_pkts[2].data.should eq(video_frame_3)
      video_pkts[2].pts.should eq(99_000_i64)
      video_pkts[2].dts.should eq(96_000_i64)

      audio_pkts[0].data.should eq(audio_frame_1)
      audio_pkts[0].pts.should eq(90_000_i64)
      audio_pkts[1].data.should eq(audio_frame_2)
      audio_pkts[1].pts.should eq(92_160_i64)
    end

    it "auto-detects 192-byte M2TS streams with 4-byte timecode prefix" do
      ts_io = IO::Memory.new
      writer = Kino::TS::Writer.new(ts_io)
      v_pid = writer.add_track(Kino::TS::StreamType::H264)
      3.times do |i|
        writer.write_packet(v_pid, "frame-#{i}".to_slice, pts: (i * 3000).to_i64, keyframe: i == 0)
      end

      # Wrap each 188-byte TS packet with a 4-byte M2TS arrival timecode prefix
      m2ts_io = IO::Memory.new
      raw = ts_io.to_slice
      offset = 0
      idx = 0_u32
      while offset + 188 <= raw.size
        m2ts_io.write_bytes(idx, IO::ByteFormat::BigEndian)
        m2ts_io.write(raw[offset, 188])
        offset += 188
        idx += 1000_u32
      end

      m2ts_io.rewind
      reader = Kino::TS::Reader.new(m2ts_io)
      reader.m2ts?.should be_true
      reader.packet_size.should eq(192)
      reader.first_video_track.not_nil!.codec.should eq("h264")

      packets = [] of Kino::TS::Packet
      reader.each_packet { |p| packets << p }
      packets.size.should eq(3)
      packets.map { |p| String.new(p.data) }.should eq(["frame-0", "frame-1", "frame-2"])
    end

    it "works on non-seekable streaming IO" do
      io = IO::Memory.new
      writer = Kino::TS::Writer.new(io)
      a_pid = writer.add_track(Kino::TS::StreamType::MP3)
      5.times do |i|
        writer.write_packet(a_pid, "mp3-#{i}".to_slice, pts: (i * 2160).to_i64)
      end

      io.rewind
      stream = NonSeekableIO.new(io)
      reader = Kino::TS::Reader.new(stream)
      reader.seekable?.should be_false
      reader.seek(0.0).should be_false
      reader.first_audio_track.not_nil!.codec.should eq("mp3")

      packets = [] of Kino::TS::Packet
      reader.each_packet { |p| packets << p }
      packets.size.should eq(5)
      packets.last.pts.should eq(8640_i64)
    end

    it "seeks by PTS on seekable IO" do
      io = IO::Memory.new
      writer = Kino::TS::Writer.new(io)
      v_pid = writer.add_track(Kino::TS::StreamType::H264)

      # Write 5 seconds of 10 fps packets (pts 0.0s .. 4.9s)
      50.times do |i|
        pts = (i * 9_000).to_i64 # 0.1s per frame
        payload = Bytes.new(300, (i & 0xFF).to_u8)
        writer.write_packet(v_pid, payload, pts: pts, keyframe: (i % 10 == 0))
      end

      io.rewind
      reader = Kino::TS::Reader.new(io)
      reader.seekable?.should be_true

      reader.seek(2.5).should be_true
      pkt = reader.read_packet.not_nil!
      pkt.pts_seconds.should be_close(2.5, 0.25)

      reader.seek(0.0).should be_true
      first = reader.read_packet.not_nil!
      first.pts.should eq(0_i64)
    end
  end

  describe "M2TS (192-byte Blu-ray BDAV) muxing" do
    it "defaults to 188-byte MPEG-TS when m2ts is omitted" do
      io = IO::Memory.new
      writer = Kino::TS::Writer.new(io)
      writer.m2ts?.should be_false
      writer.packet_size.should eq(188)
    end

    it "muxes 192-byte M2TS packets with monotonic 30-bit 27 MHz TP_extra_header and round-trips through Reader" do
      io = IO::Memory.new
      writer = Kino::TS::Writer.new(io, pat_pmt_interval: 10, m2ts: true)
      writer.m2ts?.should be_true
      writer.packet_size.should eq(192)

      v_pid = writer.add_track(Kino::TS::StreamType::H264)
      a_pid = writer.add_track(Kino::TS::StreamType::AAC, language: "eng")

      video_frame_1 = Bytes.new(500) { |i| (i & 0xFF).to_u8 }
      video_frame_2 = Bytes.new(120) { |i| ((i + 7) & 0xFF).to_u8 }
      video_frame_3 = Bytes.new(183) { |i| ((i + 13) & 0xFF).to_u8 }
      audio_frame_1 = Bytes.new(64) { |i| ((i * 3) & 0xFF).to_u8 }
      audio_frame_2 = Bytes.new(250) { |i| ((i * 5) & 0xFF).to_u8 }

      writer.write_packet(v_pid, video_frame_1, pts: 90_000_i64, dts: 90_000_i64, keyframe: true)
      writer.write_packet(a_pid, audio_frame_1, pts: 90_000_i64)
      writer.write_packet(v_pid, video_frame_2, pts: 96_000_i64, dts: 93_000_i64, keyframe: false)
      writer.write_packet(a_pid, audio_frame_2, pts: 92_160_i64)
      writer.write_packet(v_pid, video_frame_3, pts: 99_000_i64, dts: 96_000_i64, keyframe: false)
      writer.flush

      raw = io.to_slice
      (raw.size % 192).should eq(0)
      packet_count = raw.size // 192
      packet_count.should eq(writer.packets_written)
      packet_count.should be > 5

      prev_ts : UInt32? = nil
      packet_count.times do |k|
        base = k * 192
        raw[base + 4].should eq(0x47_u8)

        tp_extra = IO::ByteFormat::BigEndian.decode(UInt32, raw[base, 4])
        # Top 2 bits: copy_permission_indicator must be 0
        (tp_extra >> 30).should eq(0_u32)

        arrival_ts = tp_extra & 0x3FFF_FFFF_u32
        if prev = prev_ts
          arrival_ts.should be > prev
        end
        prev_ts = arrival_ts
      end

      # Round-trip through Kino::TS::Reader
      io.rewind
      reader = Kino::TS::Reader.new(io)
      reader.m2ts?.should be_true
      reader.packet_size.should eq(192)
      reader.tracks.size.should eq(2)
      reader.first_video_track.not_nil!.pid.should eq(v_pid)
      reader.first_video_track.not_nil!.codec.should eq("h264")
      reader.first_audio_track.not_nil!.pid.should eq(a_pid)
      reader.first_audio_track.not_nil!.codec.should eq("aac")
      reader.first_audio_track.not_nil!.language.should eq("eng")

      packets = [] of Kino::TS::Packet
      reader.each_packet { |pkt| packets << pkt }

      video_pkts = packets.select { |p| p.pid == v_pid }
      audio_pkts = packets.select { |p| p.pid == a_pid }

      video_pkts.size.should eq(3)
      audio_pkts.size.should eq(2)

      video_pkts[0].data.should eq(video_frame_1)
      video_pkts[0].pts.should eq(90_000_i64)
      video_pkts[0].dts.should eq(90_000_i64)
      video_pkts[0].keyframe?.should be_true
      video_pkts[0].pcr.should eq(90_000_i64 * 300_i64)

      video_pkts[1].data.should eq(video_frame_2)
      video_pkts[1].pts.should eq(96_000_i64)
      video_pkts[1].dts.should eq(93_000_i64)
      video_pkts[1].keyframe?.should be_false

      video_pkts[2].data.should eq(video_frame_3)
      video_pkts[2].pts.should eq(99_000_i64)
      video_pkts[2].dts.should eq(96_000_i64)

      audio_pkts[0].data.should eq(audio_frame_1)
      audio_pkts[0].pts.should eq(90_000_i64)
      audio_pkts[1].data.should eq(audio_frame_2)
      audio_pkts[1].pts.should eq(92_160_i64)
    end

    it "wraps 30-bit arrival timestamp cleanly past 2^30 ticks while keeping copy_permission_indicator = 0" do
      io = IO::Memory.new
      writer = Kino::TS::Writer.new(io, m2ts: true)
      v_pid = writer.add_track(Kino::TS::StreamType::H264)

      # 39s = 3_510_000 * 300 = 1_053_000_000 (< 2^30 = 1_073_741_824)
      # 41s = 3_690_000 * 300 = 1_107_000_000 (> 2^30, wraps modulo 2^30)
      writer.write_packet(v_pid, "before-wrap".to_slice, pts: 3_510_000_i64, keyframe: true)
      writer.write_packet(v_pid, "after-wrap".to_slice, pts: 3_690_000_i64)
      writer.flush

      raw = io.to_slice
      (raw.size % 192).should eq(0)
      (raw.size // 192).times do |k|
        raw[k * 192 + 4].should eq(0x47_u8)
        tp_extra = IO::ByteFormat::BigEndian.decode(UInt32, raw[k * 192, 4])
        (tp_extra >> 30).should eq(0_u32)
      end

      last_hdr = IO::ByteFormat::BigEndian.decode(UInt32, raw[raw.size - 192, 4])
      last_hdr.should eq((3_690_000_i64 * 300_i64 & 0x3FFF_FFFF_i64).to_u32)

      io.rewind
      reader = Kino::TS::Reader.new(io)
      reader.m2ts?.should be_true
      packets = [] of Kino::TS::Packet
      reader.each_packet { |p| packets << p }
      packets.map { |p| String.new(p.data) }.should eq(["before-wrap", "after-wrap"])
    end

    it "detects M2TS even when TP_extra_header contains 0x47 bytes" do
      io = IO::Memory.new
      writer = Kino::TS::Writer.new(io, m2ts: true)
      v_pid = writer.add_track(Kino::TS::StreamType::H264)

      # 15_520 * 300 = 4_656_000 = 0x0047_0B80 -> byte 1 of TP_extra_header is 0x47
      3.times do |i|
        writer.write_packet(v_pid, "pkt-#{i}".to_slice, pts: 15_520_i64 + i.to_i64, keyframe: i == 0)
      end
      writer.flush

      raw = io.to_slice
      raw[1].should eq(0x47_u8)
      raw[4].should eq(0x47_u8)

      io.rewind
      reader = Kino::TS::Reader.new(io)
      reader.m2ts?.should be_true
      reader.packet_size.should eq(192)
      packets = [] of Kino::TS::Packet
      reader.each_packet { |p| packets << p }
      packets.map { |p| String.new(p.data) }.should eq(["pkt-0", "pkt-1", "pkt-2"])
    end
  end

  describe "FFmpeg / FFprobe integration" do
    ffmpeg = Process.find_executable("ffmpeg")
    ffprobe = Process.find_executable("ffprobe")

    it "demuxes a real H.264 + AAC .ts file generated by ffmpeg and remuxes a valid .ts readable by ffprobe" do
      next unless ffmpeg && ffprobe

      tmp_dir = File.tempname("kino_ts_spec")
      Dir.mkdir_p(tmp_dir)
      begin
        src_ts = File.join(tmp_dir, "source.ts")
        remux_ts = File.join(tmp_dir, "remux.ts")

        status = Process.run(
          ffmpeg,
          [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc=duration=2:size=160x120:rate=25",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=2:sample_rate=48000",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", "25", "-bf", "0",
            "-c:a", "aac", "-b:a", "64k",
            "-f", "mpegts", src_ts,
          ]
        )
        status.success?.should be_true

        # 1. Demux with Kino::TS::Reader
        video_packets = [] of Kino::TS::Packet
        audio_packets = [] of Kino::TS::Packet

        File.open(src_ts, "rb") do |file|
          reader = Kino::TS::Reader.new(file)
          reader.m2ts?.should be_false
          reader.video_tracks.size.should eq(1)
          reader.audio_tracks.size.should eq(1)

          v_track = reader.first_video_track.not_nil!
          a_track = reader.first_audio_track.not_nil!
          v_track.codec.should eq("h264")
          a_track.codec.should eq("aac")

          reader.each_packet do |pkt|
            if pkt.pid == v_track.pid
              video_packets << pkt
            elsif pkt.pid == a_track.pid
              audio_packets << pkt
            end
          end

          # Verify seeking on the real ffmpeg-generated TS file
          mid_pts_sec = video_packets[video_packets.size // 2].pts_seconds
          reader.seek(mid_pts_sec).should be_true
          sought = reader.read_packet.not_nil!
          sought.pts_seconds.should be_close(mid_pts_sec, 0.5)
        end

        video_packets.size.should be >= 40
        # MPEG-TS muxers typically pack multiple AAC ADTS frames per PES packet
        audio_packets.size.should be >= 4
        audio_packets.sum(&.data.size).should be >= 8_000

        # Verify H.264 Annex-B start code and ADTS syncword in extracted payloads
        first_v = video_packets.first
        first_v.has_pts?.should be_true
        (first_v.data[0] == 0x00_u8 && first_v.data[1] == 0x00_u8 && (first_v.data[2] == 0x01_u8 || (first_v.data[2] == 0x00_u8 && first_v.data[3] == 0x01_u8))).should be_true

        first_a = audio_packets.first
        first_a.has_pts?.should be_true
        # AAC ADTS syncword is 0xFFF (12 bits)
        first_a.data[0].should eq(0xFF_u8)
        (first_a.data[1] & 0xF0_u8).should eq(0xF0_u8)

        # 2. Remux with Kino::TS::Writer
        File.open(remux_ts, "wb") do |out_io|
          writer = Kino::TS::Writer.new(out_io)
          out_v_pid = writer.add_track(Kino::TS::StreamType::H264)
          out_a_pid = writer.add_track(Kino::TS::StreamType::AAC, language: "eng")

          # Interleave by DTS
          all_packets = (video_packets + audio_packets).sort_by(&.dts)
          all_packets.each do |pkt|
            target_pid = pkt.codec == "h264" ? out_v_pid : out_a_pid
            writer.write_packet(
              target_pid,
              pkt.data,
              pts: pkt.pts,
              dts: pkt.dts,
              keyframe: pkt.keyframe?,
            )
          end
          writer.flush
        end

        # 3. Verify remuxed file with ffprobe
        stdout = IO::Memory.new
        stderr = IO::Memory.new
        probe = Process.run(
          ffprobe,
          ["-v", "error", "-print_format", "json", "-show_format", "-show_streams", remux_ts],
          output: stdout,
          error: stderr,
        )
        probe.success?.should be_true, "ffprobe failed: #{stderr}"

        json = JSON.parse(stdout.to_s)
        json["format"]["format_name"].as_s.should eq("mpegts")

        streams = json["streams"].as_a
        streams.size.should eq(2)

        codecs = streams.map { |s| s["codec_name"].as_s }.sort
        codecs.should eq(["aac", "h264"])

        video_stream = streams.find { |s| s["codec_type"].as_s == "video" }.not_nil!
        video_stream["width"].as_i.should eq(160)
        video_stream["height"].as_i.should eq(120)

        audio_stream = streams.find { |s| s["codec_type"].as_s == "audio" }.not_nil!
        audio_stream["sample_rate"].as_s.should eq("48000")
      ensure
        FileUtils.rm_rf(tmp_dir)
      end
    end

    it "muxes a valid 192-byte .m2ts file readable by Kino::TS::Reader, ffprobe, and ffmpeg" do
      next unless ffprobe && ffmpeg

      tmp_dir = File.tempname("kino_m2ts_spec")
      Dir.mkdir_p(tmp_dir)
      begin
        src_ts = File.join(tmp_dir, "source.ts")
        remux_m2ts = File.join(tmp_dir, "remux.m2ts")

        status = Process.run(
          ffmpeg,
          [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc=duration=2:size=160x120:rate=25",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=2:sample_rate=48000",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", "25", "-bf", "0",
            "-c:a", "aac", "-b:a", "64k",
            "-f", "mpegts", src_ts,
          ]
        )
        status.success?.should be_true

        # 1. Demux source packets with Kino::TS::Reader
        video_packets = [] of Kino::TS::Packet
        audio_packets = [] of Kino::TS::Packet

        File.open(src_ts, "rb") do |file|
          reader = Kino::TS::Reader.new(file)
          v_track = reader.first_video_track.not_nil!
          a_track = reader.first_audio_track.not_nil!

          reader.each_packet do |pkt|
            if pkt.pid == v_track.pid
              video_packets << pkt
            elsif pkt.pid == a_track.pid
              audio_packets << pkt
            end
          end
        end

        # 2. Remux to 192-byte M2TS with Kino::TS::Writer(m2ts: true)
        File.open(remux_m2ts, "wb") do |out_io|
          writer = Kino::TS::Writer.new(out_io, m2ts: true)
          writer.m2ts?.should be_true
          out_v_pid = writer.add_track(Kino::TS::StreamType::H264)
          out_a_pid = writer.add_track(Kino::TS::StreamType::AAC, language: "eng")

          all_packets = (video_packets + audio_packets).sort_by(&.dts)
          all_packets.each do |pkt|
            target_pid = pkt.codec == "h264" ? out_v_pid : out_a_pid
            writer.write_packet(
              target_pid,
              pkt.data,
              pts: pkt.pts,
              dts: pkt.dts,
              keyframe: pkt.keyframe?,
            )
          end
          writer.flush
        end

        # 3. Verify 192-byte framing and sync byte at 4 + 192 * k
        raw = File.read(remux_m2ts).to_slice
        (raw.size % 192).should eq(0)
        (raw.size // 192).times do |k|
          raw[4 + 192 * k].should eq(0x47_u8)
          tp_extra = IO::ByteFormat::BigEndian.decode(UInt32, raw[192 * k, 4])
          (tp_extra >> 30).should eq(0_u32)
        end

        # 4. Round-trip through Kino::TS::Reader
        File.open(remux_m2ts, "rb") do |file|
          reader = Kino::TS::Reader.new(file)
          reader.m2ts?.should be_true
          reader.packet_size.should eq(192)
          reader.video_tracks.size.should eq(1)
          reader.audio_tracks.size.should eq(1)

          rt_video = [] of Kino::TS::Packet
          rt_audio = [] of Kino::TS::Packet
          v_pid = reader.first_video_track.not_nil!.pid
          a_pid = reader.first_audio_track.not_nil!.pid

          reader.each_packet do |pkt|
            if pkt.pid == v_pid
              rt_video << pkt
            elsif pkt.pid == a_pid
              rt_audio << pkt
            end
          end

          rt_video.size.should eq(video_packets.size)
          rt_audio.size.should eq(audio_packets.size)
          rt_video.first.data.should eq(video_packets.first.data)
          rt_audio.first.data.should eq(audio_packets.first.data)
        end

        # 5. Probe with ffprobe
        stdout = IO::Memory.new
        stderr = IO::Memory.new
        probe = Process.run(
          ffprobe,
          ["-v", "error", "-print_format", "json", "-show_format", "-show_streams", remux_m2ts],
          output: stdout,
          error: stderr,
        )
        probe.success?.should be_true, "ffprobe failed: #{stderr}"

        json = JSON.parse(stdout.to_s)
        json["format"]["format_name"].as_s.should eq("mpegts")

        streams = json["streams"].as_a
        streams.size.should eq(2)
        streams.map { |s| s["codec_name"].as_s }.sort.should eq(["aac", "h264"])

        video_stream = streams.find { |s| s["codec_type"].as_s == "video" }.not_nil!
        video_stream["width"].as_i.should eq(160)
        video_stream["height"].as_i.should eq(120)

        audio_stream = streams.find { |s| s["codec_type"].as_s == "audio" }.not_nil!
        audio_stream["sample_rate"].as_s.should eq("48000")

        # 6. Demux & decode cleanly with ffmpeg -v error -i <remux_m2ts> -f null -
        dec_stderr = IO::Memory.new
        decode = Process.run(
          ffmpeg,
          ["-v", "error", "-i", remux_m2ts, "-f", "null", "-"],
          error: dec_stderr,
        )
        decode.success?.should be_true, "ffmpeg decode failed: #{dec_stderr}"
        dec_stderr.to_s.should be_empty
      ensure
        FileUtils.rm_rf(tmp_dir)
      end
    end
  end

  describe "TrueHD stream type and registration descriptor" do
    it "recognizes BDMV TrueHD stream_type 0x83 as audio codec truehd" do
      io = IO::Memory.new
      writer = Kino::TS::Writer.new(io)
      pid = writer.add_track(Kino::TS::StreamType::TRUEHD)
      payload = Bytes[0x00, 0x10, 0x00, 0x00, 0xF8, 0x72, 0x6F, 0xBA]
      writer.write_packet(pid, payload, pts: 0_i64)
      writer.flush

      io.rewind
      reader = Kino::TS::Reader.new(io)
      reader.audio_tracks.size.should eq(1)
      track = reader.first_audio_track.not_nil!
      track.stream_type.should eq(Kino::TS::StreamType::TRUEHD)
      track.codec.should eq("truehd")
      track.media_type.should eq(Kino::TS::MediaType::Audio)
      pkt = reader.read_packet.not_nil!
      pkt.data.should eq(payload)
    end

    it "recognizes PRIVATE_DATA with 'mlpa' registration descriptor as truehd" do
      desc = Kino::TS::Descriptor.new(Kino::TS::DescriptorTag::REGISTRATION, "mlpa".to_slice)
      track = Kino::TS::Track.new(
        pid: 0x0100_u16,
        stream_type: Kino::TS::StreamType::PRIVATE_DATA,
        codec: "private",
        media_type: Kino::TS::MediaType::Data,
        descriptors: [desc],
      )
      pmt_bytes = Kino::TS::PSI.encode_pmt(1_u16, 0x0100_u16, [track])
      pmt = Kino::TS::PSI.parse_pmt(pmt_bytes)
      pmt.tracks.size.should eq(1)
      pmt.tracks.first.codec.should eq("truehd")
      pmt.tracks.first.media_type.should eq(Kino::TS::MediaType::Audio)
    end
  end

  describe "Writer.open" do
    it "flushes on normal completion, returns the block value, and produces readable TS output" do
      io = IO::Memory.new
      result = Kino::TS::Writer.open(io) do |writer|
        pid = writer.add_track(Kino::TS::StreamType::H264)
        writer.write_packet(pid, Bytes[0x00, 0x00, 0x00, 0x01, 0x65, 0x88], pts: 90_000_i64, keyframe: true)
        :ts_ok
      end
      result.should eq(:ts_ok)
      (io.bytesize % 188).should eq(0)

      io.rewind
      reader = Kino::TS::Reader.new(io)
      pkt = reader.read_packet.not_nil!
      pkt.data.should eq(Bytes[0x00, 0x00, 0x00, 0x01, 0x65, 0x88])
    end
  end
end
