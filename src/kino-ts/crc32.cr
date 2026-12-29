module Kino::TS
  # ISO/IEC 13818-1 CRC-32/MPEG-2 implementation.
  #
  # Uses generator polynomial `0x04C11DB7`, MSB-first (non-reflected),
  # initial register value `0xFFFFFFFF`, and final XOR `0x00000000`.
  module CRC32
    POLYNOMIAL = 0x04C1_1DB7_u32
    INITIAL    = 0xFFFF_FFFF_u32

    TABLE = StaticArray(UInt32, 256).new do |index|
      reg = index.to_u32 << 24
      8.times do
        if (reg & 0x8000_0000_u32) != 0
          reg = (reg << 1) ^ POLYNOMIAL
        else
          reg <<= 1
        end
      end
      reg
    end

    def self.checksum(data : Bytes) : UInt32
      update(INITIAL, data)
    end

    def self.update(crc : UInt32, data : Bytes) : UInt32
      value = crc
      data.each do |byte|
        table_index = ((value >> 24) ^ byte.to_u32) & 0xFF_u32
        value = (value << 8) ^ TABLE[table_index]
      end
      value
    end
  end
end
