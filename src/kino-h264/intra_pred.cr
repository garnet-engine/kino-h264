module Kino::H264
  # Exact ITU-T H.264 Section 8.3 intra prediction for Intra_4x4 (9 modes),
  # Intra_16x16 (4 modes), and Intra_Chroma 8x8 (4 modes).
  module IntraPred
    # Predicts a 4x4 luma block at (*x0*, *y0*) into *pred* (16 bytes, stride 4).
    def self.predict_4x4(
      plane : Pointer(UInt8),
      stride : Int32,
      x0 : Int32,
      y0 : Int32,
      mode : Int32,
      pred : Pointer(UInt8),
      *,
      avail_top : Bool,
      avail_left : Bool,
      avail_tr : Bool,
    ) : Nil
      case mode
      when 0 then pred_4x4_vertical(plane, stride, x0, y0, pred)
      when 1 then pred_4x4_horizontal(plane, stride, x0, y0, pred)
      when 2 then pred_4x4_dc(plane, stride, x0, y0, pred, avail_top, avail_left)
      when 3 then pred_4x4_ddl(plane, stride, x0, y0, pred, avail_tr)
      when 4 then pred_4x4_ddr(plane, stride, x0, y0, pred)
      when 5 then pred_4x4_vr(plane, stride, x0, y0, pred)
      when 6 then pred_4x4_hd(plane, stride, x0, y0, pred)
      when 7 then pred_4x4_vl(plane, stride, x0, y0, pred, avail_tr)
      when 8 then pred_4x4_hu(plane, stride, x0, y0, pred)
      else        raise Error.new("Invalid Intra_4x4 mode #{mode}")
      end
    end

    # Predicts a 16x16 luma macroblock at (*x0*, *y0*) into *pred* (256 bytes, stride 16).
    def self.predict_16x16(
      plane : Pointer(UInt8),
      stride : Int32,
      x0 : Int32,
      y0 : Int32,
      mode : Int32,
      pred : Pointer(UInt8),
      *,
      avail_top : Bool,
      avail_left : Bool,
    ) : Nil
      case mode
      when 0 then pred_16x16_vertical(plane, stride, x0, y0, pred)
      when 1 then pred_16x16_horizontal(plane, stride, x0, y0, pred)
      when 2 then pred_16x16_dc(plane, stride, x0, y0, pred, avail_top, avail_left)
      when 3 then pred_16x16_plane(plane, stride, x0, y0, pred)
      else        raise Error.new("Invalid Intra_16x16 mode #{mode}")
      end
    end

    # Predicts an 8x8 chroma block at (*x0*, *y0*) into *pred* (64 bytes, stride 8).
    def self.predict_chroma(
      plane : Pointer(UInt8),
      stride : Int32,
      x0 : Int32,
      y0 : Int32,
      mode : Int32,
      pred : Pointer(UInt8),
      *,
      avail_top : Bool,
      avail_left : Bool,
    ) : Nil
      case mode
      when 0 then pred_chroma_dc(plane, stride, x0, y0, pred, avail_top, avail_left)
      when 1 then pred_chroma_horizontal(plane, stride, x0, y0, pred)
      when 2 then pred_chroma_vertical(plane, stride, x0, y0, pred)
      when 3 then pred_chroma_plane(plane, stride, x0, y0, pred)
      else        raise Error.new("Invalid Intra_Chroma mode #{mode}")
      end
    end

    private def self.load_top8(plane : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32, avail_tr : Bool) : StaticArray(Int32, 8)
      top = plane + (y0 - 1) * stride + x0
      t = StaticArray(Int32, 8).new(0)
      4.times { |idx| t[idx] = top[idx].to_i32 }
      if avail_tr
        4.times { |idx| t[4 + idx] = top[4 + idx].to_i32 }
      else
        t3 = t[3]
        4.times { |idx| t[4 + idx] = t3 }
      end
      t
    end

    private def self.load_top_left_ring(plane : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32) : StaticArray(Int32, 9)
      # [l3, l2, l1, l0, tl, t0, t1, t2, t3]
      p = StaticArray(Int32, 9).new(0)
      4.times { |idx| p[3 - idx] = plane[(y0 + idx) * stride + x0 - 1].to_i32 }
      top = plane + (y0 - 1) * stride + x0
      p[4] = top[-1].to_i32
      4.times { |idx| p[5 + idx] = top[idx].to_i32 }
      p
    end

    private def self.pred_4x4_vertical(plane : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32, pred : Pointer(UInt8)) : Nil
      top = plane + (y0 - 1) * stride + x0
      4.times { |row| (pred + row * 4).copy_from(top, 4) }
    end

    private def self.pred_4x4_horizontal(plane : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32, pred : Pointer(UInt8)) : Nil
      4.times do |row|
        val = plane[(y0 + row) * stride + x0 - 1]
        off = row * 4
        4.times { |col| pred[off + col] = val }
      end
    end

    private def self.pred_4x4_dc(
      plane : Pointer(UInt8),
      stride : Int32,
      x0 : Int32,
      y0 : Int32,
      pred : Pointer(UInt8),
      avail_top : Bool,
      avail_left : Bool,
    ) : Nil
      dc = if avail_top && avail_left
             top = plane + (y0 - 1) * stride + x0
             sum = 4
             4.times do |idx|
               sum += top[idx].to_i32 + plane[(y0 + idx) * stride + x0 - 1].to_i32
             end
             sum >> 3
           elsif avail_top
             top = plane + (y0 - 1) * stride + x0
             sum = 2
             4.times { |idx| sum += top[idx].to_i32 }
             sum >> 2
           elsif avail_left
             sum = 2
             4.times { |idx| sum += plane[(y0 + idx) * stride + x0 - 1].to_i32 }
             sum >> 2
           else
             128
           end
      val = dc.to_u8
      16.times { |idx| pred[idx] = val }
    end

    private def self.pred_4x4_ddl(plane : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32, pred : Pointer(UInt8), avail_tr : Bool) : Nil
      t = load_top8(plane, stride, x0, y0, avail_tr)
      4.times do |row|
        4.times do |col|
          val = if row == 3 && col == 3
                  (t[6] + 3 * t[7] + 2) >> 2
                else
                  pos = row + col
                  (t[pos] + 2 * t[pos + 1] + t[pos + 2] + 2) >> 2
                end
          pred[row * 4 + col] = val.to_u8
        end
      end
    end

    private def self.pred_4x4_ddr(plane : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32, pred : Pointer(UInt8)) : Nil
      p = load_top_left_ring(plane, stride, x0, y0)
      4.times do |row|
        4.times do |col|
          idx = 4 + col - row
          pred[row * 4 + col] = ((p[idx - 1] + 2 * p[idx] + p[idx + 1] + 2) >> 2).to_u8
        end
      end
    end

    private def self.pred_4x4_vr(plane : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32, pred : Pointer(UInt8)) : Nil
      p = load_top_left_ring(plane, stride, x0, y0)
      # p = [l3(0), l2(1), l1(2), l0(3), tl(4), t0(5), t1(6), t2(7), t3(8)]
      4.times do |row|
        4.times do |col|
          zvr = 2 * col - row
          val = if zvr >= 0
                  base = 4 + col - (row >> 1)
                  if zvr.even?
                    (p[base] + p[base + 1] + 1) >> 1
                  else
                    (p[base - 1] + 2 * p[base] + p[base + 1] + 2) >> 2
                  end
                else
                  # zvr is -1, -2, or -3 -> center in p is 4 + zvr + 1
                  c = 5 + zvr
                  (p[c - 1] + 2 * p[c] + p[c + 1] + 2) >> 2
                end
          pred[row * 4 + col] = val.to_u8
        end
      end
    end

    private def self.pred_4x4_hd(plane : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32, pred : Pointer(UInt8)) : Nil
      p = load_top_left_ring(plane, stride, x0, y0)
      # p = [l3(0), l2(1), l1(2), l0(3), tl(4), t0(5), t1(6), t2(7), t3(8)]
      4.times do |row|
        4.times do |col|
          zhd = 2 * row - col
          val = if zhd >= 0
                  base = 4 - row + (col >> 1)
                  if zhd.even?
                    (p[base] + p[base - 1] + 1) >> 1
                  else
                    (p[base + 1] + 2 * p[base] + p[base - 1] + 2) >> 2
                  end
                else
                  # zhd is -1, -2, -3 -> center in p is 4 - zhd - 1 = 3 - zhd
                  c = 3 - zhd
                  (p[c - 1] + 2 * p[c] + p[c + 1] + 2) >> 2
                end
          pred[row * 4 + col] = val.to_u8
        end
      end
    end

    private def self.pred_4x4_vl(plane : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32, pred : Pointer(UInt8), avail_tr : Bool) : Nil
      t = load_top8(plane, stride, x0, y0, avail_tr)
      4.times do |row|
        shift = row >> 1
        4.times do |col|
          base = col + shift
          val = if row.even?
                  (t[base] + t[base + 1] + 1) >> 1
                else
                  (t[base] + 2 * t[base + 1] + t[base + 2] + 2) >> 2
                end
          pred[row * 4 + col] = val.to_u8
        end
      end
    end

    private def self.pred_4x4_hu(plane : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32, pred : Pointer(UInt8)) : Nil
      l = StaticArray(Int32, 4).new { |idx| plane[(y0 + idx) * stride + x0 - 1].to_i32 }
      4.times do |row|
        4.times do |col|
          zhu = col + 2 * row
          val = if zhu > 5
                  l[3]
                elsif zhu == 5
                  (l[2] + 3 * l[3] + 2) >> 2
                elsif zhu.even?
                  base = row + (col >> 1)
                  (l[base] + l[base + 1] + 1) >> 1
                else
                  base = row + (col >> 1)
                  (l[base] + 2 * l[base + 1] + l[base + 2] + 2) >> 2
                end
          pred[row * 4 + col] = val.to_u8
        end
      end
    end

    private def self.pred_16x16_vertical(plane : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32, pred : Pointer(UInt8)) : Nil
      top = plane + (y0 - 1) * stride + x0
      16.times { |row| (pred + row * 16).copy_from(top, 16) }
    end

    private def self.pred_16x16_horizontal(plane : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32, pred : Pointer(UInt8)) : Nil
      16.times do |row|
        val = plane[(y0 + row) * stride + x0 - 1]
        dst = pred + row * 16
        16.times { |col| dst[col] = val }
      end
    end

    private def self.pred_16x16_dc(
      plane : Pointer(UInt8),
      stride : Int32,
      x0 : Int32,
      y0 : Int32,
      pred : Pointer(UInt8),
      avail_top : Bool,
      avail_left : Bool,
    ) : Nil
      dc = if avail_top && avail_left
             top = plane + (y0 - 1) * stride + x0
             sum = 16
             16.times { |idx| sum += top[idx].to_i32 + plane[(y0 + idx) * stride + x0 - 1].to_i32 }
             sum >> 5
           elsif avail_top
             top = plane + (y0 - 1) * stride + x0
             sum = 8
             16.times { |idx| sum += top[idx].to_i32 }
             sum >> 4
           elsif avail_left
             sum = 8
             16.times { |idx| sum += plane[(y0 + idx) * stride + x0 - 1].to_i32 }
             sum >> 4
           else
             128
           end
      val = dc.to_u8
      256.times { |idx| pred[idx] = val }
    end

    private def self.pred_16x16_plane(plane : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32, pred : Pointer(UInt8)) : Nil
      top = plane + (y0 - 1) * stride + x0
      tl = top[-1].to_i32
      h_val = 0
      v_val = 0
      8.times do |idx|
        top_lo = idx == 7 ? tl : top[6 - idx].to_i32
        left_lo = idx == 7 ? tl : plane[(y0 + 6 - idx) * stride + x0 - 1].to_i32
        h_val += (idx + 1) * (top[8 + idx].to_i32 - top_lo)
        v_val += (idx + 1) * (plane[(y0 + 8 + idx) * stride + x0 - 1].to_i32 - left_lo)
      end
      a = 16 * (plane[(y0 + 15) * stride + x0 - 1].to_i32 + top[15].to_i32)
      b = (5 * h_val + 32) >> 6
      c = (5 * v_val + 32) >> 6
      16.times do |row|
        row_term = a + c * (row - 7) + 16
        16.times do |col|
          pred[row * 16 + col] = ((row_term + b * (col - 7)) >> 5).clamp(0, 255).to_u8
        end
      end
    end

    private def self.pred_chroma_dc(
      plane : Pointer(UInt8),
      stride : Int32,
      x0 : Int32,
      y0 : Int32,
      pred : Pointer(UInt8),
      avail_top : Bool,
      avail_left : Bool,
    ) : Nil
      top0, top1 = sum_chroma_top(plane, stride, x0, y0, avail_top)
      left0, left1 = sum_chroma_left(plane, stride, x0, y0, avail_left)

      dc00 = dc_pair(top0, left0, avail_top, avail_left)
      dc10 = dc_prefer(top1, avail_top, left0, avail_left)
      dc01 = dc_prefer(left1, avail_left, top0, avail_top)
      dc11 = dc_pair(top1, left1, avail_top, avail_left)

      fill_4x4(pred, 8, 0, 0, dc00.to_u8)
      fill_4x4(pred, 8, 4, 0, dc10.to_u8)
      fill_4x4(pred, 8, 0, 4, dc01.to_u8)
      fill_4x4(pred, 8, 4, 4, dc11.to_u8)
    end

    private def self.sum_chroma_top(plane : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32, avail : Bool) : Tuple(Int32, Int32)
      return {0, 0} unless avail
      top = plane + (y0 - 1) * stride + x0
      s0 = 0
      s1 = 0
      4.times do |idx|
        s0 += top[idx].to_i32
        s1 += top[4 + idx].to_i32
      end
      {s0, s1}
    end

    private def self.sum_chroma_left(plane : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32, avail : Bool) : Tuple(Int32, Int32)
      return {0, 0} unless avail
      s0 = 0
      s1 = 0
      4.times do |idx|
        s0 += plane[(y0 + idx) * stride + x0 - 1].to_i32
        s1 += plane[(y0 + 4 + idx) * stride + x0 - 1].to_i32
      end
      {s0, s1}
    end

    @[AlwaysInline]
    private def self.dc_pair(s0 : Int32, s1 : Int32, a0 : Bool, a1 : Bool) : Int32
      if a0 && a1
        (s0 + s1 + 4) >> 3
      elsif a0
        (s0 + 2) >> 2
      elsif a1
        (s1 + 2) >> 2
      else
        128
      end
    end

    @[AlwaysInline]
    private def self.dc_prefer(primary : Int32, has_primary : Bool, fallback : Int32, has_fallback : Bool) : Int32
      if has_primary
        (primary + 2) >> 2
      elsif has_fallback
        (fallback + 2) >> 2
      else
        128
      end
    end

    @[AlwaysInline]
    private def self.fill_4x4(dst : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32, val : UInt8) : Nil
      4.times do |row|
        off = (y0 + row) * stride + x0
        4.times { |col| dst[off + col] = val }
      end
    end

    private def self.pred_chroma_horizontal(plane : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32, pred : Pointer(UInt8)) : Nil
      8.times do |row|
        val = plane[(y0 + row) * stride + x0 - 1]
        dst = pred + row * 8
        8.times { |col| dst[col] = val }
      end
    end

    private def self.pred_chroma_vertical(plane : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32, pred : Pointer(UInt8)) : Nil
      top = plane + (y0 - 1) * stride + x0
      8.times { |row| (pred + row * 8).copy_from(top, 8) }
    end

    private def self.pred_chroma_plane(plane : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32, pred : Pointer(UInt8)) : Nil
      top = plane + (y0 - 1) * stride + x0
      tl = top[-1].to_i32
      h_val = 0
      v_val = 0
      4.times do |idx|
        top_lo = idx == 3 ? tl : top[2 - idx].to_i32
        left_lo = idx == 3 ? tl : plane[(y0 + 2 - idx) * stride + x0 - 1].to_i32
        h_val += (idx + 1) * (top[4 + idx].to_i32 - top_lo)
        v_val += (idx + 1) * (plane[(y0 + 4 + idx) * stride + x0 - 1].to_i32 - left_lo)
      end
      a = 16 * (plane[(y0 + 7) * stride + x0 - 1].to_i32 + top[7].to_i32)
      b = (34 * h_val + 32) >> 6
      c = (34 * v_val + 32) >> 6
      8.times do |row|
        row_term = a + c * (row - 3) + 16
        8.times do |col|
          pred[row * 8 + col] = ((row_term + b * (col - 3)) >> 5).clamp(0, 255).to_u8
        end
      end
    end
  end
end
