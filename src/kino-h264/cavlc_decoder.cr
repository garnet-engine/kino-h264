module Kino::H264
  module CAVLC
    # ITU-T H.264 Table 9-4: codeNum (0..47) -> coded_block_pattern for Intra_4x4 macroblocks.
    INTRA_CODE_TO_CBP = StaticArray[
      47, 31, 15, 0, 23, 27, 29, 30, 7, 11, 13, 14, 39, 43, 45, 46,
      16, 3, 5, 10, 12, 19, 21, 26, 28, 35, 37, 42, 44, 1, 2, 4,
      8, 17, 18, 20, 24, 6, 9, 22, 25, 32, 33, 34, 36, 40, 38, 41,
    ]

    # Two-level lookup table (8-bit primary + 8-bit overflow subtables) for fast
    # O(1) VLC decoding directly constructed from the exact H.264 VLC tables.
    class VlcTable
      private PRIMARY_BITS = 8
      private PRIMARY_SIZE = 1 << PRIMARY_BITS

      # Positive entry: `(symbol << 8) | length`
      # Negative entry: `-(subtable_index + 1)`
      # Zero entry: invalid code
      @primary : Slice(Int32)
      @subtables : Array(Slice(Int32))

      def initialize
        @primary = Slice(Int32).new(PRIMARY_SIZE, 0)
        @subtables = [] of Slice(Int32)
      end

      def add(code : UInt16, length : UInt8, symbol : Int32) : Nil
        return if length == 0
        len = length.to_i32
        if len <= PRIMARY_BITS
          shift = PRIMARY_BITS - len
          start = code.to_i32 << shift
          span = 1 << shift
          packed = (symbol << 8) | len
          span.times { |idx| @primary[start + idx] = packed }
        else
          sub_len = len - PRIMARY_BITS
          prefix = code.to_i32 >> sub_len
          sub = ensure_subtable(prefix)
          sub_code = code.to_i32 & ((1 << sub_len) - 1)
          shift = PRIMARY_BITS - sub_len
          start = sub_code << shift
          span = 1 << shift
          packed = (symbol << 8) | sub_len
          span.times { |idx| sub[start + idx] = packed }
        end
      end

      def decode(br : BitReader) : Int32
        bits = br.peek_bits(PRIMARY_BITS).to_i32
        entry = @primary.to_unsafe[bits]
        if entry > 0
          br.skip_bits(entry & 0xFF)
          return entry >> 8
        end
        raise Error.new("Invalid CAVLC VLC code") if entry == 0
        br.skip_bits(PRIMARY_BITS)
        sub = @subtables[-entry - 1]
        sub_bits = br.peek_bits(PRIMARY_BITS).to_i32
        sub_entry = sub.to_unsafe[sub_bits]
        raise Error.new("Invalid CAVLC VLC code") if sub_entry <= 0
        br.skip_bits(sub_entry & 0xFF)
        sub_entry >> 8
      end

      private def ensure_subtable(prefix : Int32) : Slice(Int32)
        existing = @primary[prefix]
        if existing < 0
          @subtables[-existing - 1]
        else
          sub = Slice(Int32).new(PRIMARY_SIZE, 0)
          @subtables << sub
          @primary[prefix] = -@subtables.size
          sub
        end
      end
    end

    # Pre-built VLC decoder tables generated directly from the encoder tables.
    private def self.build_coeff_token_table(rows) : VlcTable
      table = VlcTable.new
      rows.each_with_index do |row, total_coeff|
        row.each_with_index do |(code, len), trailing_ones|
          next if len == 0
          table.add(code, len, (total_coeff << 2) | trailing_ones)
        end
      end
      table
    end

    private def self.build_row_table(row) : VlcTable
      table = VlcTable.new
      row.each_with_index do |(code, len), val|
        next if len == 0
        table.add(code, len, val)
      end
      table
    end

    DEC_COEFF_TOKEN_0         = build_coeff_token_table(COEFF_TOKEN_0)
    DEC_COEFF_TOKEN_1         = build_coeff_token_table(COEFF_TOKEN_1)
    DEC_COEFF_TOKEN_2         = build_coeff_token_table(COEFF_TOKEN_2)
    DEC_COEFF_TOKEN_CHROMA_DC = build_coeff_token_table(COEFF_TOKEN_CHROMA_DC)
    DEC_TOTAL_ZEROS_4X4       = TOTAL_ZEROS_4X4.map { |row| build_row_table(row) }
    DEC_TOTAL_ZEROS_DC2X2     = TOTAL_ZEROS_DC2X2.map { |row| build_row_table(row) }
    DEC_RUN_BEFORE            = RUN_BEFORE.map { |row| build_row_table(row) }

    # Decodes one CAVLC block into *out_coeffs* (raster order for 4x4 when
    # `zigzag: true`, or linear order 0..3 for 2x2 chroma DC when `zigzag: false`).
    # *max_num_coeff* is 16 (4x4 full / I_16x16 DC), 15 (AC-only), or 4 (Chroma DC).
    # Returns `total_coeff` (number of non-zero coefficients decoded).
    def self.decode_block(
      br : BitReader,
      out_coeffs : Pointer(Int32),
      max_num_coeff : Int32,
      nc : Int32,
      *,
      start_idx : Int32 = 0,
      zigzag : Bool = true,
    ) : Int32
      total_coeff, trailing_ones = read_coeff_token(br, nc)
      return 0 if total_coeff == 0
      raise Error.new("CAVLC total_coeff #{total_coeff} exceeds #{max_num_coeff}") if total_coeff > max_num_coeff

      levels = StaticArray(Int32, 16).new(0)
      decode_levels(br, levels.to_unsafe, total_coeff, trailing_ones)

      total_zeros = if total_coeff < max_num_coeff
                      read_total_zeros(br, total_coeff, max_num_coeff)
                    else
                      0
                    end

      runs = StaticArray(Int32, 16).new(0)
      decode_runs(br, runs.to_unsafe, total_coeff, total_zeros)
      scatter_coeffs(out_coeffs, levels.to_unsafe, runs.to_unsafe, total_coeff, max_num_coeff, start_idx, zigzag)
      total_coeff
    end

    private def self.read_coeff_token(br : BitReader, nc : Int32) : Tuple(Int32, Int32)
      if nc >= 8
        val = br.read_bits(6).to_i32
        return {0, 0} if val == 3
        return {(val >> 2) + 1, val & 3}
      end
      table = case nc
              when -1   then DEC_COEFF_TOKEN_CHROMA_DC
              when 0, 1 then DEC_COEFF_TOKEN_0
              when 2, 3 then DEC_COEFF_TOKEN_1
              else           DEC_COEFF_TOKEN_2
              end
      sym = table.decode(br)
      {sym >> 2, sym & 3}
    end

    private def self.decode_levels(br : BitReader, levels : Pointer(Int32),
                                   total_coeff : Int32, trailing_ones : Int32) : Nil
      trailing_ones.times do |idx|
        levels[idx] = br.read_bit != 0 ? -1 : 1
      end

      suffix_length = (total_coeff > 10 && trailing_ones < 3) ? 1 : 0
      idx = trailing_ones
      while idx < total_coeff
        level = decode_single_level(br, suffix_length, idx == trailing_ones && trailing_ones < 3)
        levels[idx] = level
        suffix_length = 1 if suffix_length == 0
        if level.abs > (3 << (suffix_length - 1)) && suffix_length < 6
          suffix_length += 1
        end
        idx += 1
      end
    end

    private def self.decode_single_level(br : BitReader, suffix_length : Int32, add_two : Bool) : Int32
      level_prefix = read_level_prefix(br)
      suffix_size = level_suffix_size(level_prefix, suffix_length)
      level_suffix = suffix_size > 0 ? br.read_bits(suffix_size).to_i32 : 0
      clamped_prefix = level_prefix < 15 ? level_prefix : 15
      level_code = (clamped_prefix << suffix_length) + level_suffix
      level_code += 15 if level_prefix >= 15 && suffix_length == 0
      level_code += (1 << (level_prefix - 3)) - 4096 if level_prefix >= 16
      level_code += 2 if add_two

      if (level_code & 1) == 0
        (level_code + 2) >> 1
      else
        -((level_code + 1) >> 1)
      end
    end

    private def self.read_level_prefix(br : BitReader) : Int32
      prefix = 0
      while br.read_bit == 0
        prefix += 1
        raise Error.new("Invalid CAVLC level_prefix") if prefix > 32
      end
      prefix
    end

    private def self.level_suffix_size(level_prefix : Int32, suffix_length : Int32) : Int32
      if level_prefix == 14 && suffix_length == 0
        4
      elsif level_prefix >= 15
        level_prefix - 3
      else
        suffix_length
      end
    end

    private def self.read_total_zeros(br : BitReader, total_coeff : Int32, max_num_coeff : Int32) : Int32
      if max_num_coeff == 4
        DEC_TOTAL_ZEROS_DC2X2[total_coeff - 1].decode(br)
      else
        DEC_TOTAL_ZEROS_4X4[total_coeff - 1].decode(br)
      end
    end

    private def self.decode_runs(br : BitReader, runs : Pointer(Int32),
                                 total_coeff : Int32, total_zeros : Int32) : Nil
      zeros_left = total_zeros
      idx = 0
      while idx < total_coeff - 1 && zeros_left > 0
        run = read_run_before(br, zeros_left)
        raise Error.new("Invalid CAVLC run_before") if run > zeros_left
        runs[idx] = run
        zeros_left -= run
        idx += 1
      end
      runs[total_coeff - 1] = zeros_left
    end

    private def self.read_run_before(br : BitReader, zeros_left : Int32) : Int32
      return DEC_RUN_BEFORE[zeros_left - 1].decode(br) if zeros_left <= 6
      code3 = br.read_bits(3).to_i32
      return 7 - code3 if code3 != 0
      run = 7
      while br.read_bit == 0
        run += 1
        raise Error.new("Invalid CAVLC run_before escape") if run > 14
      end
      run
    end

    private def self.scatter_coeffs(
      out_coeffs : Pointer(Int32),
      levels : Pointer(Int32),
      runs : Pointer(Int32),
      total_coeff : Int32,
      max_num_coeff : Int32,
      start_idx : Int32,
      zigzag : Bool,
    ) : Nil
      coeff_num = -1
      idx = total_coeff - 1
      while idx >= 0
        coeff_num += runs[idx] + 1
        raise Error.new("CAVLC coefficient index out of range") if coeff_num >= max_num_coeff
        pos = start_idx + coeff_num
        out_coeffs[zigzag ? Transform::ZIGZAG_4X4[pos] : pos] = levels[idx]
        idx -= 1
      end
    end
  end
end
