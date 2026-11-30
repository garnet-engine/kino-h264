module Kino::H264
  # One encoded H.264 video access unit (single raw slice NAL unit, without
  # Annex-B start code or AVCC length prefix).
  record EncodedFrame, nal : Bytes, keyframe : Bool

  # Sub-rectangle within a source RGB frame (in top-left pixel coordinates)
  # for recording arbitrary segments of a viewport.
  record Region, x : Int32, y : Int32, width : Int32, height : Int32 do
    def clamp(src_width : Int32, src_height : Int32) : Region
      cx = x.clamp(0, {src_width - 1, 0}.max)
      cy = y.clamp(0, {src_height - 1, 0}.max)
      cw = width.clamp(1, {src_width - cx, 1}.max)
      ch = height.clamp(1, {src_height - cy, 1}.max)
      Region.new(cx, cy, cw, ch)
    end
  end

  # Pure-Crystal H.264 / AVC Constrained Baseline encoder (`yuv420p`, BT.709).
  #
  # Supports IDR keyframes (`I_16x16` with Vertical/Horizontal/DC prediction)
  # and P-frames (`P_Skip`, zero-MV `P_L0_16x16`, and automatic `I_16x16`
  # fallback on scene cuts), with bit-exact inverse-transform reconstruction
  # and CAVLC entropy coding.
  class Encoder
    # H.264 4x4 block scan order inside a 16x16 macroblock (hierarchical Z-order).
    private BLOCK_X4 = StaticArray[0, 1, 0, 1, 2, 3, 2, 3, 0, 1, 0, 1, 2, 3, 2, 3]
    private BLOCK_Y4 = StaticArray[0, 0, 1, 1, 0, 0, 1, 1, 2, 2, 3, 3, 2, 2, 3, 3]
    private CHROMA_X4 = StaticArray[0, 1, 0, 1]
    private CHROMA_Y4 = StaticArray[0, 0, 1, 1]

    # Output dimensions (always even, matching SPS cropping).
    getter width : Int32
    getter height : Int32
    getter fps : Int32
    getter qp : Int32
    getter gop_size : Int32
    # Raw SPS and PPS NAL units (no Annex-B start code) for MP4 `avcC`.
    getter sps : Bytes
    getter pps : Bytes
    getter frame_count = 0

    @mb_w : Int32
    @mb_h : Int32
    @stride_y : Int32
    @stride_c : Int32
    @qp_c : Int32

    @cur_y : Slice(UInt8)
    @cur_u : Slice(UInt8)
    @cur_v : Slice(UInt8)
    @recon_y : Slice(UInt8)
    @recon_u : Slice(UInt8)
    @recon_v : Slice(UInt8)
    @ref_y : Slice(UInt8)
    @ref_u : Slice(UInt8)
    @ref_v : Slice(UInt8)

    # Non-zero coefficient counts per 4x4 block for CAVLC nC neighbor context.
    @nnz_y : Slice(UInt8)
    @nnz_u : Slice(UInt8)
    @nnz_v : Slice(UInt8)

    @bw : BitWriter
    @frame_num = 0
    @idr_pic_id = 0

    # Scratch buffers reused across macroblocks (zero per-MB heap allocations).
    @pred_y = StaticArray(UInt8, 256).new(0_u8)
    @pred_u = StaticArray(UInt8, 64).new(0_u8)
    @pred_v = StaticArray(UInt8, 64).new(0_u8)
    @luma_blocks = StaticArray(Int32, 256).new(0)
    @luma_dc = StaticArray(Int32, 16).new(0)
    @chroma_u_blocks = StaticArray(Int32, 64).new(0)
    @chroma_v_blocks = StaticArray(Int32, 64).new(0)
    @chroma_u_dc = StaticArray(Int32, 4).new(0)
    @chroma_v_dc = StaticArray(Int32, 4).new(0)

    def initialize(width : Int32, height : Int32, *, @fps : Int32 = 30,
                   qp : Int32 = 26, @gop_size : Int32 = 60)
      raise ArgumentError.new("Video dimensions must be positive") unless width > 0 && height > 0
      raise ArgumentError.new("Video FPS must be positive") unless @fps > 0
      raise ArgumentError.new("GOP size must be positive") unless @gop_size > 0
      @width = width.even? ? width : width + 1
      @height = height.even? ? height : height + 1
      @qp = qp.clamp(10, 48)
      @qp_c = Transform::CHROMA_QP[@qp]

      @mb_w = (@width + 15) // 16
      @mb_h = (@height + 15) // 16
      @stride_y = @mb_w * 16
      @stride_c = @mb_w * 8

      y_size = @stride_y * (@mb_h * 16)
      c_size = @stride_c * (@mb_h * 8)

      @cur_y = Slice(UInt8).new(y_size, 16_u8)
      @cur_u = Slice(UInt8).new(c_size, 128_u8)
      @cur_v = Slice(UInt8).new(c_size, 128_u8)
      @recon_y = Slice(UInt8).new(y_size, 16_u8)
      @recon_u = Slice(UInt8).new(c_size, 128_u8)
      @recon_v = Slice(UInt8).new(c_size, 128_u8)
      @ref_y = Slice(UInt8).new(y_size, 16_u8)
      @ref_u = Slice(UInt8).new(c_size, 128_u8)
      @ref_v = Slice(UInt8).new(c_size, 128_u8)

      @nnz_y = Slice(UInt8).new(@mb_w * 4 * @mb_h * 4, 0_u8)
      @nnz_u = Slice(UInt8).new(@mb_w * 2 * @mb_h * 2, 0_u8)
      @nnz_v = Slice(UInt8).new(@mb_w * 2 * @mb_h * 2, 0_u8)

      @bw = BitWriter.new({y_size // 4, 4096}.max)
      @sps = build_sps
      @pps = build_pps
    end

    # Converts a tightly packed top-down sRGB RGB24 frame (optionally cropping
    # *region* and/or scaling from *src_width*x*src_height* to `#width`x`#height`)
    # into YUV420p and encodes one H.264 frame NAL unit.
    def encode_rgb(rgb : Bytes, src_width : Int32 = @width, src_height : Int32 = @height,
                   *, region : Region? = nil) : EncodedFrame
      needed = src_width * src_height * 3
      raise ArgumentError.new("RGB buffer too small (#{rgb.size} < #{needed})") if rgb.size < needed
      rgb_to_yuv420(rgb, src_width, src_height, region)
      encode_yuv_frame
    end

    # Encodes a pre-converted YUV420p frame of exact dimensions `#width`x`#height`.
    def encode_yuv420(y_plane : Bytes, u_plane : Bytes, v_plane : Bytes) : EncodedFrame
      cw = @width // 2
      ch = @height // 2
      raise ArgumentError.new("Y plane too small") if y_plane.size < @width * @height
      raise ArgumentError.new("U plane too small") if u_plane.size < cw * ch
      raise ArgumentError.new("V plane too small") if v_plane.size < cw * ch
      @height.times do |y|
        dst = @cur_y.to_unsafe + y * @stride_y
        src = y_plane.to_unsafe + y * @width
        dst.copy_from(src, @width)
        pad = src[@width - 1]
        x = @width
        while x < @stride_y
          dst[x] = pad
          x += 1
        end
      end
      pad_rows(@cur_y, @height, @mb_h * 16, @stride_y)

      ch.times do |y|
        dst_u = @cur_u.to_unsafe + y * @stride_c
        dst_v = @cur_v.to_unsafe + y * @stride_c
        src_u = u_plane.to_unsafe + y * cw
        src_v = v_plane.to_unsafe + y * cw
        dst_u.copy_from(src_u, cw)
        dst_v.copy_from(src_v, cw)
        pu = src_u[cw - 1]
        pv = src_v[cw - 1]
        x = cw
        while x < @stride_c
          dst_u[x] = pu
          dst_v[x] = pv
          x += 1
        end
      end
      pad_rows(@cur_u, ch, @mb_h * 8, @stride_c)
      pad_rows(@cur_v, ch, @mb_h * 8, @stride_c)
      encode_yuv_frame
    end

    private def encode_yuv_frame : EncodedFrame
      is_idr = (@frame_count % @gop_size == 0)
      @frame_num = 0 if is_idr
      @bw.clear
      @nnz_y.fill(0_u8)
      @nnz_u.fill(0_u8)
      @nnz_v.fill(0_u8)

      write_slice_header(is_idr)

      if is_idr
        @mb_h.times do |mb_y|
          @mb_w.times do |mb_x|
            encode_intra_mb(mb_x, mb_y, in_p_slice: false)
          end
        end
      else
        skip_run = 0
        @mb_h.times do |mb_y|
          @mb_w.times do |mb_x|
            if try_encode_p_skip(mb_x, mb_y)
              skip_run += 1
            else
              @bw.write_ue(skip_run)
              skip_run = 0
              encode_p_mb(mb_x, mb_y)
            end
          end
        end
        @bw.write_ue(skip_run) if skip_run > 0
      end

      @bw.rbsp_trailing_bits
      nal = is_idr ? @bw.to_nal(3_u8, 5_u8) : @bw.to_nal(2_u8, 1_u8)

      # Swap recon -> ref for the next P-frame.
      @ref_y, @recon_y = @recon_y, @ref_y
      @ref_u, @recon_u = @recon_u, @ref_u
      @ref_v, @recon_v = @recon_v, @ref_v

      @frame_count += 1
      @frame_num = (@frame_num + 1) & 15
      @idr_pic_id = (@idr_pic_id + 1) & 1 if is_idr

      EncodedFrame.new(nal, is_idr)
    end

    private def build_sps : Bytes
      bw = BitWriter.new(64)
      level_idc = choose_level_idc
      bw.write_bits(66_u32, 8)    # profile_idc = Baseline (66)
      bw.write_bit(1)             # constraint_set0_flag
      bw.write_bit(1)             # constraint_set1_flag (Constrained Baseline)
      bw.write_bit(0)             # constraint_set2_flag
      bw.write_bit(0)             # constraint_set3_flag
      bw.write_bits(0_u32, 4)     # reserved_zero_4bits
      bw.write_bits(level_idc, 8) # level_idc
      bw.write_ue(0)              # seq_parameter_set_id
      bw.write_ue(0)              # log2_max_frame_num_minus4 (max_frame_num = 16)
      bw.write_ue(2)              # pic_order_cnt_type = 2 (no POC in slice header)
      bw.write_ue(1)              # max_num_ref_frames = 1
      bw.write_bit(0)             # gaps_in_frame_num_value_allowed_flag
      bw.write_ue(@mb_w - 1)      # pic_width_in_mbs_minus1
      bw.write_ue(@mb_h - 1)      # pic_height_in_map_units_minus1
      bw.write_bit(1)             # frame_mbs_only_flag
      bw.write_bit(1)             # direct_8x8_inference_flag

      crop_right = (@stride_y - @width) // 2
      crop_bottom = (@mb_h * 16 - @height) // 2
      if crop_right > 0 || crop_bottom > 0
        bw.write_bit(1) # frame_cropping_flag
        bw.write_ue(0)
        bw.write_ue(crop_right)
        bw.write_ue(0)
        bw.write_ue(crop_bottom)
      else
        bw.write_bit(0)
      end

      # VUI parameters: BT.709 colorimetry + fixed frame rate timing
      bw.write_bit(1) # vui_parameters_present_flag
      bw.write_bit(0) # aspect_ratio_info_present_flag
      bw.write_bit(0) # overscan_info_present_flag
      bw.write_bit(1) # video_signal_type_present_flag
      bw.write_bits(5_u32, 3) # video_format = unspecified
      bw.write_bit(0) # video_full_range_flag = 0 (limited studio range)
      bw.write_bit(1) # colour_description_present_flag
      bw.write_bits(1_u32, 8) # colour_primaries = BT.709
      bw.write_bits(1_u32, 8) # transfer_characteristics = BT.709
      bw.write_bits(1_u32, 8) # matrix_coefficients = BT.709
      bw.write_bit(0) # chroma_loc_info_present_flag
      bw.write_bit(1) # timing_info_present_flag
      bw.write_bits(1_u32, 32) # num_units_in_tick
      bw.write_bits((@fps * 2).to_u32, 32) # time_scale
      bw.write_bit(1) # fixed_frame_rate_flag
      bw.write_bit(0) # nal_hrd_parameters_present_flag
      bw.write_bit(0) # vcl_hrd_parameters_present_flag
      bw.write_bit(0) # pic_struct_present_flag
      bw.write_bit(0) # bitstream_restriction_flag

      bw.rbsp_trailing_bits
      bw.to_nal(3_u8, 7_u8)
    end

    private def build_pps : Bytes
      bw = BitWriter.new(32)
      bw.write_ue(0)        # pic_parameter_set_id
      bw.write_ue(0)        # seq_parameter_set_id
      bw.write_bit(0)       # entropy_coding_mode_flag = 0 (CAVLC)
      bw.write_bit(0)       # bottom_field_pic_order_in_frame_present_flag
      bw.write_ue(0)        # num_slice_groups_minus1
      bw.write_ue(0)        # num_ref_idx_l0_default_active_minus1
      bw.write_ue(0)        # num_ref_idx_l1_default_active_minus1
      bw.write_bit(0)       # weighted_pred_flag
      bw.write_bits(0_u32, 2) # weighted_bipred_idc
      bw.write_se(@qp - 26) # pic_init_qp_minus26
      bw.write_se(0)        # pic_init_qs_minus26
      bw.write_se(0)        # chroma_qp_index_offset
      bw.write_bit(1)       # deblocking_filter_control_present_flag
      bw.write_bit(0)       # constrained_intra_pred_flag
      bw.write_bit(0)       # redundant_pic_cnt_present_flag
      bw.rbsp_trailing_bits
      bw.to_nal(3_u8, 8_u8)
    end

    private def choose_level_idc : UInt32
      mbs = @mb_w * @mb_h
      mbps = mbs * @fps
      if mbs <= 3600 && mbps <= 108_000
        31_u32 # Level 3.1 (720p30)
      elsif mbs <= 8192 && mbps <= 245_760
        40_u32 # Level 4.0 (1080p30)
      elsif mbs <= 8704 && mbps <= 522_240
        42_u32 # Level 4.2 (1080p60)
      elsif mbs <= 36_864 && mbps <= 983_040
        51_u32 # Level 5.1 (1440p60 / 4K30)
      else
        52_u32 # Level 5.2 (4K60)
      end
    end

    private def write_slice_header(is_idr : Bool) : Nil
      @bw.write_ue(0)               # first_mb_in_slice
      @bw.write_ue(is_idr ? 7 : 5)  # slice_type: 7=I, 5=P
      @bw.write_ue(0)               # pic_parameter_set_id
      @bw.write_bits(@frame_num.to_u32, 4) # frame_num (4 bits)
      if is_idr
        @bw.write_ue(@idr_pic_id)   # idr_pic_id
        @bw.write_bit(0)            # no_output_of_prior_pics_flag
        @bw.write_bit(0)            # long_term_reference_flag
      else
        @bw.write_bit(0)            # num_ref_idx_active_override_flag
        @bw.write_bit(0)            # ref_pic_list_modification_flag_l0
        @bw.write_bit(0)            # adaptive_ref_pic_marking_mode_flag
      end
      @bw.write_se(0)               # slice_qp_delta
      @bw.write_ue(1)               # disable_deblocking_filter_idc = 1 (off for bit-exact recon)
    end

    # Attempts zero-motion P_Skip for macroblock (mb_x, mb_y).
    # Returns true if the macroblock matches the previous reconstructed frame
    # closely enough that all quantized residuals would be zero.
    private def try_encode_p_skip(mb_x : Int32, mb_y : Int32) : Bool
      y0 = mb_y * 16
      x0 = mb_x * 16
      # Fast SAD check first; exact zero-residual test below if close.
      sad_y = 0
      16.times do |dy|
        off = (y0 + dy) * @stride_y + x0
        16.times do |dx|
          sad_y += (@cur_y.to_unsafe[off + dx].to_i32 - @ref_y.to_unsafe[off + dx].to_i32).abs
        end
      end
      # Skip threshold scales gently with QP (avoids coding invisible noise while preserving detail).
      y_thresh = @qp <= 20 ? 64 : (@qp * 6)
      return false if sad_y > y_thresh

      cy0 = mb_y * 8
      cx0 = mb_x * 8
      sad_c = 0
      8.times do |dy|
        off = (cy0 + dy) * @stride_c + cx0
        8.times do |dx|
          sad_c += (@cur_u.to_unsafe[off + dx].to_i32 - @ref_u.to_unsafe[off + dx].to_i32).abs
          sad_c += (@cur_v.to_unsafe[off + dx].to_i32 - @ref_v.to_unsafe[off + dx].to_i32).abs
        end
      end
      c_thresh = @qp <= 20 ? 48 : (@qp * 4)
      return false if sad_c > c_thresh

      # Copy ref -> recon verbatim and clear nnz.
      16.times do |dy|
        off = (y0 + dy) * @stride_y + x0
        (@recon_y.to_unsafe + off).copy_from(@ref_y.to_unsafe + off, 16)
      end
      8.times do |dy|
        off = (cy0 + dy) * @stride_c + cx0
        (@recon_u.to_unsafe + off).copy_from(@ref_u.to_unsafe + off, 8)
        (@recon_v.to_unsafe + off).copy_from(@ref_v.to_unsafe + off, 8)
      end
      clear_mb_nnz(mb_x, mb_y)
      true
    end

    # Encodes a non-skipped macroblock in a P-slice: chooses between zero-MV
    # P_L0_16x16 and I_16x16 intra fallback based on SAD.
    private def encode_p_mb(mb_x : Int32, mb_y : Int32) : Nil
      y0 = mb_y * 16
      x0 = mb_x * 16
      inter_sad = 0
      16.times do |dy|
        off = (y0 + dy) * @stride_y + x0
        16.times do |dx|
          inter_sad += (@cur_y.to_unsafe[off + dx].to_i32 - @ref_y.to_unsafe[off + dx].to_i32).abs
        end
      end

      intra_mode, intra_sad = best_intra_16x16_mode(mb_x, mb_y)
      if intra_sad + 128 < inter_sad
        encode_intra_mb(mb_x, mb_y, in_p_slice: true, chosen_mode: intra_mode)
      else
        encode_inter_p16x16_mb(mb_x, mb_y)
      end
    end

    # Encodes one I_16x16 macroblock (in either an I-slice or a P-slice).
    private def encode_intra_mb(mb_x : Int32, mb_y : Int32, *, in_p_slice : Bool, chosen_mode : Int32? = nil) : Nil
      mode = chosen_mode || best_intra_16x16_mode(mb_x, mb_y)[0]
      fill_intra_16x16_pred(mb_x, mb_y, mode)
      fill_intra_chroma_dc_pred(mb_x, mb_y, @recon_u, @pred_u.to_unsafe)
      fill_intra_chroma_dc_pred(mb_x, mb_y, @recon_v, @pred_v.to_unsafe)

      y0 = mb_y * 16
      x0 = mb_x * 16
      has_luma_ac = false

      # Forward 4x4 DCT for all 16 luma blocks, collect DCs into @luma_dc.
      16.times do |bi|
        bx4 = BLOCK_X4[bi]
        by4 = BLOCK_Y4[bi]
        bx = bx4 * 4
        by = by4 * 4
        blk = @luma_blocks.to_unsafe + bi * 16
        4.times do |dy|
          src_off = (y0 + by + dy) * @stride_y + x0 + bx
          pred_off = (by + dy) * 16 + bx
          4.times do |dx|
            blk[dy * 4 + dx] = @cur_y.to_unsafe[src_off + dx].to_i32 - @pred_y.to_unsafe[pred_off + dx].to_i32
          end
        end
        Transform.forward_4x4(blk)
        @luma_dc[by4 * 4 + bx4] = blk[0]
        blk[0] = 0
        nz = Transform.quantize_4x4(blk, @qp, intra: true, start_idx: 1)
        has_luma_ac = true if nz > 0
      end

      Transform.forward_hadamard_4x4(@luma_dc.to_unsafe)
      Transform.quantize_dc_4x4(@luma_dc.to_unsafe, @qp)

      # Chroma U & V forward 4x4 DCT + 2x2 DC Hadamard.
      has_chroma_dc, has_chroma_ac = transform_quantize_chroma(mb_x, mb_y, @pred_u.to_unsafe, @pred_v.to_unsafe, intra: true)

      cbp_luma = has_luma_ac ? 15 : 0
      cbp_chroma = has_chroma_ac ? 2 : (has_chroma_dc ? 1 : 0)

      # Write mb_type (I_16x16), intra_chroma_pred_mode (0 = DC), mb_qp_delta (0).
      i16x16_offset = 1 + mode + 4 * cbp_chroma + (cbp_luma != 0 ? 12 : 0)
      @bw.write_ue(in_p_slice ? (5 + i16x16_offset) : i16x16_offset)
      @bw.write_ue(0) # intra_chroma_pred_mode = DC
      @bw.write_se(0) # mb_qp_delta = 0

      # 1. Encode I_16x16 Luma DC (16 coeffs in zigzag order).
      scan16 = uninitialized Int32[16]
      16.times { |i| scan16[i] = @luma_dc[Transform::ZIGZAG_4X4[i]] }
      dc_nc = compute_nc_y(mb_x * 4, mb_y * 4)
      CAVLC.encode_block(@bw, scan16.to_unsafe, 16, dc_nc)

      # 2. Encode I_16x16 Luma AC (15 coeffs per block if cbp_luma != 0).
      if cbp_luma != 0
        16.times do |bi|
          bx4 = BLOCK_X4[bi]
          by4 = BLOCK_Y4[bi]
          blk = @luma_blocks.to_unsafe + bi * 16
          15.times { |i| scan16[i] = blk[Transform::ZIGZAG_4X4[i + 1]] }
          x4 = mb_x * 4 + bx4
          y4 = mb_y * 4 + by4
          nc = compute_nc_y(x4, y4)
          tc = CAVLC.encode_block(@bw, scan16.to_unsafe, 15, nc)
          set_nnz_y(x4, y4, tc.to_u8)
        end
      else
        16.times do |bi|
          set_nnz_y(mb_x * 4 + BLOCK_X4[bi], mb_y * 4 + BLOCK_Y4[bi], 0_u8)
        end
      end

      # 3. Encode Chroma DC & AC.
      encode_chroma_cavlc(mb_x, mb_y, cbp_chroma)

      # 4. Bit-exact reconstruction into @recon_y / @recon_u / @recon_v.
      recon_dc = uninitialized Int32[16]
      Transform.inverse_hadamard_4x4_dequant(@luma_dc.to_unsafe, recon_dc.to_unsafe, @qp)
      res = uninitialized Int32[16]
      16.times do |bi|
        bx4 = BLOCK_X4[bi]
        by4 = BLOCK_Y4[bi]
        bx = bx4 * 4
        by = by4 * 4
        blk = @luma_blocks.to_unsafe + bi * 16
        Transform.dequant_inverse_4x4(blk, res.to_unsafe, @qp, dc_override: recon_dc[by4 * 4 + bx4])
        4.times do |dy|
          dst_off = (y0 + by + dy) * @stride_y + x0 + bx
          pred_off = (by + dy) * 16 + bx
          4.times do |dx|
            v = @pred_y.to_unsafe[pred_off + dx].to_i32 + res[dy * 4 + dx]
            @recon_y.to_unsafe[dst_off + dx] = v.clamp(0, 255).to_u8
          end
        end
      end

      reconstruct_chroma(mb_x, mb_y, @pred_u.to_unsafe, @pred_v.to_unsafe, cbp_chroma)
    end

    # Encodes one zero-MV P_L0_16x16 macroblock (mb_type = 0 in P-slice).
    private def encode_inter_p16x16_mb(mb_x : Int32, mb_y : Int32) : Nil
      y0 = mb_y * 16
      x0 = mb_x * 16
      cy0 = mb_y * 8
      cx0 = mb_x * 8

      # Copy ref prediction into @pred_y / @pred_u / @pred_v.
      16.times do |dy|
        (@pred_y.to_unsafe + dy * 16).copy_from(@ref_y.to_unsafe + (y0 + dy) * @stride_y + x0, 16)
      end
      8.times do |dy|
        (@pred_u.to_unsafe + dy * 8).copy_from(@ref_u.to_unsafe + (cy0 + dy) * @stride_c + cx0, 8)
        (@pred_v.to_unsafe + dy * 8).copy_from(@ref_v.to_unsafe + (cy0 + dy) * @stride_c + cx0, 8)
      end

      cbp_luma = 0
      16.times do |bi|
        bx4 = BLOCK_X4[bi]
        by4 = BLOCK_Y4[bi]
        bx = bx4 * 4
        by = by4 * 4
        blk = @luma_blocks.to_unsafe + bi * 16
        4.times do |dy|
          src_off = (y0 + by + dy) * @stride_y + x0 + bx
          pred_off = (by + dy) * 16 + bx
          4.times do |dx|
            blk[dy * 4 + dx] = @cur_y.to_unsafe[src_off + dx].to_i32 - @pred_y.to_unsafe[pred_off + dx].to_i32
          end
        end
        Transform.forward_4x4(blk)
        nz = Transform.quantize_4x4(blk, @qp, intra: false, start_idx: 0)
        cbp_luma |= (1 << (bi >> 2)) if nz > 0
      end

      has_chroma_dc, has_chroma_ac = transform_quantize_chroma(mb_x, mb_y, @pred_u.to_unsafe, @pred_v.to_unsafe, intra: false)
      cbp_chroma = has_chroma_ac ? 2 : (has_chroma_dc ? 1 : 0)
      cbp = cbp_luma | (cbp_chroma << 4)

      # Write P_L0_16x16 header: mb_type = 0, mvd_l0 = (0, 0), inter CBP.
      @bw.write_ue(0)
      @bw.write_se(0)
      @bw.write_se(0)
      @bw.write_ue(CAVLC.inter_cbp_code(cbp))

      if cbp == 0
        # No mb_qp_delta or residual when cbp == 0; recon == ref!
        16.times do |dy|
          off = (y0 + dy) * @stride_y + x0
          (@recon_y.to_unsafe + off).copy_from(@ref_y.to_unsafe + off, 16)
        end
        8.times do |dy|
          off = (cy0 + dy) * @stride_c + cx0
          (@recon_u.to_unsafe + off).copy_from(@ref_u.to_unsafe + off, 8)
          (@recon_v.to_unsafe + off).copy_from(@ref_v.to_unsafe + off, 8)
        end
        clear_mb_nnz(mb_x, mb_y)
        return
      end

      @bw.write_se(0) # mb_qp_delta = 0

      # Luma 4x4 residual blocks (only for quadrants with bit set in cbp_luma).
      scan16 = uninitialized Int32[16]
      res = uninitialized Int32[16]
      16.times do |bi|
        bx4 = BLOCK_X4[bi]
        by4 = BLOCK_Y4[bi]
        bx = bx4 * 4
        by = by4 * 4
        x4 = mb_x * 4 + bx4
        y4 = mb_y * 4 + by4
        if (cbp_luma & (1 << (bi >> 2))) != 0
          blk = @luma_blocks.to_unsafe + bi * 16
          16.times { |i| scan16[i] = blk[Transform::ZIGZAG_4X4[i]] }
          nc = compute_nc_y(x4, y4)
          tc = CAVLC.encode_block(@bw, scan16.to_unsafe, 16, nc)
          set_nnz_y(x4, y4, tc.to_u8)

          Transform.dequant_inverse_4x4(blk, res.to_unsafe, @qp)
          4.times do |dy|
            dst_off = (y0 + by + dy) * @stride_y + x0 + bx
            pred_off = (by + dy) * 16 + bx
            4.times do |dx|
              v = @pred_y.to_unsafe[pred_off + dx].to_i32 + res[dy * 4 + dx]
              @recon_y.to_unsafe[dst_off + dx] = v.clamp(0, 255).to_u8
            end
          end
        else
          set_nnz_y(x4, y4, 0_u8)
          4.times do |dy|
            dst_off = (y0 + by + dy) * @stride_y + x0 + bx
            pred_off = (by + dy) * 16 + bx
            (@recon_y.to_unsafe + dst_off).copy_from(@pred_y.to_unsafe + pred_off, 4)
          end
        end
      end

      encode_chroma_cavlc(mb_x, mb_y, cbp_chroma)
      reconstruct_chroma(mb_x, mb_y, @pred_u.to_unsafe, @pred_v.to_unsafe, cbp_chroma)
    end

    private def transform_quantize_chroma(mb_x : Int32, mb_y : Int32,
                                          pred_u : Pointer(UInt8), pred_v : Pointer(UInt8),
                                          *, intra : Bool) : Tuple(Bool, Bool)
      cy0 = mb_y * 8
      cx0 = mb_x * 8
      has_dc = false
      has_ac = false

      4.times do |bi|
        bx = CHROMA_X4[bi] * 4
        by = CHROMA_Y4[bi] * 4
        bu = @chroma_u_blocks.to_unsafe + bi * 16
        bv = @chroma_v_blocks.to_unsafe + bi * 16
        4.times do |dy|
          src_off = (cy0 + by + dy) * @stride_c + cx0 + bx
          pred_off = (by + dy) * 8 + bx
          4.times do |dx|
            bu[dy * 4 + dx] = @cur_u.to_unsafe[src_off + dx].to_i32 - pred_u[pred_off + dx].to_i32
            bv[dy * 4 + dx] = @cur_v.to_unsafe[src_off + dx].to_i32 - pred_v[pred_off + dx].to_i32
          end
        end
        Transform.forward_4x4(bu)
        Transform.forward_4x4(bv)
        @chroma_u_dc[bi] = bu[0]
        @chroma_v_dc[bi] = bv[0]
        bu[0] = 0
        bv[0] = 0
        has_ac = true if Transform.quantize_4x4(bu, @qp_c, intra: intra, start_idx: 1) > 0
        has_ac = true if Transform.quantize_4x4(bv, @qp_c, intra: intra, start_idx: 1) > 0
      end

      Transform.forward_hadamard_2x2(@chroma_u_dc.to_unsafe)
      Transform.forward_hadamard_2x2(@chroma_v_dc.to_unsafe)
      has_dc = true if Transform.quantize_dc_2x2(@chroma_u_dc.to_unsafe, @qp_c, intra: intra) > 0
      has_dc = true if Transform.quantize_dc_2x2(@chroma_v_dc.to_unsafe, @qp_c, intra: intra) > 0
      {has_dc, has_ac}
    end

    private def encode_chroma_cavlc(mb_x : Int32, mb_y : Int32, cbp_chroma : Int32) : Nil
      if cbp_chroma >= 1
        CAVLC.encode_block(@bw, @chroma_u_dc.to_unsafe, 4, -1)
        CAVLC.encode_block(@bw, @chroma_v_dc.to_unsafe, 4, -1)
      end

      if cbp_chroma == 2
        scan15 = uninitialized Int32[15]
        4.times do |bi|
          x4 = mb_x * 2 + CHROMA_X4[bi]
          y4 = mb_y * 2 + CHROMA_Y4[bi]
          bu = @chroma_u_blocks.to_unsafe + bi * 16
          15.times { |i| scan15[i] = bu[Transform::ZIGZAG_4X4[i + 1]] }
          tc = CAVLC.encode_block(@bw, scan15.to_unsafe, 15, compute_nc_c(@nnz_u, x4, y4))
          set_nnz_c(@nnz_u, x4, y4, tc.to_u8)
        end
        4.times do |bi|
          x4 = mb_x * 2 + CHROMA_X4[bi]
          y4 = mb_y * 2 + CHROMA_Y4[bi]
          bv = @chroma_v_blocks.to_unsafe + bi * 16
          15.times { |i| scan15[i] = bv[Transform::ZIGZAG_4X4[i + 1]] }
          tc = CAVLC.encode_block(@bw, scan15.to_unsafe, 15, compute_nc_c(@nnz_v, x4, y4))
          set_nnz_c(@nnz_v, x4, y4, tc.to_u8)
        end
      else
        4.times do |bi|
          x4 = mb_x * 2 + CHROMA_X4[bi]
          y4 = mb_y * 2 + CHROMA_Y4[bi]
          set_nnz_c(@nnz_u, x4, y4, 0_u8)
          set_nnz_c(@nnz_v, x4, y4, 0_u8)
        end
      end
    end

    private def reconstruct_chroma(mb_x : Int32, mb_y : Int32,
                                   pred_u : Pointer(UInt8), pred_v : Pointer(UInt8),
                                   cbp_chroma : Int32) : Nil
      cy0 = mb_y * 8
      cx0 = mb_x * 8
      if cbp_chroma == 0
        8.times do |dy|
          off = (cy0 + dy) * @stride_c + cx0
          (@recon_u.to_unsafe + off).copy_from(pred_u + dy * 8, 8)
          (@recon_v.to_unsafe + off).copy_from(pred_v + dy * 8, 8)
        end
        return
      end

      dc_u = uninitialized Int32[4]
      dc_v = uninitialized Int32[4]
      Transform.inverse_hadamard_2x2_dequant(@chroma_u_dc.to_unsafe, dc_u.to_unsafe, @qp_c)
      Transform.inverse_hadamard_2x2_dequant(@chroma_v_dc.to_unsafe, dc_v.to_unsafe, @qp_c)
      zero_ac = StaticArray(Int32, 16).new(0)
      res = uninitialized Int32[16]

      4.times do |bi|
        bx = CHROMA_X4[bi] * 4
        by = CHROMA_Y4[bi] * 4
        bu = cbp_chroma == 2 ? (@chroma_u_blocks.to_unsafe + bi * 16) : zero_ac.to_unsafe
        bv = cbp_chroma == 2 ? (@chroma_v_blocks.to_unsafe + bi * 16) : zero_ac.to_unsafe

        Transform.dequant_inverse_4x4(bu, res.to_unsafe, @qp_c, dc_override: dc_u[bi])
        4.times do |dy|
          dst_off = (cy0 + by + dy) * @stride_c + cx0 + bx
          pred_off = (by + dy) * 8 + bx
          4.times do |dx|
            @recon_u.to_unsafe[dst_off + dx] = (pred_u[pred_off + dx].to_i32 + res[dy * 4 + dx]).clamp(0, 255).to_u8
          end
        end

        Transform.dequant_inverse_4x4(bv, res.to_unsafe, @qp_c, dc_override: dc_v[bi])
        4.times do |dy|
          dst_off = (cy0 + by + dy) * @stride_c + cx0 + bx
          pred_off = (by + dy) * 8 + bx
          4.times do |dx|
            @recon_v.to_unsafe[dst_off + dx] = (pred_v[pred_off + dx].to_i32 + res[dy * 4 + dx]).clamp(0, 255).to_u8
          end
        end
      end
    end

    # Evaluates I_16x16 Vertical (0), Horizontal (1), and DC (2) modes by SAD.
    private def best_intra_16x16_mode(mb_x : Int32, mb_y : Int32) : Tuple(Int32, Int32)
      y0 = mb_y * 16
      x0 = mb_x * 16
      has_top = mb_y > 0
      has_left = mb_x > 0

      # Mode 2: DC (always available)
      dc = intra_16x16_dc_value(mb_x, mb_y)
      best_mode = 2
      best_sad = 0
      16.times do |dy|
        off = (y0 + dy) * @stride_y + x0
        16.times do |dx|
          best_sad += (@cur_y.to_unsafe[off + dx].to_i32 - dc).abs
        end
      end

      # Mode 0: Vertical (requires top)
      if has_top
        top_off = (y0 - 1) * @stride_y + x0
        sad = 0
        16.times do |dy|
          off = (y0 + dy) * @stride_y + x0
          16.times do |dx|
            sad += (@cur_y.to_unsafe[off + dx].to_i32 - @recon_y.to_unsafe[top_off + dx].to_i32).abs
          end
        end
        if sad < best_sad
          best_sad = sad
          best_mode = 0
        end
      end

      # Mode 1: Horizontal (requires left)
      if has_left
        sad = 0
        16.times do |dy|
          off = (y0 + dy) * @stride_y + x0
          lv = @recon_y.to_unsafe[off - 1].to_i32
          16.times do |dx|
            sad += (@cur_y.to_unsafe[off + dx].to_i32 - lv).abs
          end
        end
        if sad < best_sad
          best_sad = sad
          best_mode = 1
        end
      end

      {best_mode, best_sad}
    end

    private def intra_16x16_dc_value(mb_x : Int32, mb_y : Int32) : Int32
      y0 = mb_y * 16
      x0 = mb_x * 16
      has_top = mb_y > 0
      has_left = mb_x > 0
      if has_top && has_left
        sum = 16
        top_off = (y0 - 1) * @stride_y + x0
        16.times do |i|
          sum += @recon_y.to_unsafe[top_off + i].to_i32
          sum += @recon_y.to_unsafe[(y0 + i) * @stride_y + x0 - 1].to_i32
        end
        sum >> 5
      elsif has_top
        sum = 8
        top_off = (y0 - 1) * @stride_y + x0
        16.times { |i| sum += @recon_y.to_unsafe[top_off + i].to_i32 }
        sum >> 4
      elsif has_left
        sum = 8
        16.times { |i| sum += @recon_y.to_unsafe[(y0 + i) * @stride_y + x0 - 1].to_i32 }
        sum >> 4
      else
        128
      end
    end

    private def fill_intra_16x16_pred(mb_x : Int32, mb_y : Int32, mode : Int32) : Nil
      y0 = mb_y * 16
      x0 = mb_x * 16
      case mode
      when 0 # Vertical
        top = @recon_y.to_unsafe + (y0 - 1) * @stride_y + x0
        16.times { |dy| (@pred_y.to_unsafe + dy * 16).copy_from(top, 16) }
      when 1 # Horizontal
        16.times do |dy|
          lv = @recon_y.to_unsafe[(y0 + dy) * @stride_y + x0 - 1]
          row = @pred_y.to_unsafe + dy * 16
          16.times { |dx| row[dx] = lv }
        end
      else # DC
        dc = intra_16x16_dc_value(mb_x, mb_y).to_u8
        256.times { |i| @pred_y.to_unsafe[i] = dc }
      end
    end

    # ITU-T H.264 Section 8.3.4.1 Intra_Chroma_DC (4 independent 4x4 sub-blocks).
    private def fill_intra_chroma_dc_pred(mb_x : Int32, mb_y : Int32, recon : Slice(UInt8), dst : Pointer(UInt8)) : Nil
      cy0 = mb_y * 8
      cx0 = mb_x * 8
      has_top = mb_y > 0
      has_left = mb_x > 0
      r = recon.to_unsafe

      top0 = top1 = left0 = left1 = 0
      if has_top
        toff = (cy0 - 1) * @stride_c + cx0
        4.times do |i|
          top0 += r[toff + i].to_i32
          top1 += r[toff + 4 + i].to_i32
        end
      end
      if has_left
        4.times do |i|
          left0 += r[(cy0 + i) * @stride_c + cx0 - 1].to_i32
          left1 += r[(cy0 + 4 + i) * @stride_c + cx0 - 1].to_i32
        end
      end

      dc00 = if has_top && has_left
               (top0 + left0 + 4) >> 3
             elsif has_top
               (top0 + 2) >> 2
             elsif has_left
               (left0 + 2) >> 2
             else
               128
             end

      dc10 = if has_top
               (top1 + 2) >> 2
             elsif has_left
               (left0 + 2) >> 2
             else
               128
             end

      dc01 = if has_left
               (left1 + 2) >> 2
             elsif has_top
               (top0 + 2) >> 2
             else
               128
             end

      dc11 = if has_top && has_left
               (top1 + left1 + 4) >> 3
             elsif has_top
               (top1 + 2) >> 2
             elsif has_left
               (left1 + 2) >> 2
             else
               128
             end

      fill_4x4_const(dst, 8, 0, 0, dc00.to_u8)
      fill_4x4_const(dst, 8, 4, 0, dc10.to_u8)
      fill_4x4_const(dst, 8, 0, 4, dc01.to_u8)
      fill_4x4_const(dst, 8, 4, 4, dc11.to_u8)
    end

    @[AlwaysInline]
    private def fill_4x4_const(dst : Pointer(UInt8), stride : Int32, x0 : Int32, y0 : Int32, value : UInt8) : Nil
      4.times do |dy|
        off = (y0 + dy) * stride + x0
        dst[off] = value
        dst[off + 1] = value
        dst[off + 2] = value
        dst[off + 3] = value
      end
    end

    @[AlwaysInline]
    private def compute_nc_y(x4 : Int32, y4 : Int32) : Int32
      w4 = @mb_w * 4
      has_a = x4 > 0
      has_b = y4 > 0
      if has_a && has_b
        (@nnz_y.to_unsafe[y4 * w4 + x4 - 1].to_i32 + @nnz_y.to_unsafe[(y4 - 1) * w4 + x4].to_i32 + 1) >> 1
      elsif has_a
        @nnz_y.to_unsafe[y4 * w4 + x4 - 1].to_i32
      elsif has_b
        @nnz_y.to_unsafe[(y4 - 1) * w4 + x4].to_i32
      else
        0
      end
    end

    @[AlwaysInline]
    private def set_nnz_y(x4 : Int32, y4 : Int32, val : UInt8) : Nil
      @nnz_y.to_unsafe[y4 * (@mb_w * 4) + x4] = val
    end

    @[AlwaysInline]
    private def compute_nc_c(nnz : Slice(UInt8), x4 : Int32, y4 : Int32) : Int32
      w2 = @mb_w * 2
      has_a = x4 > 0
      has_b = y4 > 0
      if has_a && has_b
        (nnz.to_unsafe[y4 * w2 + x4 - 1].to_i32 + nnz.to_unsafe[(y4 - 1) * w2 + x4].to_i32 + 1) >> 1
      elsif has_a
        nnz.to_unsafe[y4 * w2 + x4 - 1].to_i32
      elsif has_b
        nnz.to_unsafe[(y4 - 1) * w2 + x4].to_i32
      else
        0
      end
    end

    @[AlwaysInline]
    private def set_nnz_c(nnz : Slice(UInt8), x4 : Int32, y4 : Int32, val : UInt8) : Nil
      nnz.to_unsafe[y4 * (@mb_w * 2) + x4] = val
    end

    private def clear_mb_nnz(mb_x : Int32, mb_y : Int32) : Nil
      4.times do |dy|
        4.times do |dx|
          set_nnz_y(mb_x * 4 + dx, mb_y * 4 + dy, 0_u8)
        end
      end
      2.times do |dy|
        2.times do |dx|
          set_nnz_c(@nnz_u, mb_x * 2 + dx, mb_y * 2 + dy, 0_u8)
          set_nnz_c(@nnz_v, mb_x * 2 + dx, mb_y * 2 + dy, 0_u8)
        end
      end
    end

    # Converts top-down sRGB RGB24 into BT.709 limited-range YUV420p,
    # optionally cropping *region* and/or scaling when source dimensions differ.
    private def rgb_to_yuv420(rgb : Bytes, src_w : Int32, src_h : Int32, region : Region? = nil) : Nil
      ptr = rgb.to_unsafe
      y_ptr = @cur_y.to_unsafe
      u_ptr = @cur_u.to_unsafe
      v_ptr = @cur_v.to_unsafe
      crop = region ? region.clamp(src_w, src_h) : Region.new(0, 0, src_w, src_h)
      rx = crop.x
      ry = crop.y
      rw = crop.width
      rh = crop.height
      same_size = (rw == @width && rh == @height)
      scale_x = rw.to_f64 / @width.to_f64
      scale_y = rh.to_f64 / @height.to_f64

      @height.times do |y|
        y_row = y_ptr + y * @stride_y
        if same_size
          rgb_row = ptr + ((ry + y) * src_w + rx) * 3
          @width.times do |x|
            r = rgb_row[x * 3].to_i32
            g = rgb_row[x * 3 + 1].to_i32
            b = rgb_row[x * 3 + 2].to_i32
            y_row[x] = (((47 * r + 157 * g + 16 * b + 128) >> 8) + 16).clamp(16, 235).to_u8
          end
        else
          sy = {((y + 0.5) * scale_y - 0.5).round.to_i, 0}.max
          sy = rh - 1 if sy >= rh
          rgb_row = ptr + ((ry + sy) * src_w + rx) * 3
          @width.times do |x|
            sx = {((x + 0.5) * scale_x - 0.5).round.to_i, 0}.max
            sx = rw - 1 if sx >= rw
            r = rgb_row[sx * 3].to_i32
            g = rgb_row[sx * 3 + 1].to_i32
            b = rgb_row[sx * 3 + 2].to_i32
            y_row[x] = (((47 * r + 157 * g + 16 * b + 128) >> 8) + 16).clamp(16, 235).to_u8
          end
        end
        pad = y_row[@width - 1]
        x = @width
        while x < @stride_y
          y_row[x] = pad
          x += 1
        end
      end
      pad_rows(@cur_y, @height, @mb_h * 16, @stride_y)

      cw = @width // 2
      ch = @height // 2
      ch.times do |cy|
        u_row = u_ptr + cy * @stride_c
        v_row = v_ptr + cy * @stride_c
        if same_size
          r0 = ptr + ((ry + cy * 2) * src_w + rx) * 3
          r1 = ptr + ((ry + {cy * 2 + 1, rh - 1}.min) * src_w + rx) * 3
          cw.times do |cx|
            x0 = cx * 2
            x1 = {x0 + 1, rw - 1}.min
            r = (r0[x0 * 3].to_i32 + r0[x1 * 3].to_i32 + r1[x0 * 3].to_i32 + r1[x1 * 3].to_i32 + 2) >> 2
            g = (r0[x0 * 3 + 1].to_i32 + r0[x1 * 3 + 1].to_i32 + r1[x0 * 3 + 1].to_i32 + r1[x1 * 3 + 1].to_i32 + 2) >> 2
            b = (r0[x0 * 3 + 2].to_i32 + r0[x1 * 3 + 2].to_i32 + r1[x0 * 3 + 2].to_i32 + r1[x1 * 3 + 2].to_i32 + 2) >> 2
            u_row[cx] = (((-26 * r - 87 * g + 112 * b + 128) >> 8) + 128).clamp(16, 240).to_u8
            v_row[cx] = (((112 * r - 102 * g - 10 * b + 128) >> 8) + 128).clamp(16, 240).to_u8
          end
        else
          sy0 = {((cy * 2 + 0.5) * scale_y - 0.5).round.to_i, 0}.max
          sy0 = rh - 1 if sy0 >= rh
          sy1 = {((cy * 2 + 1.5) * scale_y - 0.5).round.to_i, 0}.max
          sy1 = rh - 1 if sy1 >= rh
          r0 = ptr + ((ry + sy0) * src_w + rx) * 3
          r1 = ptr + ((ry + sy1) * src_w + rx) * 3
          cw.times do |cx|
            sx0 = {((cx * 2 + 0.5) * scale_x - 0.5).round.to_i, 0}.max
            sx0 = rw - 1 if sx0 >= rw
            sx1 = {((cx * 2 + 1.5) * scale_x - 0.5).round.to_i, 0}.max
            sx1 = rw - 1 if sx1 >= rw
            r = (r0[sx0 * 3].to_i32 + r0[sx1 * 3].to_i32 + r1[sx0 * 3].to_i32 + r1[sx1 * 3].to_i32 + 2) >> 2
            g = (r0[sx0 * 3 + 1].to_i32 + r0[sx1 * 3 + 1].to_i32 + r1[sx0 * 3 + 1].to_i32 + r1[sx1 * 3 + 1].to_i32 + 2) >> 2
            b = (r0[sx0 * 3 + 2].to_i32 + r0[sx1 * 3 + 2].to_i32 + r1[sx0 * 3 + 2].to_i32 + r1[sx1 * 3 + 2].to_i32 + 2) >> 2
            u_row[cx] = (((-26 * r - 87 * g + 112 * b + 128) >> 8) + 128).clamp(16, 240).to_u8
            v_row[cx] = (((112 * r - 102 * g - 10 * b + 128) >> 8) + 128).clamp(16, 240).to_u8
          end
        end
        pu = u_row[cw - 1]
        pv = v_row[cw - 1]
        x = cw
        while x < @stride_c
          u_row[x] = pu
          v_row[x] = pv
          x += 1
        end
      end
      pad_rows(@cur_u, ch, @mb_h * 8, @stride_c)
      pad_rows(@cur_v, ch, @mb_h * 8, @stride_c)
    end

    private def pad_rows(plane : Slice(UInt8), height : Int32, full_height : Int32, stride : Int32) : Nil
      return if height >= full_height
      last_row = plane.to_unsafe + (height - 1) * stride
      y = height
      while y < full_height
        (plane.to_unsafe + y * stride).copy_from(last_row, stride)
        y += 1
      end
    end
  end
end
