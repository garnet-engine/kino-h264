module Kino::H264
  # MSB-first bit reader for H.264 RBSP streams with NAL emulation-prevention
  # byte removal (`00 00 03` -> `00 00`), Exp-Golomb decoding (`ue(v)`, `se(v)`,
  # `te(v)`), and exact `more_rbsp_data()` tracking.
  class BitReader
    @data : Bytes
    @bit_pos : Int32 = 0
    @total_bits : Int32
    @rbsp_stop_bit_pos : Int32

    def initialize(rbsp : Bytes)
      @data = rbsp
      @total_bits = rbsp.size * 8
      @rbsp_stop_bit_pos = find_rbsp_stop_bit(rbsp)
    end

    # Strips H.264 emulation-prevention bytes (`0x00 0x00 0x03` -> `0x00 0x00`)
    # from a NAL unit payload (after the 1-byte NAL header) and returns a new
    # `BitReader` over the resulting RBSP.
    def self.from_nal_payload(payload : Bytes) : BitReader
      new(strip_epb(payload))
    end

    # Removes `0x03` emulation-prevention bytes following two `0x00` bytes.
    def self.strip_epb(payload : Bytes) : Bytes
      buf = Bytes.new(payload.size)
      src = payload.to_unsafe
      dst = buf.to_unsafe
      out_len = 0
      zeros = 0
      idx = 0
      size = payload.size
      while idx < size
        byte = src[idx]
        if zeros >= 2 && byte == 0x03_u8
          zeros = 0
          idx += 1
          next
        end
        dst[out_len] = byte
        out_len += 1
        zeros = byte == 0_u8 ? (zeros + 1) : 0
        idx += 1
      end
      buf[0, out_len]
    end

    getter bit_pos : Int32

    @[AlwaysInline]
    def bits_left : Int32
      @total_bits - @bit_pos
    end

    @[AlwaysInline]
    def more_rbsp_data? : Bool
      @bit_pos < @rbsp_stop_bit_pos
    end

    @[AlwaysInline]
    def read_bit : Int32
      raise Error.new("Unexpected end of H.264 bitstream") if @bit_pos >= @total_bits
      byte = @data.to_unsafe[@bit_pos >> 3]
      bit = ((byte >> (7 - (@bit_pos & 7))) & 1_u8).to_i32
      @bit_pos += 1
      bit
    end

    @[AlwaysInline]
    def read_flag : Bool
      read_bit != 0
    end

    def read_bits(count : Int32) : UInt32
      return 0_u32 if count <= 0
      raise Error.new("Unexpected end of H.264 bitstream") if @bit_pos + count > @total_bits
      value = 0_u32
      remaining = count
      ptr = @data.to_unsafe
      while remaining > 0
        byte_idx = @bit_pos >> 3
        bit_off = @bit_pos & 7
        avail = 8 - bit_off
        take = remaining < avail ? remaining : avail
        shift = avail - take
        mask = (1_u32 << take) - 1_u32
        bits = (ptr[byte_idx].to_u32 >> shift) & mask
        value = (value << take) | bits
        @bit_pos += take
        remaining -= take
      end
      value
    end

    # Peeks up to 24 bits without advancing the bit cursor; zero-pads past EOF.
    @[AlwaysInline]
    def peek_bits(count : Int32) : UInt32
      return 0_u32 if count <= 0
      byte_idx = @bit_pos >> 3
      bit_off = @bit_pos & 7
      size = @data.size
      ptr = @data.to_unsafe

      b0 = byte_idx < size ? ptr[byte_idx].to_u32 : 0_u32
      b1 = byte_idx + 1 < size ? ptr[byte_idx + 1].to_u32 : 0_u32
      b2 = byte_idx + 2 < size ? ptr[byte_idx + 2].to_u32 : 0_u32
      b3 = byte_idx + 3 < size ? ptr[byte_idx + 3].to_u32 : 0_u32

      word = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
      (word << bit_off) >> (32 - count)
    end

    @[AlwaysInline]
    def skip_bits(count : Int32) : Nil
      @bit_pos += count
      raise Error.new("Unexpected end of H.264 bitstream") if @bit_pos > @total_bits
    end

    # Unsigned Exp-Golomb code `ue(v)` (ITU-T H.264 Section 9.1).
    def read_ue : Int32
      leading_zeros = 0
      while read_bit == 0
        leading_zeros += 1
        raise Error.new("Invalid Exp-Golomb code") if leading_zeros > 31
      end
      return 0 if leading_zeros == 0
      suffix = read_bits(leading_zeros)
      ((1_u32 << leading_zeros) - 1_u32 + suffix).to_i32
    end

    # Signed Exp-Golomb code `se(v)` (ITU-T H.264 Section 9.1.1).
    @[AlwaysInline]
    def read_se : Int32
      code = read_ue
      return 0 if code == 0
      if (code & 1) != 0
        (code + 1) >> 1
      else
        -(code >> 1)
      end
    end

    # Truncated Exp-Golomb code `te(v)` (ITU-T H.264 Section 9.1).
    @[AlwaysInline]
    def read_te(max_val : Int32) : Int32
      return 0 if max_val <= 0
      return 1 - read_bit if max_val == 1
      read_ue
    end

    # Aligns cursor to the next byte boundary.
    @[AlwaysInline]
    def byte_align : Nil
      rem = @bit_pos & 7
      @bit_pos += (8 - rem) if rem != 0
    end

    # Reads one byte from a byte-aligned cursor.
    @[AlwaysInline]
    def read_aligned_byte : UInt8
      byte_idx = @bit_pos >> 3
      raise Error.new("Unexpected end of H.264 bitstream") if byte_idx >= @data.size
      @bit_pos += 8
      @data.to_unsafe[byte_idx]
    end

    private def find_rbsp_stop_bit(rbsp : Bytes) : Int32
      last = rbsp.size - 1
      while last >= 0 && rbsp[last] == 0_u8
        last -= 1
      end
      return 0 if last < 0
      tz = rbsp[last].trailing_zeros_count
      last * 8 + (7 - tz)
    end
  end
end
