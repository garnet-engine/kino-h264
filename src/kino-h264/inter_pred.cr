module Kino::H264
  # Exact ITU-T H.264 Section 8.4 inter motion compensation:
  # - Quarter-pel luma 6-tap FIR interpolation (`[1, -5, 20, 20, -5, 1]`)
  # - Eighth-pel chroma bilinear interpolation
  module InterPred
    # Motion-compensates a luma block of size `bw x bh` (4, 8, or 16) from *ref*
    # (`ref_w x ref_h`, stride *ref_stride*) at base position `(base_x, base_y)`
    # with quarter-pel MV `(mv_x, mv_y)` into *dst* with stride *dst_stride*.
    def self.mc_luma(
      ref : Pointer(UInt8),
      ref_stride : Int32,
      ref_w : Int32,
      ref_h : Int32,
      dst : Pointer(UInt8),
      dst_stride : Int32,
      base_x : Int32,
      base_y : Int32,
      bw : Int32,
      bh : Int32,
      mv_x : Int32,
      mv_y : Int32,
    ) : Nil
      ix = base_x + (mv_x >> 2)
      iy = base_y + (mv_y >> 2)
      dx = mv_x & 3
      dy = mv_y & 3

      if dx == 0 && dy == 0
        copy_luma_int(ref, ref_stride, ref_w, ref_h, dst, dst_stride, ix, iy, bw, bh)
      elsif dy == 0
        mc_luma_h(ref, ref_stride, ref_w, ref_h, dst, dst_stride, ix, iy, bw, bh, dx)
      elsif dx == 0
        mc_luma_v(ref, ref_stride, ref_w, ref_h, dst, dst_stride, ix, iy, bw, bh, dy)
      else
        mc_luma_hv(ref, ref_stride, ref_w, ref_h, dst, dst_stride, ix, iy, bw, bh, dx, dy)
      end
    end

    # Motion-compensates a chroma block of size `cw x ch` (2, 4, or 8) with
    # eighth-pel MV `(mv_x, mv_y)` (same integer units as quarter-pel luma MV).
    def self.mc_chroma(
      ref : Pointer(UInt8),
      ref_stride : Int32,
      ref_w : Int32,
      ref_h : Int32,
      dst : Pointer(UInt8),
      dst_stride : Int32,
      base_x : Int32,
      base_y : Int32,
      cw : Int32,
      ch : Int32,
      mv_x : Int32,
      mv_y : Int32,
    ) : Nil
      ix = base_x + (mv_x >> 3)
      iy = base_y + (mv_y >> 3)
      dx = mv_x & 7
      dy = mv_y & 7

      max_x = ref_w - 1
      max_y = ref_h - 1
      w00 = (8 - dx) * (8 - dy)
      w10 = dx * (8 - dy)
      w01 = (8 - dx) * dy
      w11 = dx * dy

      ch.times do |row|
        y0 = (iy + row).clamp(0, max_y)
        y1 = (iy + row + 1).clamp(0, max_y)
        r0 = ref + y0 * ref_stride
        r1 = ref + y1 * ref_stride
        out_row = dst + row * dst_stride
        cw.times do |col|
          x0 = (ix + col).clamp(0, max_x)
          x1 = (ix + col + 1).clamp(0, max_x)
          val = w00 * r0[x0].to_i32 + w10 * r0[x1].to_i32 + w01 * r1[x0].to_i32 + w11 * r1[x1].to_i32
          out_row[col] = ((val + 32) >> 6).to_u8
        end
      end
    end

    @[AlwaysInline]
    private def self.sample_clamped(ref : Pointer(UInt8), stride : Int32, max_x : Int32, max_y : Int32, x : Int32, y : Int32) : Int32
      ref[y.clamp(0, max_y) * stride + x.clamp(0, max_x)].to_i32
    end

    @[AlwaysInline]
    private def self.tap6(s0 : Int32, s1 : Int32, s2 : Int32, s3 : Int32, s4 : Int32, s5 : Int32) : Int32
      s0 - 5 * s1 + 20 * s2 + 20 * s3 - 5 * s4 + s5
    end

    private def self.copy_luma_int(
      ref : Pointer(UInt8),
      ref_stride : Int32,
      ref_w : Int32,
      ref_h : Int32,
      dst : Pointer(UInt8),
      dst_stride : Int32,
      ix : Int32,
      iy : Int32,
      bw : Int32,
      bh : Int32,
    ) : Nil
      if ix >= 0 && iy >= 0 && ix + bw <= ref_w && iy + bh <= ref_h
        bh.times do |row|
          (dst + row * dst_stride).copy_from(ref + (iy + row) * ref_stride + ix, bw)
        end
        return
      end
      max_x = ref_w - 1
      max_y = ref_h - 1
      bh.times do |row|
        src_row = ref + (iy + row).clamp(0, max_y) * ref_stride
        dst_row = dst + row * dst_stride
        bw.times { |col| dst_row[col] = src_row[(ix + col).clamp(0, max_x)] }
      end
    end

    private def self.h_half_raw(ref : Pointer(UInt8), stride : Int32, max_x : Int32, max_y : Int32, x : Int32, y : Int32) : Int32
      row = ref + y.clamp(0, max_y) * stride
      tap6(
        row[(x - 2).clamp(0, max_x)].to_i32,
        row[(x - 1).clamp(0, max_x)].to_i32,
        row[x.clamp(0, max_x)].to_i32,
        row[(x + 1).clamp(0, max_x)].to_i32,
        row[(x + 2).clamp(0, max_x)].to_i32,
        row[(x + 3).clamp(0, max_x)].to_i32,
      )
    end

    private def self.v_half_pel(ref : Pointer(UInt8), stride : Int32, max_x : Int32, max_y : Int32, x : Int32, y : Int32) : Int32
      cx = x.clamp(0, max_x)
      raw = tap6(
        ref[(y - 2).clamp(0, max_y) * stride + cx].to_i32,
        ref[(y - 1).clamp(0, max_y) * stride + cx].to_i32,
        ref[y.clamp(0, max_y) * stride + cx].to_i32,
        ref[(y + 1).clamp(0, max_y) * stride + cx].to_i32,
        ref[(y + 2).clamp(0, max_y) * stride + cx].to_i32,
        ref[(y + 3).clamp(0, max_y) * stride + cx].to_i32,
      )
      ((raw + 16) >> 5).clamp(0, 255)
    end

    private def self.mc_luma_h(
      ref : Pointer(UInt8),
      ref_stride : Int32,
      ref_w : Int32,
      ref_h : Int32,
      dst : Pointer(UInt8),
      dst_stride : Int32,
      ix : Int32,
      iy : Int32,
      bw : Int32,
      bh : Int32,
      dx : Int32,
    ) : Nil
      max_x = ref_w - 1
      max_y = ref_h - 1
      int_off = dx == 3 ? 1 : 0
      bh.times do |row|
        py = iy + row
        out_row = dst + row * dst_stride
        bw.times do |col|
          px = ix + col
          half = ((h_half_raw(ref, ref_stride, max_x, max_y, px, py) + 16) >> 5).clamp(0, 255)
          val = if dx == 2
                  half
                else
                  full = sample_clamped(ref, ref_stride, max_x, max_y, px + int_off, py)
                  (full + half + 1) >> 1
                end
          out_row[col] = val.to_u8
        end
      end
    end

    private def self.mc_luma_v(
      ref : Pointer(UInt8),
      ref_stride : Int32,
      ref_w : Int32,
      ref_h : Int32,
      dst : Pointer(UInt8),
      dst_stride : Int32,
      ix : Int32,
      iy : Int32,
      bw : Int32,
      bh : Int32,
      dy : Int32,
    ) : Nil
      max_x = ref_w - 1
      max_y = ref_h - 1
      int_off = dy == 3 ? 1 : 0
      bh.times do |row|
        py = iy + row
        out_row = dst + row * dst_stride
        bw.times do |col|
          px = ix + col
          half = v_half_pel(ref, ref_stride, max_x, max_y, px, py)
          val = if dy == 2
                  half
                else
                  full = sample_clamped(ref, ref_stride, max_x, max_y, px, py + int_off)
                  (full + half + 1) >> 1
                end
          out_row[col] = val.to_u8
        end
      end
    end

    # Handles all 9 mixed (dx > 0, dy > 0) sub-pel positions per H.264 §8.4.2.2.1.
    private def self.mc_luma_hv(
      ref : Pointer(UInt8),
      ref_stride : Int32,
      ref_w : Int32,
      ref_h : Int32,
      dst : Pointer(UInt8),
      dst_stride : Int32,
      ix : Int32,
      iy : Int32,
      bw : Int32,
      bh : Int32,
      dx : Int32,
      dy : Int32,
    ) : Nil
      max_x = ref_w - 1
      max_y = ref_h - 1

      if dx != 2 && dy != 2
        # e(1,1), g(3,1), p(1,3), r(3,3): average of horizontal half-pel and vertical half-pel
        vx_off = dx == 3 ? 1 : 0
        hy_off = dy == 3 ? 1 : 0
        bh.times do |row|
          py = iy + row
          out_row = dst + row * dst_stride
          bw.times do |col|
            px = ix + col
            h_pel = ((h_half_raw(ref, ref_stride, max_x, max_y, px, py + hy_off) + 16) >> 5).clamp(0, 255)
            v_pel = v_half_pel(ref, ref_stride, max_x, max_y, px + vx_off, py)
            out_row[col] = ((h_pel + v_pel + 1) >> 1).to_u8
          end
        end
        return
      end

      # j(2,2), f(2,1), q(2,3), i(1,2), k(3,2): needs center half-pel j via unrounded h_half_raw rows
      # Compute (bh + 5) rows of unrounded horizontal 6-tap outputs for columns 0...bw.
      h_buf = StaticArray(Int32, 336).new(0)
      (bh + 5).times do |row|
        py = iy + row - 2
        bw.times do |col|
          h_buf[row * 16 + col] = h_half_raw(ref, ref_stride, max_x, max_y, ix + col, py)
        end
      end

      bh.times do |row|
        py = iy + row
        out_row = dst + row * dst_stride
        bw.times do |col|
          px = ix + col
          j_raw = tap6(
            h_buf[row * 16 + col],
            h_buf[(row + 1) * 16 + col],
            h_buf[(row + 2) * 16 + col],
            h_buf[(row + 3) * 16 + col],
            h_buf[(row + 4) * 16 + col],
            h_buf[(row + 5) * 16 + col],
          )
          j_pel = ((j_raw + 512) >> 10).clamp(0, 255)
          val = if dx == 2 && dy == 2
                  j_pel
                elsif dx == 2
                  hy = dy == 3 ? 3 : 2
                  h_pel = ((h_buf[(row + hy) * 16 + col] + 16) >> 5).clamp(0, 255)
                  (h_pel + j_pel + 1) >> 1
                else
                  vx_off = dx == 3 ? 1 : 0
                  v_pel = v_half_pel(ref, ref_stride, max_x, max_y, px + vx_off, py)
                  (v_pel + j_pel + 1) >> 1
                end
          out_row[col] = val.to_u8
        end
      end
    end
  end
end
