module Kino::H264
  # Sequence Parameter Set (ITU-T H.264 Section 7.3.2.1.1).
  struct SPS
    getter profile_idc : Int32
    getter constraint_flags : UInt8
    getter level_idc : Int32
    getter sps_id : Int32
    getter chroma_format_idc : Int32
    getter bit_depth_luma_minus8 : Int32
    getter bit_depth_chroma_minus8 : Int32
    getter log2_max_frame_num_minus4 : Int32
    getter pic_order_cnt_type : Int32
    getter log2_max_pic_order_cnt_lsb_minus4 : Int32
    getter? delta_pic_order_always_zero_flag : Bool
    getter offset_for_non_ref_pic : Int32
    getter offset_for_top_to_bottom_field : Int32
    getter offset_for_ref_frame : Array(Int32)
    getter max_num_ref_frames : Int32
    getter? gaps_in_frame_num_value_allowed_flag : Bool
    getter pic_width_in_mbs : Int32
    getter pic_height_in_map_units : Int32
    getter? frame_mbs_only_flag : Bool
    getter? mb_adaptive_frame_field_flag : Bool
    getter? direct_8x8_inference_flag : Bool
    getter? frame_cropping_flag : Bool
    getter crop_left : Int32
    getter crop_right : Int32
    getter crop_top : Int32
    getter crop_bottom : Int32
    getter? video_full_range_flag : Bool
    getter matrix_coefficients : Int32

    def initialize(
      @profile_idc : Int32,
      @constraint_flags : UInt8,
      @level_idc : Int32,
      @sps_id : Int32,
      @chroma_format_idc : Int32,
      @bit_depth_luma_minus8 : Int32,
      @bit_depth_chroma_minus8 : Int32,
      @log2_max_frame_num_minus4 : Int32,
      @pic_order_cnt_type : Int32,
      @log2_max_pic_order_cnt_lsb_minus4 : Int32,
      @delta_pic_order_always_zero_flag : Bool,
      @offset_for_non_ref_pic : Int32,
      @offset_for_top_to_bottom_field : Int32,
      @offset_for_ref_frame : Array(Int32),
      @max_num_ref_frames : Int32,
      @gaps_in_frame_num_value_allowed_flag : Bool,
      @pic_width_in_mbs : Int32,
      @pic_height_in_map_units : Int32,
      @frame_mbs_only_flag : Bool,
      @mb_adaptive_frame_field_flag : Bool,
      @direct_8x8_inference_flag : Bool,
      @frame_cropping_flag : Bool,
      @crop_left : Int32,
      @crop_right : Int32,
      @crop_top : Int32,
      @crop_bottom : Int32,
      @video_full_range_flag : Bool,
      @matrix_coefficients : Int32,
    )
    end

    def max_frame_num : Int32
      1 << (@log2_max_frame_num_minus4 + 4)
    end

    def coded_width : Int32
      @pic_width_in_mbs * 16
    end

    def coded_height : Int32
      @pic_height_in_map_units * (@frame_mbs_only_flag ? 16 : 32)
    end

    def display_width : Int32
      crop_unit_x = @chroma_format_idc == 0 ? 1 : 2
      coded_width - (@crop_left + @crop_right) * crop_unit_x
    end

    def display_height : Int32
      crop_unit_y = (@chroma_format_idc == 1 ? 2 : 1) * (@frame_mbs_only_flag ? 1 : 2)
      coded_height - (@crop_top + @crop_bottom) * crop_unit_y
    end

    def bt709? : Bool
      @matrix_coefficients == 1
    end

    def color_space : Kino::Video::ColorSpace
      case @matrix_coefficients
      when 1    then Kino::Video::ColorSpace::BT709
      when 9    then Kino::Video::ColorSpace::BT2020
      when 5, 6 then Kino::Video::ColorSpace::BT601
      else           Kino::Video::ColorSpace::BT709
      end
    end

    def color_range : Kino::Video::ColorRange
      @video_full_range_flag ? Kino::Video::ColorRange::Full : Kino::Video::ColorRange::Limited
    end

    private HIGH_PROFILES = {100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135}

    def self.parse(br : BitReader) : SPS
      profile_idc = br.read_bits(8).to_i32
      constraint_flags = br.read_bits(8).to_u8
      level_idc = br.read_bits(8).to_i32
      sps_id = br.read_ue

      chroma_format_idc, bit_depth_luma, bit_depth_chroma = parse_high_profile_fields(br, profile_idc)
      log2_max_frame_num_minus4 = br.read_ue
      pic_order_cnt_type = br.read_ue
      poc_lsb_m4, delta_zero, off_non_ref, off_tb, off_refs = parse_poc_fields(br, pic_order_cnt_type)

      max_num_ref_frames = br.read_ue
      gaps_allowed = br.read_flag
      pic_width_in_mbs = br.read_ue + 1
      pic_height_in_map_units = br.read_ue + 1
      frame_mbs_only = br.read_flag
      mb_aff = frame_mbs_only ? false : br.read_flag
      direct_8x8 = br.read_flag

      crop_flag, crop_l, crop_r, crop_t, crop_b = parse_cropping(br)
      full_range, matrix_coeffs = parse_vui(br)

      new(
        profile_idc: profile_idc,
        constraint_flags: constraint_flags,
        level_idc: level_idc,
        sps_id: sps_id,
        chroma_format_idc: chroma_format_idc,
        bit_depth_luma_minus8: bit_depth_luma,
        bit_depth_chroma_minus8: bit_depth_chroma,
        log2_max_frame_num_minus4: log2_max_frame_num_minus4,
        pic_order_cnt_type: pic_order_cnt_type,
        log2_max_pic_order_cnt_lsb_minus4: poc_lsb_m4,
        delta_pic_order_always_zero_flag: delta_zero,
        offset_for_non_ref_pic: off_non_ref,
        offset_for_top_to_bottom_field: off_tb,
        offset_for_ref_frame: off_refs,
        max_num_ref_frames: max_num_ref_frames,
        gaps_in_frame_num_value_allowed_flag: gaps_allowed,
        pic_width_in_mbs: pic_width_in_mbs,
        pic_height_in_map_units: pic_height_in_map_units,
        frame_mbs_only_flag: frame_mbs_only,
        mb_adaptive_frame_field_flag: mb_aff,
        direct_8x8_inference_flag: direct_8x8,
        frame_cropping_flag: crop_flag,
        crop_left: crop_l,
        crop_right: crop_r,
        crop_top: crop_t,
        crop_bottom: crop_b,
        video_full_range_flag: full_range,
        matrix_coefficients: matrix_coeffs,
      )
    end

    private def self.parse_high_profile_fields(br : BitReader, profile_idc : Int32) : Tuple(Int32, Int32, Int32)
      return {1, 0, 0} unless HIGH_PROFILES.includes?(profile_idc)
      chroma_format_idc = br.read_ue
      br.skip_bits(1) if chroma_format_idc == 3
      bit_depth_luma = br.read_ue
      bit_depth_chroma = br.read_ue
      br.skip_bits(1) # qpprime_y_zero_transform_bypass_flag
      if br.read_flag # seq_scaling_matrix_present_flag
        count = chroma_format_idc != 3 ? 8 : 12
        count.times do |idx|
          skip_scaling_list(br, idx < 6 ? 16 : 64) if br.read_flag
        end
      end
      {chroma_format_idc, bit_depth_luma, bit_depth_chroma}
    end

    private def self.skip_scaling_list(br : BitReader, size : Int32) : Nil
      last_scale = 8
      next_scale = 8
      size.times do
        if next_scale != 0
          delta = br.read_se
          next_scale = (last_scale + delta + 256) & 255
        end
        last_scale = next_scale == 0 ? last_scale : next_scale
      end
    end

    private def self.parse_poc_fields(br : BitReader, poc_type : Int32) : Tuple(Int32, Bool, Int32, Int32, Array(Int32))
      if poc_type == 0
        {br.read_ue, false, 0, 0, [] of Int32}
      elsif poc_type == 1
        delta_zero = br.read_flag
        off_non_ref = br.read_se
        off_tb = br.read_se
        num_ref = br.read_ue
        offsets = Array(Int32).new(num_ref) { br.read_se }
        {0, delta_zero, off_non_ref, off_tb, offsets}
      else
        {0, false, 0, 0, [] of Int32}
      end
    end

    private def self.parse_cropping(br : BitReader) : Tuple(Bool, Int32, Int32, Int32, Int32)
      return {false, 0, 0, 0, 0} unless br.read_flag
      {true, br.read_ue, br.read_ue, br.read_ue, br.read_ue}
    end

    private def self.parse_vui(br : BitReader) : Tuple(Bool, Int32)
      return {false, 2} unless br.read_flag # vui_parameters_present_flag
      if br.read_flag                       # aspect_ratio_info_present_flag
        aspect_ratio_idc = br.read_bits(8)
        br.skip_bits(32) if aspect_ratio_idc == 255_u32
      end
      br.skip_bits(1) if br.read_flag       # overscan_info_present_flag
      return {false, 2} unless br.read_flag # video_signal_type_present_flag
      br.skip_bits(3)                       # video_format
      full_range = br.read_flag
      matrix_coeffs = 2
      if br.read_flag   # colour_description_present_flag
        br.skip_bits(8) # colour_primaries
        br.skip_bits(8) # transfer_characteristics
        matrix_coeffs = br.read_bits(8).to_i32
      end
      {full_range, matrix_coeffs}
    end
  end

  # Picture Parameter Set (ITU-T H.264 Section 7.3.2.2).
  struct PPS
    getter pps_id : Int32
    getter sps_id : Int32
    getter? entropy_coding_mode_flag : Bool
    getter? bottom_field_pic_order_in_frame_present_flag : Bool
    getter num_slice_groups_minus1 : Int32
    getter num_ref_idx_l0_default_active_minus1 : Int32
    getter num_ref_idx_l1_default_active_minus1 : Int32
    getter? weighted_pred_flag : Bool
    getter weighted_bipred_idc : Int32
    getter pic_init_qp_minus26 : Int32
    getter pic_init_qs_minus26 : Int32
    getter chroma_qp_index_offset : Int32
    getter? deblocking_filter_control_present_flag : Bool
    getter? constrained_intra_pred_flag : Bool
    getter? redundant_pic_cnt_present_flag : Bool

    def initialize(
      @pps_id : Int32,
      @sps_id : Int32,
      @entropy_coding_mode_flag : Bool,
      @bottom_field_pic_order_in_frame_present_flag : Bool,
      @num_slice_groups_minus1 : Int32,
      @num_ref_idx_l0_default_active_minus1 : Int32,
      @num_ref_idx_l1_default_active_minus1 : Int32,
      @weighted_pred_flag : Bool,
      @weighted_bipred_idc : Int32,
      @pic_init_qp_minus26 : Int32,
      @pic_init_qs_minus26 : Int32,
      @chroma_qp_index_offset : Int32,
      @deblocking_filter_control_present_flag : Bool,
      @constrained_intra_pred_flag : Bool,
      @redundant_pic_cnt_present_flag : Bool,
    )
    end

    def self.parse(br : BitReader) : PPS
      pps_id = br.read_ue
      sps_id = br.read_ue
      entropy_coding_mode_flag = br.read_flag
      bottom_field_pic_order = br.read_flag
      num_slice_groups_minus1 = br.read_ue
      raise Error.new("FMO slice groups are not supported") if num_slice_groups_minus1 > 0
      num_ref_l0 = br.read_ue
      num_ref_l1 = br.read_ue
      weighted_pred = br.read_flag
      weighted_bipred = br.read_bits(2).to_i32
      pic_init_qp = br.read_se
      pic_init_qs = br.read_se
      chroma_qp_offset = br.read_se
      deblocking_control = br.read_flag
      constrained_intra = br.read_flag
      redundant_pic_cnt = br.read_flag

      new(
        pps_id: pps_id,
        sps_id: sps_id,
        entropy_coding_mode_flag: entropy_coding_mode_flag,
        bottom_field_pic_order_in_frame_present_flag: bottom_field_pic_order,
        num_slice_groups_minus1: num_slice_groups_minus1,
        num_ref_idx_l0_default_active_minus1: num_ref_l0,
        num_ref_idx_l1_default_active_minus1: num_ref_l1,
        weighted_pred_flag: weighted_pred,
        weighted_bipred_idc: weighted_bipred,
        pic_init_qp_minus26: pic_init_qp,
        pic_init_qs_minus26: pic_init_qs,
        chroma_qp_index_offset: chroma_qp_offset,
        deblocking_filter_control_present_flag: deblocking_control,
        constrained_intra_pred_flag: constrained_intra,
        redundant_pic_cnt_present_flag: redundant_pic_cnt,
      )
    end
  end

  record RefPicListMod, idc : Int32, value : Int32
  record MmcoOp, op : Int32, arg1 : Int32 = 0, arg2 : Int32 = 0

  # Slice Header (ITU-T H.264 Section 7.3.3).
  struct SliceHeader
    SLICE_P = 0
    SLICE_B = 1
    SLICE_I = 2

    getter first_mb_in_slice : Int32
    getter slice_type : Int32
    getter pps_id : Int32
    getter frame_num : Int32
    getter? idr_pic_flag : Bool
    getter nal_ref_idc : Int32
    getter idr_pic_id : Int32
    getter pic_order_cnt_lsb : Int32
    getter num_ref_idx_l0_active : Int32
    getter ref_pic_list_mods : Array(RefPicListMod)
    getter? no_output_of_prior_pics_flag : Bool
    getter? long_term_reference_flag : Bool
    getter? adaptive_ref_pic_marking_mode_flag : Bool
    getter mmco_ops : Array(MmcoOp)
    getter slice_qp : Int32
    getter disable_deblocking_filter_idc : Int32
    getter slice_alpha_c0_offset_div2 : Int32
    getter slice_beta_offset_div2 : Int32

    def initialize(
      @first_mb_in_slice : Int32,
      @slice_type : Int32,
      @pps_id : Int32,
      @frame_num : Int32,
      @idr_pic_flag : Bool,
      @nal_ref_idc : Int32,
      @idr_pic_id : Int32,
      @pic_order_cnt_lsb : Int32,
      @num_ref_idx_l0_active : Int32,
      @ref_pic_list_mods : Array(RefPicListMod),
      @no_output_of_prior_pics_flag : Bool,
      @long_term_reference_flag : Bool,
      @adaptive_ref_pic_marking_mode_flag : Bool,
      @mmco_ops : Array(MmcoOp),
      @slice_qp : Int32,
      @disable_deblocking_filter_idc : Int32,
      @slice_alpha_c0_offset_div2 : Int32,
      @slice_beta_offset_div2 : Int32,
    )
    end

    def i_slice? : Bool
      @slice_type == SLICE_I
    end

    def p_slice? : Bool
      @slice_type == SLICE_P
    end

    def self.parse(
      br : BitReader,
      idr_pic_flag : Bool,
      nal_ref_idc : Int32,
      sps_map : Hash(Int32, SPS),
      pps_map : Hash(Int32, PPS),
    ) : Tuple(SliceHeader, SPS, PPS)
      first_mb = br.read_ue
      raw_slice_type = br.read_ue
      slice_type = raw_slice_type % 5
      pps_id = br.read_ue
      pps = pps_map[pps_id]? || raise Error.new("Unknown PPS id #{pps_id}")
      sps = sps_map[pps.sps_id]? || raise Error.new("Unknown SPS id #{pps.sps_id}")
      raise Error.new("CABAC entropy coding is not supported by pure-Crystal Baseline decoder") if pps.entropy_coding_mode_flag?
      raise Error.new("Unsupported H.264 slice type #{raw_slice_type}") unless slice_type == SLICE_I || slice_type == SLICE_P

      frame_num = br.read_bits(sps.log2_max_frame_num_minus4 + 4).to_i32
      field_pic_flag = parse_field_flags(br, sps)
      idr_pic_id = idr_pic_flag ? br.read_ue : 0
      poc_lsb = parse_slice_poc(br, sps, pps, field_pic_flag)
      br.read_ue if pps.redundant_pic_cnt_present_flag?

      num_ref_l0 = parse_num_ref_idx(br, slice_type, pps)
      ref_mods = parse_ref_pic_list_mod(br, slice_type)
      raise Error.new("Weighted prediction is not supported by pure-Crystal Baseline decoder") if pps.weighted_pred_flag? && slice_type == SLICE_P

      no_output, long_term, adaptive_mark, mmco_ops = parse_dec_ref_pic_marking(br, idr_pic_flag, nal_ref_idc)
      slice_qp_delta = br.read_se
      slice_qp = 26 + pps.pic_init_qp_minus26 + slice_qp_delta
      deblock_idc, alpha_off, beta_off = parse_deblocking_control(br, pps)

      header = new(
        first_mb_in_slice: first_mb,
        slice_type: slice_type,
        pps_id: pps_id,
        frame_num: frame_num,
        idr_pic_flag: idr_pic_flag,
        nal_ref_idc: nal_ref_idc,
        idr_pic_id: idr_pic_id,
        pic_order_cnt_lsb: poc_lsb,
        num_ref_idx_l0_active: num_ref_l0,
        ref_pic_list_mods: ref_mods,
        no_output_of_prior_pics_flag: no_output,
        long_term_reference_flag: long_term,
        adaptive_ref_pic_marking_mode_flag: adaptive_mark,
        mmco_ops: mmco_ops,
        slice_qp: slice_qp,
        disable_deblocking_filter_idc: deblock_idc,
        slice_alpha_c0_offset_div2: alpha_off,
        slice_beta_offset_div2: beta_off,
      )
      {header, sps, pps}
    end

    private def self.parse_field_flags(br : BitReader, sps : SPS) : Bool
      return false if sps.frame_mbs_only_flag?
      field_pic = br.read_flag
      br.skip_bits(1) if field_pic
      field_pic
    end

    private def self.parse_slice_poc(br : BitReader, sps : SPS, pps : PPS, field_pic : Bool) : Int32
      if sps.pic_order_cnt_type == 0
        poc_lsb = br.read_bits(sps.log2_max_pic_order_cnt_lsb_minus4 + 4).to_i32
        br.read_se if pps.bottom_field_pic_order_in_frame_present_flag? && !field_pic
        poc_lsb
      elsif sps.pic_order_cnt_type == 1 && !sps.delta_pic_order_always_zero_flag?
        br.read_se
        br.read_se if pps.bottom_field_pic_order_in_frame_present_flag? && !field_pic
        0
      else
        0
      end
    end

    private def self.parse_num_ref_idx(br : BitReader, slice_type : Int32, pps : PPS) : Int32
      num_ref_l0 = pps.num_ref_idx_l0_default_active_minus1 + 1
      if slice_type == SLICE_P && br.read_flag # num_ref_idx_active_override_flag
        num_ref_l0 = br.read_ue + 1
      end
      num_ref_l0
    end

    private def self.parse_ref_pic_list_mod(br : BitReader, slice_type : Int32) : Array(RefPicListMod)
      mods = [] of RefPicListMod
      return mods if slice_type == SLICE_I
      return mods unless br.read_flag # ref_pic_list_modification_flag_l0
      loop do
        idc = br.read_ue
        break if idc == 3
        val = br.read_ue
        mods << RefPicListMod.new(idc, val)
      end
      mods
    end

    private def self.parse_dec_ref_pic_marking(
      br : BitReader,
      idr_pic_flag : Bool,
      nal_ref_idc : Int32,
    ) : Tuple(Bool, Bool, Bool, Array(MmcoOp))
      ops = [] of MmcoOp
      return {false, false, false, ops} if nal_ref_idc == 0
      if idr_pic_flag
        return {br.read_flag, br.read_flag, false, ops}
      end
      adaptive = br.read_flag
      return {false, false, false, ops} unless adaptive
      loop do
        op = br.read_ue
        break if op == 0
        ops << parse_mmco_op(br, op)
      end
      {false, false, true, ops}
    end

    private def self.parse_mmco_op(br : BitReader, op : Int32) : MmcoOp
      case op
      when 1, 2, 4, 6
        MmcoOp.new(op, br.read_ue)
      when 3
        arg1 = br.read_ue
        arg2 = br.read_ue
        MmcoOp.new(op, arg1, arg2)
      else
        MmcoOp.new(op)
      end
    end

    private def self.parse_deblocking_control(br : BitReader, pps : PPS) : Tuple(Int32, Int32, Int32)
      return {0, 0, 0} unless pps.deblocking_filter_control_present_flag?
      idc = br.read_ue
      return {idc, 0, 0} if idc == 1
      {idc, br.read_se, br.read_se}
    end
  end
end
