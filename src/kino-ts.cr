module Kino::TS
  class Error < Exception
  end

  def self.crc32(data : Bytes) : UInt32
    CRC32.checksum(data)
  end
end

require "./kino-ts/constants"
require "./kino-ts/crc32"
require "./kino-ts/types"
require "./kino-ts/psi"
require "./kino-ts/pes"
require "./kino-ts/reader"
require "./kino-ts/writer"
