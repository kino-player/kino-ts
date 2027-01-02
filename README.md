# kino-ts

Pure-Crystal MPEG-TS (ISO/IEC 13818-1) container demuxer and muxer operating on any Crystal `IO`.

- **Demux (`Kino::TS::Reader`):** Syncs on 188-byte MPEG-TS and 192-byte M2TS (Blu-ray) streams, parses PAT/PMT PSI tables with CRC-32/MPEG-2 validation and descriptors (including ISO 639 language and DVB/AC-3 descriptors), reassembles PES packets with 33-bit PTS/DTS timestamps, and supports PTS-based seeking on seekable `IO`s.
- **Mux (`Kino::TS::Writer`):** Writes valid 188-byte MPEG-TS and 192-byte M2TS (Blu-ray BDAV, `m2ts: true`) streams with periodic PAT/PMT tables (CRC-32/MPEG-2), PES packetization with 33-bit PTS/DTS, continuity counters, adaptation field stuffing, `random_access_indicator` on keyframes, and PCR insertion on the PCR PID.

## Usage

```crystal
require "kino-ts"

io = IO::Memory.new

# Mux elementary streams into MPEG-TS
writer = Kino::TS::Writer.new(io)
video_pid = writer.add_track(Kino::TS::StreamType::H264)
audio_pid = writer.add_track(Kino::TS::StreamType::AAC, language: "eng")

writer.write_packet(video_pid, annex_b_frame, pts: 90_000_i64, dts: 90_000_i64, keyframe: true)
writer.write_packet(audio_pid, adts_frame, pts: 90_000_i64)
writer.flush

# Demux MPEG-TS from any IO
io.rewind
reader = Kino::TS::Reader.new(io)
reader.tracks.each do |track|
  puts "PID=0x#{track.pid.to_s(16)} codec=#{track.codec} type=#{track.media_type} lang=#{track.language}"
end

reader.each_packet do |packet|
  # process packet.pid, packet.codec, packet.data, packet.pts_seconds, packet.dts_seconds, packet.keyframe?
end
```
