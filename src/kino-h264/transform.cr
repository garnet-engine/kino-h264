module Kino::H264
  # Exact ITU-T H.264 integer 4x4 DCT, 4x4/2x2 Hadamard transforms,
  # quantization, and bit-exact inverse dequantization/IDCT.
  module Transform
    # Zig-zag scan order for 4x4 blocks (index in raster 4x4 -> scan position).
    ZIGZAG_4X4 = StaticArray[
      0, 1, 4, 8,
      5, 2, 3, 6,
      9, 12, 13, 10,
      7, 11, 14, 15,
    ]

    # Position type for each raster index in a 4x4 block:
    # 0 = (even, even), 1 = (odd, odd), 2 = mixed.
    POS_TYPE = StaticArray[
      0, 2, 0, 2,
      2, 1, 2, 1,
      0, 2, 0, 2,
      2, 1, 2, 1,
    ]

    # Forward quantization multiplication factors MF[qp % 6][pos_type].
    MF = StaticArray[
      StaticArray[13107, 5243, 8066],
      StaticArray[11916, 4660, 7490],
      StaticArray[10082, 4194, 6554],
      StaticArray[9362, 3647, 5825],
      StaticArray[8192, 3355, 5243],
      StaticArray[7282, 2893, 4559],
    ]

    # Inverse dequantization scaling factors V[qp % 6][pos_type] (H.264 Table 8-14).
    V_SCALE = StaticArray[
      StaticArray[10, 16, 13],
      StaticArray[11, 18, 14],
      StaticArray[13, 20, 16],
      StaticArray[14, 23, 18],
      StaticArray[16, 25, 20],
      StaticArray[18, 29, 23],
    ]

    # H.264 Table 8-15: Luma QP (0..51) -> Chroma QP.
    CHROMA_QP = StaticArray[
      0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
      16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29,
      29, 30, 31, 32, 32, 33, 34, 34, 35, 35, 36, 36, 37, 37,
      37, 38, 38, 38, 39, 39, 39, 39,
    ]

    # Forward 4x4 H.264 integer DCT (in-place on 16-element StaticArray(Int32, 16)).
    def self.forward_4x4(block : Pointer(Int32)) : Nil
      tmp = uninitialized Int32[16]
      # Rows
      4.times do |y|
        i = y * 4
        a = block[i]
        b = block[i + 1]
        c = block[i + 2]
        d = block[i + 3]
        p0 = a + d
        p1 = b + c
        p2 = b - c
        p3 = a - d
        tmp[i] = p0 + p1
        tmp[i + 1] = (p3 << 1) + p2
        tmp[i + 2] = p0 - p1
        tmp[i + 3] = p3 - (p2 << 1)
      end
      # Columns
      4.times do |x|
        a = tmp[x]
        b = tmp[x + 4]
        c = tmp[x + 8]
        d = tmp[x + 12]
        p0 = a + d
        p1 = b + c
        p2 = b - c
        p3 = a - d
        block[x] = p0 + p1
        block[x + 4] = (p3 << 1) + p2
        block[x + 8] = p0 - p1
        block[x + 12] = p3 - (p2 << 1)
      end
    end

    # Forward 4x4 Hadamard transform for I_16x16 luma DC.
    def self.forward_hadamard_4x4(block : Pointer(Int32)) : Nil
      tmp = uninitialized Int32[16]
      4.times do |y|
        i = y * 4
        a = block[i]
        b = block[i + 1]
        c = block[i + 2]
        d = block[i + 3]
        p0 = a + d
        p1 = b + c
        p2 = b - c
        p3 = a - d
        tmp[i] = p0 + p1
        tmp[i + 1] = p3 + p2
        tmp[i + 2] = p0 - p1
        tmp[i + 3] = p3 - p2
      end
      4.times do |x|
        a = tmp[x]
        b = tmp[x + 4]
        c = tmp[x + 8]
        d = tmp[x + 12]
        p0 = a + d
        p1 = b + c
        p2 = b - c
        p3 = a - d
        block[x] = (p0 + p1) // 2
        block[x + 4] = (p3 + p2) // 2
        block[x + 8] = (p0 - p1) // 2
        block[x + 12] = (p3 - p2) // 2
      end
    end

    # Inverse 4x4 Hadamard + dequantize for I_16x16 luma DC (H.264 8.5.10).
    def self.inverse_hadamard_4x4_dequant(quant : Pointer(Int32), out_dc : Pointer(Int32), qp : Int32) : Nil
      tmp = uninitialized Int32[16]
      4.times do |y|
        i = y * 4
        a = quant[i]
        b = quant[i + 1]
        c = quant[i + 2]
        d = quant[i + 3]
        p0 = a + c
        p1 = a - c
        p2 = b - d
        p3 = b + d
        tmp[i] = p0 + p3
        tmp[i + 1] = p1 + p2
        tmp[i + 2] = p1 - p2
        tmp[i + 3] = p0 - p3
      end
      qdiv = qp // 6
      v0 = V_SCALE[qp % 6][0]
      4.times do |x|
        a = tmp[x]
        b = tmp[x + 4]
        c = tmp[x + 8]
        d = tmp[x + 12]
        p0 = a + c
        p1 = a - c
        p2 = b - d
        p3 = b + d
        h0 = p0 + p3
        h1 = p1 + p2
        h2 = p1 - p2
        h3 = p0 - p3
        if qdiv >= 2
          shift = qdiv - 2
          out_dc[x] = (h0 * v0) << shift
          out_dc[x + 4] = (h1 * v0) << shift
          out_dc[x + 8] = (h2 * v0) << shift
          out_dc[x + 12] = (h3 * v0) << shift
        else
          shift = 2 - qdiv
          add = 1 << (shift - 1)
          out_dc[x] = (h0 * v0 + add) >> shift
          out_dc[x + 4] = (h1 * v0 + add) >> shift
          out_dc[x + 8] = (h2 * v0 + add) >> shift
          out_dc[x + 12] = (h3 * v0 + add) >> shift
        end
      end
    end

    # Forward 2x2 Hadamard for chroma DC.
    def self.forward_hadamard_2x2(dc : Pointer(Int32)) : Nil
      a = dc[0]
      b = dc[1]
      c = dc[2]
      d = dc[3]
      dc[0] = (a + b) + (c + d)
      dc[1] = (a - b) + (c - d)
      dc[2] = (a + b) - (c + d)
      dc[3] = (a - b) - (c - d)
    end

    # Inverse 2x2 Hadamard + dequantize for chroma DC (H.264 8.5.11).
    def self.inverse_hadamard_2x2_dequant(quant : Pointer(Int32), out_dc : Pointer(Int32), qp_c : Int32) : Nil
      a = quant[0]
      b = quant[1]
      c = quant[2]
      d = quant[3]
      h0 = a + b + c + d
      h1 = a - b + c - d
      h2 = a + b - c - d
      h3 = a - b - c + d
      qdiv = qp_c // 6
      v0 = V_SCALE[qp_c % 6][0]
      if qdiv >= 1
        shift = qdiv - 1
        out_dc[0] = (h0 * v0) << shift
        out_dc[1] = (h1 * v0) << shift
        out_dc[2] = (h2 * v0) << shift
        out_dc[3] = (h3 * v0) << shift
      else
        out_dc[0] = (h0 * v0) >> 1
        out_dc[1] = (h1 * v0) >> 1
        out_dc[2] = (h2 * v0) >> 1
        out_dc[3] = (h3 * v0) >> 1
      end
    end

    # Quantizes a 4x4 DCT block (in-place). Returns count of non-zero coefficients
    # in indices `start_idx..15` (use `start_idx = 1` for AC-only blocks).
    def self.quantize_4x4(block : Pointer(Int32), qp : Int32, *, intra : Bool, start_idx : Int32 = 0) : Int32
      qbits = 15 + qp // 6
      qmod = qp % 6
      f = (1 << qbits) // (intra ? 3 : 6)
      nz = 0
      i = start_idx
      while i < 16
        c = block[i]
        if c == 0
          block[i] = 0
        else
          mf = MF[qmod][POS_TYPE[i]]
          mag = (c.abs * mf + f) >> qbits
          if mag != 0
            block[i] = c < 0 ? -mag : mag
            nz += 1
          else
            block[i] = 0
          end
        end
        i += 1
      end
      nz
    end

    # Quantizes a 4x4 I_16x16 luma DC block (in-place). Returns non-zero count.
    def self.quantize_dc_4x4(block : Pointer(Int32), qp : Int32) : Int32
      qbits = 16 + qp // 6
      mf0 = MF[qp % 6][0]
      f = (1 << qbits) // 3
      nz = 0
      16.times do |i|
        c = block[i]
        if c == 0
          block[i] = 0
        else
          mag = (c.abs * mf0 + f) >> qbits
          if mag != 0
            block[i] = c < 0 ? -mag : mag
            nz += 1
          else
            block[i] = 0
          end
        end
      end
      nz
    end

    # Quantizes a 2x2 chroma DC block (in-place). Returns non-zero count.
    def self.quantize_dc_2x2(block : Pointer(Int32), qp_c : Int32, *, intra : Bool) : Int32
      qbits = 16 + qp_c // 6
      mf0 = MF[qp_c % 6][0]
      f = (1 << qbits) // (intra ? 3 : 6)
      nz = 0
      4.times do |i|
        c = block[i]
        if c == 0
          block[i] = 0
        else
          mag = (c.abs * mf0 + f) >> qbits
          if mag != 0
            block[i] = c < 0 ? -mag : mag
            nz += 1
          else
            block[i] = 0
          end
        end
      end
      nz
    end

    # Dequantizes a 4x4 block and runs exact H.264 4x4 IDCT (H.264 8.5.12.2).
    # If *dc_override* is provided, it replaces the dequantized DC coefficient at index 0.
    def self.dequant_inverse_4x4(quant : Pointer(Int32), out_res : Pointer(Int32), qp : Int32,
                                 dc_override : Int32? = nil) : Nil
      d = uninitialized Int32[16]
      qdiv = qp // 6
      qmod = qp % 6
      16.times do |i|
        d[i] = (quant[i] * V_SCALE[qmod][POS_TYPE[i]]) << qdiv
      end
      if dc = dc_override
        d[0] = dc
      end

      tmp = uninitialized Int32[16]
      # Rows
      4.times do |y|
        i = y * 4
        d0 = d[i]
        d1 = d[i + 1]
        d2 = d[i + 2]
        d3 = d[i + 3]
        e0 = d0 + d2
        e1 = d0 - d2
        e2 = (d1 >> 1) - d3
        e3 = d1 + (d3 >> 1)
        tmp[i] = e0 + e3
        tmp[i + 1] = e1 + e2
        tmp[i + 2] = e1 - e2
        tmp[i + 3] = e0 - e3
      end
      # Columns
      4.times do |x|
        d0 = tmp[x]
        d1 = tmp[x + 4]
        d2 = tmp[x + 8]
        d3 = tmp[x + 12]
        e0 = d0 + d2
        e1 = d0 - d2
        e2 = (d1 >> 1) - d3
        e3 = d1 + (d3 >> 1)
        out_res[x] = (e0 + e3 + 32) >> 6
        out_res[x + 4] = (e1 + e2 + 32) >> 6
        out_res[x + 8] = (e1 - e2 + 32) >> 6
        out_res[x + 12] = (e0 - e3 + 32) >> 6
      end
    end
  end
end
