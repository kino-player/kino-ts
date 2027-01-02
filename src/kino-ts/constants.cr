module Kino::TS
  PACKET_SIZE         =               188
  M2TS_PACKET_SIZE    =               192
  SYNC_BYTE           =           0x47_u8
  PAT_PID             =        0x0000_u16
  NULL_PID            =        0x1FFF_u16
  CLOCK_RATE          =        90_000_i64
  PCR_CLOCK_RATE      =    27_000_000_i64
  PTS_MASK            = 0x1_FFFF_FFFF_i64
  M2TS_TIMESTAMP_MASK =   0x3FFF_FFFF_i64
  NO_PTS              =            -1_i64

  module TableID
    PAT = 0x00_u8
    PMT = 0x02_u8
  end

  module StreamType
    MPEG1_VIDEO  = 0x01_u8
    MPEG2_VIDEO  = 0x02_u8
    MPEG1_AUDIO  = 0x03_u8
    MPEG2_AUDIO  = 0x04_u8
    MP3          = MPEG1_AUDIO
    PRIVATE_DATA = 0x06_u8
    AAC          = 0x0F_u8
    MPEG4_VIDEO  = 0x10_u8
    AAC_LATM     = 0x11_u8
    H264         = 0x1B_u8
    HEVC         = 0x24_u8
    CAVS         = 0x42_u8
    AC3          = 0x81_u8
    DTS          = 0x82_u8
    TRUEHD       = 0x83_u8
    EAC3_BDMV    = 0x84_u8
    DTS_HD_HRA   = 0x85_u8
    SCTE35       = 0x86_u8
    EAC3         = 0x87_u8
    PGS          = 0x90_u8
    DIRAC        = 0xD1_u8
    VC1          = 0xEA_u8

    def self.codec_name(stream_type : UInt8) : String
      case stream_type
      when MPEG1_VIDEO  then "mpeg1video"
      when MPEG2_VIDEO  then "mpeg2video"
      when MPEG1_AUDIO  then "mp3"
      when MPEG2_AUDIO  then "mp3"
      when PRIVATE_DATA then "private"
      when AAC          then "aac"
      when MPEG4_VIDEO  then "mpeg4"
      when AAC_LATM     then "aac_latm"
      when H264         then "h264"
      when HEVC         then "hevc"
      when CAVS         then "cavs"
      when AC3          then "ac3"
      when DTS          then "dts"
      when TRUEHD       then "truehd"
      when EAC3_BDMV    then "eac3"
      when DTS_HD_HRA   then "dts"
      when SCTE35       then "scte35"
      when EAC3         then "eac3"
      when PGS          then "pgs"
      when DIRAC        then "dirac"
      when VC1          then "vc1"
      else                   "unknown"
      end
    end

    def self.media_type(stream_type : UInt8) : MediaType
      case stream_type
      when MPEG1_VIDEO, MPEG2_VIDEO, MPEG4_VIDEO, H264, HEVC, CAVS, DIRAC, VC1
        MediaType::Video
      when MPEG1_AUDIO, MPEG2_AUDIO, AAC, AAC_LATM, AC3, DTS, TRUEHD, EAC3_BDMV, DTS_HD_HRA, EAC3
        MediaType::Audio
      when PGS
        MediaType::Subtitle
      else
        MediaType::Data
      end
    end

    def self.default_stream_id(stream_type : UInt8) : UInt8
      case stream_type
      when MPEG1_VIDEO, MPEG2_VIDEO, MPEG4_VIDEO, H264, HEVC, CAVS, DIRAC, VC1
        0xE0_u8
      when MPEG1_AUDIO, MPEG2_AUDIO, AAC, AAC_LATM
        0xC0_u8
      else
        0xBD_u8
      end
    end
  end

  module DescriptorTag
    REGISTRATION = 0x05_u8
    ISO_639_LANG = 0x0A_u8
    TELETEXT     = 0x56_u8
    DVB_SUBTITLE = 0x59_u8
    AC3          = 0x6A_u8
    EAC3         = 0x7A_u8
    DTS          = 0x7B_u8
  end
end
