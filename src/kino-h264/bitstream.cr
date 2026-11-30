module Kino::H264
  # Raised when H.264 encoding fails or receives invalid input.
  class Error < Exception
  end

  # Bit-level writer for H.264 RBSP streams with Exp-Golomb coding and
  # automatic NAL emulation prevention (`00 00 00..03` -> `00 00 03 00..03`).
  class BitWriter
    @buffer : Array(UInt8)
    @cur_byte = 0_u32
    @bit_count = 0

    def initialize(initial_capacity : Int32 = 4096)
      @buffer = Array(UInt8).new(initial_capacity)
    end

    def clear : Nil
      @buffer.clear
      @cur_byte = 0_u32
      @bit_count = 0
    end

    @[AlwaysInline]
    def write_bit(bit : Int32) : Nil
      @cur_byte = (@cur_byte << 1) | (bit.to_u32 & 1_u32)
      @bit_count += 1
      if @bit_count == 8
        @buffer << @cur_byte.to_u8
        @cur_byte = 0_u32
        @bit_count = 0
      end
    end

    @[AlwaysInline]
    def write_bits(value : UInt32, count : Int32) : Nil
      return if count <= 0
      remaining = count
      while remaining > 0
        space = 8 - @bit_count
        if remaining >= space
          shift = remaining - space
          mask = (1_u32 << space) - 1_u32
          @cur_byte = (@cur_byte << space) | ((value >> shift) & mask)
          @buffer << @cur_byte.to_u8
          @cur_byte = 0_u32
          @bit_count = 0
          remaining -= space
        else
          mask = (1_u32 << remaining) - 1_u32
          @cur_byte = (@cur_byte << remaining) | (value & mask)
          @bit_count += remaining
          remaining = 0
        end
      end
    end

    # Unsigned Exp-Golomb code `ue(v)` (ITU-T H.264 Section 9.1).
    @[AlwaysInline]
    def write_ue(value : Int32) : Nil
      v = (value + 1).to_u32
      bits = 32 - v.leading_zeros_count
      zeros = bits - 1
      write_bits(0_u32, zeros) if zeros > 0
      write_bits(v, bits)
    end

    # Signed Exp-Golomb code `se(v)` (ITU-T H.264 Section 9.1.1).
    @[AlwaysInline]
    def write_se(value : Int32) : Nil
      code_num = value <= 0 ? (-2 * value) : (2 * value - 1)
      write_ue(code_num)
    end

    # Appends `rbsp_trailing_bits()` (`1` followed by `0`s to byte boundary).
    def rbsp_trailing_bits : Nil
      write_bit(1)
      if @bit_count > 0
        write_bits(0_u32, 8 - @bit_count)
      end
    end

    # Builds a complete NAL unit (without Annex-B start code) with header byte
    # and RBSP emulation prevention bytes inserted.
    def to_nal(nal_ref_idc : UInt8, nal_unit_type : UInt8) : Bytes
      out_buf = Array(UInt8).new(@buffer.size + 16)
      out_buf << (((nal_ref_idc & 0x03_u8) << 5) | (nal_unit_type & 0x1F_u8))
      zeros = 0
      @buffer.each do |byte|
        if zeros == 2 && byte <= 0x03_u8
          out_buf << 0x03_u8
          zeros = 0
        end
        out_buf << byte
        zeros = byte == 0_u8 ? (zeros + 1) : 0
      end
      Bytes.new(out_buf.to_unsafe, out_buf.size).dup
    end
  end
end
