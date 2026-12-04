module Kino::H264
  # Exact ITU-T H.264 Section 8.7 In-Loop Deblocking Filter.
  module Deblock
    # ITU-T H.264 Table 8-16: alpha[indexA]
    ALPHA_TABLE = StaticArray[
      0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
      0, 0, 0, 0, 0, 0, 4, 4, 5, 6,
      7, 8, 9, 10, 12, 13, 15, 17, 20, 22,
      25, 28, 32, 36, 40, 45, 50, 56, 63, 71,
      80, 90, 101, 113, 127, 144, 162, 182, 203, 226,
      255, 255,
    ]

    # ITU-T H.264 Table 8-16: beta[indexB]
    BETA_TABLE = StaticArray[
      0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
      0, 0, 0, 0, 0, 0, 2, 2, 2, 3,
      3, 3, 3, 4, 4, 4, 6, 6, 7, 7,
      8, 8, 9, 9, 10, 10, 11, 11, 12, 12,
      13, 13, 14, 14, 15, 15, 16, 16, 17, 17,
      18, 18,
    ]

    # ITU-T H.264 Table 8-16: tC0[indexA][bS - 1] for bS = 1..3
    TC0_TABLE = StaticArray[
      StaticArray[0, 0, 0], StaticArray[0, 0, 0], StaticArray[0, 0, 0], StaticArray[0, 0, 0],
      StaticArray[0, 0, 0], StaticArray[0, 0, 0], StaticArray[0, 0, 0], StaticArray[0, 0, 0],
      StaticArray[0, 0, 0], StaticArray[0, 0, 0], StaticArray[0, 0, 0], StaticArray[0, 0, 0],
      StaticArray[0, 0, 0], StaticArray[0, 0, 0], StaticArray[0, 0, 0], StaticArray[0, 0, 0],
      StaticArray[0, 0, 0], StaticArray[0, 0, 1], StaticArray[0, 0, 1], StaticArray[0, 0, 1],
      StaticArray[0, 0, 1], StaticArray[0, 1, 1], StaticArray[0, 1, 1], StaticArray[1, 1, 1],
      StaticArray[1, 1, 1], StaticArray[1, 1, 1], StaticArray[1, 1, 1], StaticArray[1, 1, 2],
      StaticArray[1, 1, 2], StaticArray[1, 1, 2], StaticArray[1, 1, 2], StaticArray[1, 2, 3],
      StaticArray[1, 2, 3], StaticArray[2, 2, 3], StaticArray[2, 2, 4], StaticArray[2, 3, 4],
      StaticArray[2, 3, 4], StaticArray[3, 3, 5], StaticArray[3, 4, 6], StaticArray[3, 4, 6],
      StaticArray[4, 5, 7], StaticArray[4, 5, 8], StaticArray[4, 6, 9], StaticArray[5, 7, 10],
      StaticArray[6, 8, 11], StaticArray[6, 8, 13], StaticArray[7, 10, 14], StaticArray[8, 11, 16],
      StaticArray[9, 12, 18], StaticArray[10, 13, 20], StaticArray[11, 15, 23], StaticArray[13, 17, 25],
    ]

    # Holds frame-level metadata required for in-loop deblocking.
    struct Context
      getter y : Pointer(UInt8)
      getter u : Pointer(UInt8)
      getter v : Pointer(UInt8)
      getter stride_y : Int32
      getter stride_c : Int32
      getter mb_w : Int32
      getter mb_h : Int32
      getter mb_qp : Slice(Int32)
      getter mb_intra : Slice(Bool)
      getter mb_slice_id : Slice(Int32)
      getter mb_deblock_idc : Slice(Int32)
      getter mb_alpha_off : Slice(Int32)
      getter mb_beta_off : Slice(Int32)
      getter chroma_qp_offset : Int32
      getter nnz_y : Slice(UInt8)
      getter ref_pic_id : Slice(Int32)
      getter mv_x : Slice(Int16)
      getter mv_y : Slice(Int16)

      def initialize(
        @y : Pointer(UInt8),
        @u : Pointer(UInt8),
        @v : Pointer(UInt8),
        @stride_y : Int32,
        @stride_c : Int32,
        @mb_w : Int32,
        @mb_h : Int32,
        @mb_qp : Slice(Int32),
        @mb_intra : Slice(Bool),
        @mb_slice_id : Slice(Int32),
        @mb_deblock_idc : Slice(Int32),
        @mb_alpha_off : Slice(Int32),
        @mb_beta_off : Slice(Int32),
        @chroma_qp_offset : Int32,
        @nnz_y : Slice(UInt8),
        @ref_pic_id : Slice(Int32),
        @mv_x : Slice(Int16),
        @mv_y : Slice(Int16),
      )
      end
    end

    # Filters all macroblocks in raster order (vertical edges then horizontal edges).
    def self.filter_frame(ctx : Context) : Nil
      ctx.mb_h.times do |mb_y|
        ctx.mb_w.times do |mb_x|
          filter_mb(ctx, mb_x, mb_y)
        end
      end
    end

    private def self.filter_mb(ctx : Context, mb_x : Int32, mb_y : Int32) : Nil
      mb_idx = mb_y * ctx.mb_w + mb_x
      idc = ctx.mb_deblock_idc[mb_idx]
      return if idc == 1

      slice_id = ctx.mb_slice_id[mb_idx]
      filter_left = mb_x > 0 && (idc != 2 || ctx.mb_slice_id[mb_idx - 1] == slice_id)
      filter_top = mb_y > 0 && (idc != 2 || ctx.mb_slice_id[mb_idx - ctx.mb_w] == slice_id)

      filter_mb_luma_v(ctx, mb_x, mb_y, filter_left)
      filter_mb_luma_h(ctx, mb_x, mb_y, filter_top)
      filter_mb_chroma_v(ctx, mb_x, mb_y, filter_left)
      filter_mb_chroma_h(ctx, mb_x, mb_y, filter_top)
    end

    private def self.filter_mb_luma_v(ctx : Context, mb_x : Int32, mb_y : Int32, filter_left : Bool) : Nil
      mb_idx = mb_y * ctx.mb_w + mb_x
      qp_q = ctx.mb_qp[mb_idx]
      alpha_off = ctx.mb_alpha_off[mb_idx]
      beta_off = ctx.mb_beta_off[mb_idx]

      4.times do |edge|
        next if edge == 0 && !filter_left
        qp_p = edge == 0 ? ctx.mb_qp[mb_idx - 1] : qp_q
        qp_av = (qp_p + qp_q + 1) >> 1
        index_a = (qp_av + alpha_off).clamp(0, 51)
        index_b = (qp_av + beta_off).clamp(0, 51)
        alpha = ALPHA_TABLE[index_a]
        beta = BETA_TABLE[index_b]
        next if alpha == 0 || beta == 0

        x4 = mb_x * 4 + edge
        px = mb_x * 16 + edge * 4
        4.times do |blk_y|
          y4 = mb_y * 4 + blk_y
          bs = compute_bs(ctx, x4 - 1, y4, x4, y4, edge == 0)
          next if bs == 0
          py = mb_y * 16 + blk_y * 4
          4.times do |row|
            filter_luma_line(ctx.y + (py + row) * ctx.stride_y + px, 1, bs, alpha, beta, index_a)
          end
        end
      end
    end

    private def self.filter_mb_luma_h(ctx : Context, mb_x : Int32, mb_y : Int32, filter_top : Bool) : Nil
      mb_idx = mb_y * ctx.mb_w + mb_x
      qp_q = ctx.mb_qp[mb_idx]
      alpha_off = ctx.mb_alpha_off[mb_idx]
      beta_off = ctx.mb_beta_off[mb_idx]

      4.times do |edge|
        next if edge == 0 && !filter_top
        qp_p = edge == 0 ? ctx.mb_qp[mb_idx - ctx.mb_w] : qp_q
        qp_av = (qp_p + qp_q + 1) >> 1
        index_a = (qp_av + alpha_off).clamp(0, 51)
        index_b = (qp_av + beta_off).clamp(0, 51)
        alpha = ALPHA_TABLE[index_a]
        beta = BETA_TABLE[index_b]
        next if alpha == 0 || beta == 0

        y4 = mb_y * 4 + edge
        py = mb_y * 16 + edge * 4
        4.times do |blk_x|
          x4 = mb_x * 4 + blk_x
          bs = compute_bs(ctx, x4, y4 - 1, x4, y4, edge == 0)
          next if bs == 0
          px = mb_x * 16 + blk_x * 4
          4.times do |col|
            filter_luma_line(ctx.y + py * ctx.stride_y + px + col, ctx.stride_y, bs, alpha, beta, index_a)
          end
        end
      end
    end

    private def self.filter_mb_chroma_v(ctx : Context, mb_x : Int32, mb_y : Int32, filter_left : Bool) : Nil
      mb_idx = mb_y * ctx.mb_w + mb_x
      qp_q = chroma_qp(ctx.mb_qp[mb_idx], ctx.chroma_qp_offset)
      alpha_off = ctx.mb_alpha_off[mb_idx]
      beta_off = ctx.mb_beta_off[mb_idx]

      2.times do |edge|
        next if edge == 0 && !filter_left
        qp_p = edge == 0 ? chroma_qp(ctx.mb_qp[mb_idx - 1], ctx.chroma_qp_offset) : qp_q
        qp_av = (qp_p + qp_q + 1) >> 1
        index_a = (qp_av + alpha_off).clamp(0, 51)
        index_b = (qp_av + beta_off).clamp(0, 51)
        alpha = ALPHA_TABLE[index_a]
        beta = BETA_TABLE[index_b]
        next if alpha == 0 || beta == 0

        x4 = mb_x * 4 + edge * 2
        cx = mb_x * 8 + edge * 4
        4.times do |blk_y|
          y4 = mb_y * 4 + blk_y
          bs = compute_bs(ctx, x4 - 1, y4, x4, y4, edge == 0)
          next if bs == 0
          cy = mb_y * 8 + blk_y * 2
          2.times do |row|
            off = (cy + row) * ctx.stride_c + cx
            filter_chroma_line(ctx.u + off, 1, bs, alpha, beta, index_a)
            filter_chroma_line(ctx.v + off, 1, bs, alpha, beta, index_a)
          end
        end
      end
    end

    private def self.filter_mb_chroma_h(ctx : Context, mb_x : Int32, mb_y : Int32, filter_top : Bool) : Nil
      mb_idx = mb_y * ctx.mb_w + mb_x
      qp_q = chroma_qp(ctx.mb_qp[mb_idx], ctx.chroma_qp_offset)
      alpha_off = ctx.mb_alpha_off[mb_idx]
      beta_off = ctx.mb_beta_off[mb_idx]

      2.times do |edge|
        next if edge == 0 && !filter_top
        qp_p = edge == 0 ? chroma_qp(ctx.mb_qp[mb_idx - ctx.mb_w], ctx.chroma_qp_offset) : qp_q
        qp_av = (qp_p + qp_q + 1) >> 1
        index_a = (qp_av + alpha_off).clamp(0, 51)
        index_b = (qp_av + beta_off).clamp(0, 51)
        alpha = ALPHA_TABLE[index_a]
        beta = BETA_TABLE[index_b]
        next if alpha == 0 || beta == 0

        y4 = mb_y * 4 + edge * 2
        cy = mb_y * 8 + edge * 4
        4.times do |blk_x|
          x4 = mb_x * 4 + blk_x
          bs = compute_bs(ctx, x4, y4 - 1, x4, y4, edge == 0)
          next if bs == 0
          cx = mb_x * 8 + blk_x * 2
          2.times do |col|
            off = cy * ctx.stride_c + cx + col
            filter_chroma_line(ctx.u + off, ctx.stride_c, bs, alpha, beta, index_a)
            filter_chroma_line(ctx.v + off, ctx.stride_c, bs, alpha, beta, index_a)
          end
        end
      end
    end

    @[AlwaysInline]
    private def self.chroma_qp(luma_qp : Int32, offset : Int32) : Int32
      Transform::CHROMA_QP[(luma_qp + offset).clamp(0, 51)]
    end

    private def self.compute_bs(ctx : Context, px4 : Int32, py4 : Int32, qx4 : Int32, qy4 : Int32, mb_edge : Bool) : Int32
      mb_p = (py4 >> 2) * ctx.mb_w + (px4 >> 2)
      mb_q = (qy4 >> 2) * ctx.mb_w + (qx4 >> 2)
      if ctx.mb_intra[mb_p] || ctx.mb_intra[mb_q]
        return mb_edge ? 4 : 3
      end

      w4 = ctx.mb_w * 4
      idx_p = py4 * w4 + px4
      idx_q = qy4 * w4 + qx4
      return 2 if ctx.nnz_y[idx_p] > 0_u8 || ctx.nnz_y[idx_q] > 0_u8
      return 1 if ctx.ref_pic_id[idx_p] != ctx.ref_pic_id[idx_q]
      return 1 if (ctx.mv_x[idx_p].to_i32 - ctx.mv_x[idx_q].to_i32).abs >= 4
      return 1 if (ctx.mv_y[idx_p].to_i32 - ctx.mv_y[idx_q].to_i32).abs >= 4
      0
    end

    # Filters one 8-sample luma edge line (`ptr` points at `q0`, `step` is sample stride).
    private def self.filter_luma_line(ptr : Pointer(UInt8), step : Int32, bs : Int32, alpha : Int32, beta : Int32, index_a : Int32) : Nil
      p0 = ptr[-step].to_i32
      q0 = ptr[0].to_i32
      return unless (p0 - q0).abs < alpha

      p1 = ptr[-2 * step].to_i32
      q1 = ptr[step].to_i32
      return unless (p1 - p0).abs < beta && (q1 - q0).abs < beta

      p2 = ptr[-3 * step].to_i32
      q2 = ptr[2 * step].to_i32
      ap = (p2 - p0).abs < beta
      aq = (q2 - q0).abs < beta

      if bs == 4
        filter_luma_strong(ptr, step, p0, p1, p2, q0, q1, q2, ap, aq, alpha)
      else
        filter_luma_normal(ptr, step, p0, p1, p2, q0, q1, q2, ap, aq, TC0_TABLE[index_a][bs - 1])
      end
    end

    private def self.filter_luma_normal(
      ptr : Pointer(UInt8),
      step : Int32,
      p0 : Int32,
      p1 : Int32,
      p2 : Int32,
      q0 : Int32,
      q1 : Int32,
      q2 : Int32,
      ap : Bool,
      aq : Bool,
      tc0 : Int32,
    ) : Nil
      tc = tc0 + (ap ? 1 : 0) + (aq ? 1 : 0)
      delta = ((((q0 - p0) << 2) + (p1 - q1) + 4) >> 3).clamp(-tc, tc)
      ptr[-step] = (p0 + delta).clamp(0, 255).to_u8
      ptr[0] = (q0 - delta).clamp(0, 255).to_u8

      avg = (p0 + q0 + 1) >> 1
      if ap
        dp1 = ((p2 + avg - (p1 << 1)) >> 1).clamp(-tc0, tc0)
        ptr[-2 * step] = (p1 + dp1).to_u8
      end
      if aq
        dq1 = ((q2 + avg - (q1 << 1)) >> 1).clamp(-tc0, tc0)
        ptr[step] = (q1 + dq1).to_u8
      end
    end

    private def self.filter_luma_strong(
      ptr : Pointer(UInt8),
      step : Int32,
      p0 : Int32,
      p1 : Int32,
      p2 : Int32,
      q0 : Int32,
      q1 : Int32,
      q2 : Int32,
      ap : Bool,
      aq : Bool,
      alpha : Int32,
    ) : Nil
      small_gap = (p0 - q0).abs < ((alpha >> 2) + 2)
      if ap && small_gap
        p3 = ptr[-4 * step].to_i32
        ptr[-step] = ((p2 + 2 * p1 + 2 * p0 + 2 * q0 + q1 + 4) >> 3).to_u8
        ptr[-2 * step] = ((p2 + p1 + p0 + q0 + 2) >> 2).to_u8
        ptr[-3 * step] = ((2 * p3 + 3 * p2 + p1 + p0 + q0 + 4) >> 3).to_u8
      else
        ptr[-step] = ((2 * p1 + p0 + q1 + 2) >> 2).to_u8
      end

      if aq && small_gap
        q3 = ptr[3 * step].to_i32
        ptr[0] = ((p1 + 2 * p0 + 2 * q0 + 2 * q1 + q2 + 4) >> 3).to_u8
        ptr[step] = ((p0 + q0 + q1 + q2 + 2) >> 2).to_u8
        ptr[2 * step] = ((2 * q3 + 3 * q2 + q1 + q0 + p0 + 4) >> 3).to_u8
      else
        ptr[0] = ((2 * q1 + q0 + p1 + 2) >> 2).to_u8
      end
    end

    # Filters one 4-sample chroma edge line (`ptr` points at `q0`, `step` is sample stride).
    private def self.filter_chroma_line(ptr : Pointer(UInt8), step : Int32, bs : Int32, alpha : Int32, beta : Int32, index_a : Int32) : Nil
      p0 = ptr[-step].to_i32
      q0 = ptr[0].to_i32
      return unless (p0 - q0).abs < alpha

      p1 = ptr[-2 * step].to_i32
      q1 = ptr[step].to_i32
      return unless (p1 - p0).abs < beta && (q1 - q0).abs < beta

      if bs == 4
        ptr[-step] = ((2 * p1 + p0 + q1 + 2) >> 2).to_u8
        ptr[0] = ((2 * q1 + q0 + p1 + 2) >> 2).to_u8
      else
        tc = TC0_TABLE[index_a][bs - 1] + 1
        delta = ((((q0 - p0) << 2) + (p1 - q1) + 4) >> 3).clamp(-tc, tc)
        ptr[-step] = (p0 + delta).clamp(0, 255).to_u8
        ptr[0] = (q0 - delta).clamp(0, 255).to_u8
      end
    end
  end
end
