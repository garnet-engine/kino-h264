require "kino-hw"

module Kino::H264
  # Pure-Crystal H.264 / AVC Baseline & Constrained-Baseline decoder with
  # optional transparent hardware acceleration via `Kino::HW::VideoDecoder`
  # (Apple VideoToolbox on macOS, automatic pure-Crystal fallback elsewhere).
  class Decoder
    private BLOCK_X4  = StaticArray[0, 1, 0, 1, 2, 3, 2, 3, 0, 1, 0, 1, 2, 3, 2, 3]
    private BLOCK_Y4  = StaticArray[0, 0, 1, 1, 0, 0, 1, 1, 2, 2, 3, 3, 2, 2, 3, 3]
    private CHROMA_X4 = StaticArray[0, 1, 0, 1]
    private CHROMA_Y4 = StaticArray[0, 0, 1, 1]
    private SUB_MB_X4 = StaticArray[0, 2, 0, 2]
    private SUB_MB_Y4 = StaticArray[0, 0, 2, 2]

    getter? hardware : Bool
    getter avcc_length_size : Int32 = 4
    getter active_sps : SPS? = nil

    @sps_map = {} of Int32 => SPS
    @pps_map = {} of Int32 => PPS
    @dpb = DPB.new

    # Hardware decoder state (when `hardware: true` and platform supports avc1).
    @hw_decoder : Kino::HW::VideoDecoder? = nil
    @avcc_config : Bytes? = nil
    @raw_sps : Bytes? = nil
    @raw_pps : Bytes? = nil
    @hw_failed : Bool = false

    # Active frame dimensions & reconstruction buffers (coded MB-aligned sizes).
    @mb_w : Int32 = 0
    @mb_h : Int32 = 0
    @stride_y : Int32 = 0
    @stride_c : Int32 = 0
    @cur_y = Slice(UInt8).empty
    @cur_u = Slice(UInt8).empty
    @cur_v = Slice(UInt8).empty

    # Per-MB and per-4x4 metadata for CAVLC, Intra_4x4, MV prediction, and deblocking.
    @nnz_y = Slice(UInt8).empty
    @nnz_u = Slice(UInt8).empty
    @nnz_v = Slice(UInt8).empty
    @intra4x4_modes = Slice(UInt8).empty
    @ref_idx = Slice(Int8).empty
    @ref_pic_id = Slice(Int32).empty
    @mv_x = Slice(Int16).empty
    @mv_y = Slice(Int16).empty
    @mb_qp = Slice(Int32).empty
    @mb_intra = Slice(Bool).empty
    @mb_slice_id = Slice(Int32).empty
    @mb_deblock_idc = Slice(Int32).empty
    @mb_alpha_off = Slice(Int32).empty
    @mb_beta_off = Slice(Int32).empty

    # Active slice / frame decode state.
    @cur_slice_id : Int32 = 0
    @cur_qp : Int32 = 26
    @cur_pic_id : Int32 = 0
    @cur_frame_keyframe : Bool = false
    @cur_num_ref_l0 : Int32 = 1
    @cur_chroma_qp_offset : Int32 = 0
    @cur_constrained_intra : Bool = false
    @cur_deblock_idc : Int32 = 0
    @cur_alpha_off : Int32 = 0
    @cur_beta_off : Int32 = 0
    @ref_list_l0 = [] of RefFrame

    private record MvNeighbor, avail : Bool, ref_idx : Int32, mvx : Int32, mvy : Int32

    # Reusable per-MB scratch buffers.
    @pred_y = StaticArray(UInt8, 256).new(0_u8)
    @pred_u = StaticArray(UInt8, 64).new(0_u8)
    @pred_v = StaticArray(UInt8, 64).new(0_u8)
    @luma_blocks = StaticArray(Int32, 256).new(0)
    @luma_dc = StaticArray(Int32, 16).new(0)
    @chroma_u_blocks = StaticArray(Int32, 64).new(0)
    @chroma_v_blocks = StaticArray(Int32, 64).new(0)
    @chroma_u_dc = StaticArray(Int32, 4).new(0)
    @chroma_v_dc = StaticArray(Int32, 4).new(0)

    def initialize(*, @hardware : Bool = true)
    end

    # Initializes a decoder from an ISO/IEC 14496-15 `avcC` decoder configuration record.
    def self.from_avcc(avcc : Bytes, *, hardware : Bool = true) : Decoder
      raise Error.new("Truncated avcC record") if avcc.size < 7
      decoder = new(hardware: hardware)
      decoder.load_avcc(avcc)
      decoder
    end

    def hardware_active? : Bool
      !@hw_decoder.nil?
    end

    # Clears DPB reference frames and resets active hardware session if any.
    def reset : Nil
      @dpb.clear
      @cur_slice_id = 0
      if cfg = @avcc_config
        close_hw_decoder
        try_init_hw_decoder(cfg) if @hardware && !@hw_failed
      end
    end

    # Releases any underlying hardware decompression resources.
    def close : Nil
      close_hw_decoder
    end

    # Parses an ISO BMFF `avcC` configuration record, loading SPS/PPS and
    # initializing hardware acceleration when enabled and available.
    protected def load_avcc(avcc : Bytes) : Nil
      @avcc_length_size = (avcc[4] & 0x03_u8).to_i32 + 1
      @avcc_config = avcc.dup
      num_sps = (avcc[5] & 0x1F_u8).to_i32
      pos = parse_avcc_nal_list(avcc, 6, num_sps)
      raise Error.new("Truncated avcC PPS count") if pos >= avcc.size
      num_pps = avcc[pos].to_i32
      parse_avcc_nal_list(avcc, pos + 1, num_pps)
      try_init_hw_decoder(avcc) if @hardware
    end

    # Splits an Annex-B stream (`00 00 01` / `00 00 00 01`) and decodes all frames.
    def decode_annex_b(data : Bytes) : Array(DecodedFrame)
      frames = [] of DecodedFrame
      Kino::HW::AnnexB.split_nals(data).each do |nal|
        if frame = decode_nal(nal)
          frames << frame
        end
      end
      frames
    end

    # Splits an Annex-B stream and returns universal `Kino::Video::Frame`s
    # (`NV12` via hardware acceleration when active, `I420` via pure-Crystal SW).
    def decode_annex_b_video_frames(data : Bytes, *, fps : Float64 = 30.0) : Array(Kino::Video::Frame)
      frames = [] of Kino::Video::Frame
      frame_idx = 0
      dur = fps > 0.0 ? (1.0 / fps) : 0.0
      Kino::HW::AnnexB.split_nals(data).each do |nal|
        if frame = decode_video_frame(nal, pts: frame_idx.to_f64 * dur, duration: dur, index: frame_idx)
          frames << frame
          frame_idx += 1
        end
      end
      frames
    end

    # Decodes one length-prefixed AVCC access unit (such as a sample from `Kino::MP4::Reader`).
    def decode_avcc_sample(sample : Bytes, length_size : Int32 = @avcc_length_size) : DecodedFrame?
      if vf = decode_avcc_video_frame(sample, length_size)
        DecodedFrame.from_video_frame(vf)
      end
    end

    # Decodes one length-prefixed AVCC access unit into a universal `Kino::Video::Frame`
    # (`NV12` on hardware path, `I420` on pure-Crystal software path).
    def decode_avcc_video_frame(
      sample : Bytes,
      length_size : Int32 = @avcc_length_size,
      *,
      pts : Float64 = 0.0,
      duration : Float64 = 0.0,
      index : Int32 = 0,
      keyframe : Bool? = nil,
    ) : Kino::Video::Frame?
      nals = split_avcc_nals(sample, length_size)
      return if nals.empty?

      vcl_nals, has_idr = extract_avcc_vcl_nals(nals)
      return if vcl_nals.empty?

      is_kf = keyframe.nil? ? has_idr : keyframe
      if hw = @hw_decoder
        payload = pack_for_hw(sample, vcl_nals, length_size, hw.nal_length_size, nals.size == vcl_nals.size)
        return hw.decode_sample(payload, pts: pts, duration: duration, index: index, keyframe: is_kf)
      end

      decode_vcl_nals_sw(vcl_nals, pts, duration, index)
    end

    private def extract_avcc_vcl_nals(nals : Array(Bytes)) : Tuple(Array(Bytes), Bool)
      vcl_nals = [] of Bytes
      has_idr = false
      nals.each do |nal|
        next if nal.empty?
        nal_type = (nal[0] & 0x1F_u8).to_i32
        if nal_type == 7 || nal_type == 8
          handle_param_set_nal(nal, nal_type)
        elsif nal_type == 1 || nal_type == 5
          has_idr = true if nal_type == 5
          vcl_nals << nal
        end
      end
      {vcl_nals, has_idr}
    end

    private def decode_vcl_nals_sw(vcl_nals : Array(Bytes), pts : Float64, duration : Float64, index : Int32) : Kino::Video::Frame?
      result : DecodedFrame? = nil
      vcl_nals.each do |nal|
        if decoded = decode_nal_sw(nal)
          result = decoded
        end
      end
      result.try(&.to_video_frame(pts: pts, duration: duration, index: index))
    end

    # Decodes a single raw NAL unit (without Annex-B start code or length prefix).
    def decode_nal(nal : Bytes) : DecodedFrame?
      return if nal.empty?
      nal_type = (nal[0] & 0x1F_u8).to_i32
      if nal_type == 7 || nal_type == 8
        handle_param_set_nal(nal, nal_type)
        return
      end
      return unless nal_type == 1 || nal_type == 5

      if hw = @hw_decoder
        au = pack_avcc_nals([nal], hw.nal_length_size)
        if vf = hw.decode_sample(au, keyframe: nal_type == 5)
          return DecodedFrame.from_video_frame(vf)
        end
        return
      end

      decode_nal_sw(nal)
    end

    # Decodes a single raw NAL unit directly into a universal `Kino::Video::Frame`.
    def decode_video_frame(
      nal : Bytes,
      *,
      pts : Float64 = 0.0,
      duration : Float64 = 0.0,
      index : Int32 = 0,
    ) : Kino::Video::Frame?
      return if nal.empty?
      nal_type = (nal[0] & 0x1F_u8).to_i32
      if nal_type == 7 || nal_type == 8
        handle_param_set_nal(nal, nal_type)
        return
      end
      return unless nal_type == 1 || nal_type == 5

      if hw = @hw_decoder
        au = pack_avcc_nals([nal], hw.nal_length_size)
        return hw.decode_sample(au, pts: pts, duration: duration, index: index, keyframe: nal_type == 5)
      end

      if decoded = decode_nal_sw(nal)
        decoded.to_video_frame(pts: pts, duration: duration, index: index)
      end
    end

    private def parse_avcc_nal_list(avcc : Bytes, pos : Int32, count : Int32) : Int32
      be = IO::ByteFormat::BigEndian
      count.times do
        raise Error.new("Truncated avcC parameter set length") if pos + 2 > avcc.size
        len = be.decode(UInt16, avcc[pos, 2]).to_i32
        pos += 2
        raise Error.new("Truncated avcC parameter set payload") if pos + len > avcc.size
        nal = avcc[pos, len]
        parse_param_set_sw(nal) unless nal.empty?
        pos += len
      end
      pos
    end

    private def handle_param_set_nal(nal : Bytes, nal_type : Int32) : Nil
      parse_param_set_sw(nal)
      return if !@hardware || @hw_failed
      changed = false
      if nal_type == 7 && @raw_sps != nal
        @raw_sps = nal.dup
        changed = true
      elsif nal_type == 8 && @raw_pps != nal
        @raw_pps = nal.dup
        changed = true
      end
      return unless changed
      raw_sps = @raw_sps
      raw_pps = @raw_pps
      return unless raw_sps && raw_pps
      close_hw_decoder
      avcc = Kino::HW::AnnexB.build_avcc(raw_sps, raw_pps)
      @avcc_config = avcc
      try_init_hw_decoder(avcc)
    end

    private def parse_param_set_sw(nal : Bytes) : Nil
      nal_type = (nal[0] & 0x1F_u8).to_i32
      br = BitReader.from_nal_payload(nal[1, nal.size - 1])
      if nal_type == 7
        sps = SPS.parse(br)
        @sps_map[sps.sps_id] = sps
        @active_sps = sps
      elsif nal_type == 8
        pps = PPS.parse(br)
        @pps_map[pps.pps_id] = pps
      end
    end

    private def try_init_hw_decoder(avcc : Bytes) : Nil
      return unless @hardware && Kino::HW.decode_supported?("avc1")
      @hw_decoder = Kino::HW::VideoDecoder.new("avc1", avcc)
    rescue Kino::HW::Error
      @hw_decoder = nil
      @hw_failed = true
    end

    private def close_hw_decoder : Nil
      if hw = @hw_decoder
        hw.close
        @hw_decoder = nil
      end
    end

    private def split_avcc_nals(sample : Bytes, length_size : Int32) : Array(Bytes)
      raise ArgumentError.new("Invalid AVCC length_size #{length_size}") unless (1..4).includes?(length_size)
      nals = [] of Bytes
      pos = 0
      while pos + length_size <= sample.size
        nal_len = read_be_length(sample, pos, length_size)
        pos += length_size
        break if nal_len <= 0 || pos + nal_len > sample.size
        nals << sample[pos, nal_len]
        pos += nal_len
      end
      nals
    end

    private def read_be_length(data : Bytes, pos : Int32, length_size : Int32) : Int32
      val = 0
      length_size.times { |idx| val = (val << 8) | data[pos + idx].to_i32 }
      val
    end

    private def pack_for_hw(sample : Bytes, vcl_nals : Array(Bytes), length_size : Int32, hw_len : Int32, all_vcl : Bool) : Bytes
      return sample if all_vcl && length_size == hw_len
      pack_avcc_nals(vcl_nals, hw_len)
    end

    private def pack_avcc_nals(nals : Array(Bytes), length_size : Int32) : Bytes
      total = 0
      nals.each { |nal| total += length_size + nal.size }
      buf = Bytes.new(total)
      pos = 0
      nals.each do |nal|
        write_be_length(buf, pos, nal.size, length_size)
        pos += length_size
        buf[pos, nal.size].copy_from(nal)
        pos += nal.size
      end
      buf
    end

    private def write_be_length(dst : Bytes, pos : Int32, val : Int32, length_size : Int32) : Nil
      length_size.times do |idx|
        shift = (length_size - 1 - idx) * 8
        dst[pos + idx] = ((val >> shift) & 0xFF).to_u8
      end
    end

    # --- Pure-Crystal Software H.264 Baseline Decoder ---

    private def decode_nal_sw(nal : Bytes) : DecodedFrame?
      header_byte = nal[0]
      nal_ref_idc = ((header_byte >> 5) & 0x03_u8).to_i32
      nal_type = (header_byte & 0x1F_u8).to_i32
      br = BitReader.from_nal_payload(nal[1, nal.size - 1])
      idr = nal_type == 5

      header, sps, pps = SliceHeader.parse(br, idr, nal_ref_idc, @sps_map, @pps_map)
      @active_sps = sps
      begin_frame_if_needed(header, sps, pps)
      begin_slice(header, sps, pps)

      next_mb = header.i_slice? ? decode_i_slice(br, header.first_mb_in_slice) : decode_p_slice(br, header.first_mb_in_slice)
      return unless next_mb >= @mb_w * @mb_h
      finish_frame(header, sps, pps)
    end

    private def begin_frame_if_needed(header : SliceHeader, sps : SPS, pps : PPS) : Nil
      ensure_frame_buffers(sps)
      return unless header.first_mb_in_slice == 0
      @ref_idx.fill(-2_i8)
      @ref_pic_id.fill(-1)
      @mv_x.fill(0_i16)
      @mv_y.fill(0_i16)
      @mb_slice_id.fill(-1)
      @mb_intra.fill(false)
      @nnz_y.fill(0_u8)
      @nnz_u.fill(0_u8)
      @nnz_v.fill(0_u8)
      @cur_slice_id = 0
      @cur_frame_keyframe = header.idr_pic_flag?
      @cur_pic_id = @dpb.next_pic_id
    end

    private def ensure_frame_buffers(sps : SPS) : Nil
      return if @mb_w == sps.pic_width_in_mbs && @mb_h == sps.pic_height_in_map_units
      @mb_w = sps.pic_width_in_mbs
      @mb_h = sps.pic_height_in_map_units
      @stride_y = @mb_w * 16
      @stride_c = @mb_w * 8
      num_mbs = @mb_w * @mb_h
      num_4x4 = @mb_w * 4 * @mb_h * 4
      num_c4x4 = @mb_w * 2 * @mb_h * 2

      @cur_y = Slice(UInt8).new(@stride_y * (@mb_h * 16), 0_u8)
      @cur_u = Slice(UInt8).new(@stride_c * (@mb_h * 8), 128_u8)
      @cur_v = Slice(UInt8).new(@stride_c * (@mb_h * 8), 128_u8)
      @nnz_y = Slice(UInt8).new(num_4x4, 0_u8)
      @nnz_u = Slice(UInt8).new(num_c4x4, 0_u8)
      @nnz_v = Slice(UInt8).new(num_c4x4, 0_u8)
      @intra4x4_modes = Slice(UInt8).new(num_4x4, 2_u8)
      @ref_idx = Slice(Int8).new(num_4x4, -2_i8)
      @ref_pic_id = Slice(Int32).new(num_4x4, -1)
      @mv_x = Slice(Int16).new(num_4x4, 0_i16)
      @mv_y = Slice(Int16).new(num_4x4, 0_i16)
      @mb_qp = Slice(Int32).new(num_mbs, 26)
      @mb_intra = Slice(Bool).new(num_mbs, false)
      @mb_slice_id = Slice(Int32).new(num_mbs, -1)
      @mb_deblock_idc = Slice(Int32).new(num_mbs, 0)
      @mb_alpha_off = Slice(Int32).new(num_mbs, 0)
      @mb_beta_off = Slice(Int32).new(num_mbs, 0)
    end

    private def begin_slice(header : SliceHeader, sps : SPS, pps : PPS) : Nil
      @cur_slice_id += 1
      @cur_qp = header.slice_qp
      @cur_num_ref_l0 = header.num_ref_idx_l0_active
      @cur_chroma_qp_offset = pps.chroma_qp_index_offset
      @cur_constrained_intra = pps.constrained_intra_pred_flag?
      @cur_deblock_idc = header.disable_deblocking_filter_idc
      @cur_alpha_off = header.slice_alpha_c0_offset_div2 * 2
      @cur_beta_off = header.slice_beta_offset_div2 * 2
      @ref_list_l0 = header.p_slice? ? @dpb.build_ref_list_l0(header, sps) : [] of RefFrame
    end

    private def decode_i_slice(br : BitReader, first_mb : Int32) : Int32
      total_mbs = @mb_w * @mb_h
      mb_idx = first_mb
      while mb_idx < total_mbs
        mark_mb_slice_meta(mb_idx)
        mb_type = br.read_ue
        decode_intra_mb(br, mb_idx, mb_type)
        mb_idx += 1
        break unless br.more_rbsp_data?
      end
      mb_idx
    end

    private def decode_p_slice(br : BitReader, first_mb : Int32) : Int32
      total_mbs = @mb_w * @mb_h
      mb_idx = first_mb
      while mb_idx < total_mbs
        skip_run = br.read_ue
        skip_run.times do
          break if mb_idx >= total_mbs
          mark_mb_slice_meta(mb_idx)
          decode_p_skip_mb(mb_idx)
          mb_idx += 1
        end
        break if mb_idx >= total_mbs || !br.more_rbsp_data?

        mark_mb_slice_meta(mb_idx)
        mb_type = br.read_ue
        if mb_type >= 5
          decode_intra_mb(br, mb_idx, mb_type - 5)
        else
          decode_inter_mb(br, mb_idx, mb_type)
        end
        mb_idx += 1
        break unless br.more_rbsp_data?
      end
      mb_idx
    end

    private def mark_mb_slice_meta(mb_idx : Int32) : Nil
      @mb_slice_id[mb_idx] = @cur_slice_id
      @mb_deblock_idc[mb_idx] = @cur_deblock_idc
      @mb_alpha_off[mb_idx] = @cur_alpha_off
      @mb_beta_off[mb_idx] = @cur_beta_off
    end

    private def decode_intra_mb(br : BitReader, mb_idx : Int32, mb_type : Int32) : Nil
      mb_x = mb_idx % @mb_w
      mb_y = mb_idx // @mb_w
      @mb_intra[mb_idx] = true
      set_mb_inter_state(mb_x, mb_y, -1_i8, -1, 0_i16, 0_i16)

      if mb_type == 0
        decode_i4x4_mb(br, mb_x, mb_y)
      elsif mb_type <= 24
        decode_i16x16_mb(br, mb_x, mb_y, mb_type)
      elsif mb_type == 25
        decode_ipcm_mb(br, mb_x, mb_y)
      else
        raise Error.new("Invalid Intra mb_type #{mb_type}")
      end
      @mb_qp[mb_idx] = @cur_qp
    end

    private def decode_i4x4_mb(br : BitReader, mb_x : Int32, mb_y : Int32) : Nil
      modes = StaticArray(Int32, 16).new(2)
      16.times do |blk_idx|
        x4 = mb_x * 4 + BLOCK_X4[blk_idx]
        y4 = mb_y * 4 + BLOCK_Y4[blk_idx]
        mpm = predict_intra4x4_mode(x4, y4)
        mode = if br.read_flag
                 mpm
               else
                 rem = br.read_bits(3).to_i32
                 rem < mpm ? rem : rem + 1
               end
        modes[blk_idx] = mode
        @intra4x4_modes[y4 * (@mb_w * 4) + x4] = mode.to_u8
      end

      chroma_mode = br.read_ue
      cbp_code = br.read_ue
      raise Error.new("Invalid intra CBP code #{cbp_code}") if cbp_code < 0 || cbp_code >= 48
      cbp = CAVLC::INTRA_CODE_TO_CBP[cbp_code]
      cbp_luma = cbp & 15
      cbp_chroma = cbp >> 4
      update_qp(br) if cbp_luma > 0 || cbp_chroma > 0

      reconstruct_i4x4_luma(br, mb_x, mb_y, modes, cbp_luma)
      reconstruct_intra_chroma(br, mb_x, mb_y, chroma_mode, cbp_chroma)
    end

    private def reconstruct_i4x4_luma(br : BitReader, mb_x : Int32, mb_y : Int32, modes : StaticArray(Int32, 16), cbp_luma : Int32) : Nil
      avail_mb_top = intra_mb_avail?(mb_x, mb_y - 1)
      avail_mb_left = intra_mb_avail?(mb_x - 1, mb_y)
      avail_mb_tr = intra_mb_avail?(mb_x + 1, mb_y - 1)

      pred4 = StaticArray(UInt8, 16).new(0_u8)
      coeffs = StaticArray(Int32, 16).new(0)
      res = StaticArray(Int32, 16).new(0)
      y0 = mb_y * 16
      x0 = mb_x * 16

      16.times do |blk_idx|
        bx4 = BLOCK_X4[blk_idx]
        by4 = BLOCK_Y4[blk_idx]
        px = x0 + bx4 * 4
        py = y0 + by4 * 4
        x4 = mb_x * 4 + bx4
        y4 = mb_y * 4 + by4

        IntraPred.predict_4x4(
          @cur_y.to_unsafe, @stride_y, px, py, modes[blk_idx], pred4.to_unsafe,
          avail_top: by4 > 0 || avail_mb_top,
          avail_left: bx4 > 0 || avail_mb_left,
          avail_tr: i4x4_tr_avail?(blk_idx, bx4, by4, avail_mb_top, avail_mb_tr),
        )

        if (cbp_luma & (1 << (blk_idx >> 2))) != 0
          coeffs.to_unsafe.clear(16)
          tc = CAVLC.decode_block(br, coeffs.to_unsafe, 16, compute_nc_y(x4, y4))
          set_nnz_y(x4, y4, tc.to_u8)
          if tc > 0
            Transform.dequant_inverse_4x4(coeffs.to_unsafe, res.to_unsafe, @cur_qp)
            add_res_4x4(@cur_y.to_unsafe, @stride_y, px, py, pred4.to_unsafe, 4, res.to_unsafe)
          else
            copy_pred_4x4(@cur_y.to_unsafe, @stride_y, px, py, pred4.to_unsafe, 4)
          end
        else
          set_nnz_y(x4, y4, 0_u8)
          copy_pred_4x4(@cur_y.to_unsafe, @stride_y, px, py, pred4.to_unsafe, 4)
        end
      end
    end

    private def i4x4_tr_avail?(blk_idx : Int32, bx4 : Int32, by4 : Int32, avail_mb_top : Bool, avail_mb_tr : Bool) : Bool
      if by4 == 0
        bx4 < 3 ? avail_mb_top : avail_mb_tr
      elsif bx4 == 3 || blk_idx == 3 || blk_idx == 11
        false
      else
        true
      end
    end

    private def decode_i16x16_mb(br : BitReader, mb_x : Int32, mb_y : Int32, mb_type : Int32) : Nil
      set_mb_intra4x4_dc(mb_x, mb_y)
      idx = mb_type - 1
      cbp_luma = idx >= 12 ? 15 : 0
      rem = idx >= 12 ? (idx - 12) : idx
      cbp_chroma = rem >> 2
      pred_mode = rem & 3

      chroma_mode = br.read_ue
      update_qp(br)

      # 1. Decode Luma DC 4x4 Hadamard block (does not modify nnz_y).
      @luma_dc.to_unsafe.clear(16)
      CAVLC.decode_block(br, @luma_dc.to_unsafe, 16, compute_nc_y(mb_x * 4, mb_y * 4))

      # 2. Decode Luma AC blocks if cbp_luma != 0.
      @luma_blocks.to_unsafe.clear(256)
      if cbp_luma != 0
        16.times do |blk_idx|
          x4 = mb_x * 4 + BLOCK_X4[blk_idx]
          y4 = mb_y * 4 + BLOCK_Y4[blk_idx]
          blk = @luma_blocks.to_unsafe + blk_idx * 16
          tc = CAVLC.decode_block(br, blk, 15, compute_nc_y(x4, y4), start_idx: 1)
          set_nnz_y(x4, y4, tc.to_u8)
        end
      else
        clear_mb_nnz_y(mb_x, mb_y)
      end

      # 3. Predict 16x16 luma + reconstruct.
      IntraPred.predict_16x16(
        @cur_y.to_unsafe, @stride_y, mb_x * 16, mb_y * 16, pred_mode, @pred_y.to_unsafe,
        avail_top: intra_mb_avail?(mb_x, mb_y - 1),
        avail_left: intra_mb_avail?(mb_x - 1, mb_y),
      )

      recon_dc = StaticArray(Int32, 16).new(0)
      Transform.inverse_hadamard_4x4_dequant(@luma_dc.to_unsafe, recon_dc.to_unsafe, @cur_qp)
      res = StaticArray(Int32, 16).new(0)
      y0 = mb_y * 16
      x0 = mb_x * 16
      16.times do |blk_idx|
        bx4 = BLOCK_X4[blk_idx]
        by4 = BLOCK_Y4[blk_idx]
        blk = @luma_blocks.to_unsafe + blk_idx * 16
        Transform.dequant_inverse_4x4(blk, res.to_unsafe, @cur_qp, dc_override: recon_dc[by4 * 4 + bx4])
        add_res_4x4(@cur_y.to_unsafe, @stride_y, x0 + bx4 * 4, y0 + by4 * 4, @pred_y.to_unsafe + by4 * 4 * 16 + bx4 * 4, 16, res.to_unsafe)
      end

      reconstruct_intra_chroma(br, mb_x, mb_y, chroma_mode, cbp_chroma)
    end

    private def decode_ipcm_mb(br : BitReader, mb_x : Int32, mb_y : Int32) : Nil
      set_mb_intra4x4_dc(mb_x, mb_y)
      br.byte_align
      y0 = mb_y * 16
      x0 = mb_x * 16
      16.times do |row|
        off = (y0 + row) * @stride_y + x0
        16.times { |col| @cur_y.to_unsafe[off + col] = br.read_aligned_byte }
      end
      cy0 = mb_y * 8
      cx0 = mb_x * 8
      8.times do |row|
        off = (cy0 + row) * @stride_c + cx0
        8.times { |col| @cur_u.to_unsafe[off + col] = br.read_aligned_byte }
      end
      8.times do |row|
        off = (cy0 + row) * @stride_c + cx0
        8.times { |col| @cur_v.to_unsafe[off + col] = br.read_aligned_byte }
      end
      # Per H.264 §9.2.1 & §7.4.5: I_PCM sets nnz = 16 and QPY = 0.
      4.times do |row|
        4.times { |col| set_nnz_y(mb_x * 4 + col, mb_y * 4 + row, 16_u8) }
      end
      2.times do |row|
        2.times do |col|
          set_nnz_c(@nnz_u, mb_x * 2 + col, mb_y * 2 + row, 16_u8)
          set_nnz_c(@nnz_v, mb_x * 2 + col, mb_y * 2 + row, 16_u8)
        end
      end
      @cur_qp = 0
    end

    private def reconstruct_intra_chroma(br : BitReader, mb_x : Int32, mb_y : Int32, chroma_mode : Int32, cbp_chroma : Int32) : Nil
      avail_top = intra_mb_avail?(mb_x, mb_y - 1)
      avail_left = intra_mb_avail?(mb_x - 1, mb_y)
      cx0 = mb_x * 8
      cy0 = mb_y * 8
      IntraPred.predict_chroma(@cur_u.to_unsafe, @stride_c, cx0, cy0, chroma_mode, @pred_u.to_unsafe, avail_top: avail_top, avail_left: avail_left)
      IntraPred.predict_chroma(@cur_v.to_unsafe, @stride_c, cx0, cy0, chroma_mode, @pred_v.to_unsafe, avail_top: avail_top, avail_left: avail_left)
      decode_and_reconstruct_chroma(br, mb_x, mb_y, cbp_chroma)
    end

    private def decode_p_skip_mb(mb_idx : Int32) : Nil
      mb_x = mb_idx % @mb_w
      mb_y = mb_idx // @mb_w
      @mb_intra[mb_idx] = false
      @mb_qp[mb_idx] = @cur_qp
      set_mb_intra4x4_dc(mb_x, mb_y)

      mv_x, mv_y = derive_p_skip_mv(mb_x * 4, mb_y * 4)
      ref = ref_frame_for(0)
      set_block_inter_state(mb_x * 4, mb_y * 4, 4, 4, 0_i8, ref.pic_id, mv_x.to_i16, mv_y.to_i16)
      mc_partition(ref, mb_x * 16, mb_y * 16, 16, 16, mv_x, mv_y, @cur_y.to_unsafe, @stride_y, @cur_u.to_unsafe, @cur_v.to_unsafe, @stride_c, direct_to_frame: true)
      clear_mb_nnz(mb_x, mb_y)
    end

    private def decode_inter_mb(br : BitReader, mb_idx : Int32, mb_type : Int32) : Nil
      mb_x = mb_idx % @mb_w
      mb_y = mb_idx // @mb_w
      @mb_intra[mb_idx] = false
      set_mb_intra4x4_dc(mb_x, mb_y)

      case mb_type
      when 0 then decode_p_16x16_pred(br, mb_x, mb_y)
      when 1 then decode_p_16x8_pred(br, mb_x, mb_y)
      when 2 then decode_p_8x16_pred(br, mb_x, mb_y)
      when 3 then decode_p_8x8_pred(br, mb_x, mb_y, ref0_only: false)
      when 4 then decode_p_8x8_pred(br, mb_x, mb_y, ref0_only: true)
      else        raise Error.new("Invalid Inter mb_type #{mb_type}")
      end

      cbp_code = br.read_ue
      raise Error.new("Invalid inter CBP code #{cbp_code}") if cbp_code < 0 || cbp_code >= 48
      cbp = CAVLC::INTER_CODE_TO_CBP[cbp_code]
      cbp_luma = cbp & 15
      cbp_chroma = cbp >> 4

      if cbp == 0
        copy_mb_pred_to_frame(mb_x, mb_y)
        clear_mb_nnz(mb_x, mb_y)
      else
        update_qp(br)
        decode_inter_luma_residual(br, mb_x, mb_y, cbp_luma)
        decode_and_reconstruct_chroma(br, mb_x, mb_y, cbp_chroma)
      end
      @mb_qp[mb_idx] = @cur_qp
    end

    private def decode_p_16x16_pred(br : BitReader, mb_x : Int32, mb_y : Int32) : Nil
      ridx = @cur_num_ref_l0 > 1 ? br.read_te(@cur_num_ref_l0 - 1) : 0
      mvd_x = br.read_se
      mvd_y = br.read_se
      x4 = mb_x * 4
      y4 = mb_y * 4
      pmvx, pmvy = predict_mv(x4, y4, 4, 4, ridx, 0)
      mvx = pmvx + mvd_x
      mvy = pmvy + mvd_y
      ref = ref_frame_for(ridx)
      set_block_inter_state(x4, y4, 4, 4, ridx.to_i8, ref.pic_id, mvx.to_i16, mvy.to_i16)
      mc_partition(ref, mb_x * 16, mb_y * 16, 16, 16, mvx, mvy, @pred_y.to_unsafe, 16, @pred_u.to_unsafe, @pred_v.to_unsafe, 8, direct_to_frame: false)
    end

    private def decode_p_16x8_pred(br : BitReader, mb_x : Int32, mb_y : Int32) : Nil
      r0 = @cur_num_ref_l0 > 1 ? br.read_te(@cur_num_ref_l0 - 1) : 0
      r1 = @cur_num_ref_l0 > 1 ? br.read_te(@cur_num_ref_l0 - 1) : 0
      x4 = mb_x * 4
      y4 = mb_y * 4

      apply_part_pred(br, x4, y4, 4, 2, r0, 1, mb_x * 16, mb_y * 16, 0, 0)
      apply_part_pred(br, x4, y4 + 2, 4, 2, r1, 2, mb_x * 16, mb_y * 16, 0, 8)
    end

    private def decode_p_8x16_pred(br : BitReader, mb_x : Int32, mb_y : Int32) : Nil
      r0 = @cur_num_ref_l0 > 1 ? br.read_te(@cur_num_ref_l0 - 1) : 0
      r1 = @cur_num_ref_l0 > 1 ? br.read_te(@cur_num_ref_l0 - 1) : 0
      x4 = mb_x * 4
      y4 = mb_y * 4

      apply_part_pred(br, x4, y4, 2, 4, r0, 3, mb_x * 16, mb_y * 16, 0, 0)
      apply_part_pred(br, x4 + 2, y4, 2, 4, r1, 4, mb_x * 16, mb_y * 16, 8, 0)
    end

    private def decode_p_8x8_pred(br : BitReader, mb_x : Int32, mb_y : Int32, *, ref0_only : Bool) : Nil
      sub_types = StaticArray(Int32, 4).new { br.read_ue }
      ref_idxs = StaticArray(Int32, 4).new do
        (!ref0_only && @cur_num_ref_l0 > 1) ? br.read_te(@cur_num_ref_l0 - 1) : 0
      end

      4.times do |sub|
        sx4 = mb_x * 4 + SUB_MB_X4[sub]
        sy4 = mb_y * 4 + SUB_MB_Y4[sub]
        lx = SUB_MB_X4[sub] * 4
        ly = SUB_MB_Y4[sub] * 4
        ridx = ref_idxs[sub]
        decode_sub_mb_parts(br, sub_types[sub], sx4, sy4, ridx, mb_x * 16, mb_y * 16, lx, ly)
      end
    end

    private def decode_sub_mb_parts(
      br : BitReader,
      sub_type : Int32,
      sx4 : Int32,
      sy4 : Int32,
      ridx : Int32,
      mb_px : Int32,
      mb_py : Int32,
      lx : Int32,
      ly : Int32,
    ) : Nil
      case sub_type
      when 0 # 8x8
        apply_part_pred(br, sx4, sy4, 2, 2, ridx, 0, mb_px, mb_py, lx, ly)
      when 1 # 8x4 x 2
        apply_part_pred(br, sx4, sy4, 2, 1, ridx, 0, mb_px, mb_py, lx, ly)
        apply_part_pred(br, sx4, sy4 + 1, 2, 1, ridx, 0, mb_px, mb_py, lx, ly + 4)
      when 2 # 4x8 x 2
        apply_part_pred(br, sx4, sy4, 1, 2, ridx, 0, mb_px, mb_py, lx, ly)
        apply_part_pred(br, sx4 + 1, sy4, 1, 2, ridx, 0, mb_px, mb_py, lx + 4, ly)
      when 3 # 4x4 x 4
        4.times do |part_idx|
          dx4 = part_idx & 1
          dy4 = part_idx >> 1
          apply_part_pred(br, sx4 + dx4, sy4 + dy4, 1, 1, ridx, 0, mb_px, mb_py, lx + dx4 * 4, ly + dy4 * 4)
        end
      else
        raise Error.new("Invalid sub_mb_type #{sub_type}")
      end
    end

    private def apply_part_pred(
      br : BitReader,
      x4 : Int32,
      y4 : Int32,
      w4 : Int32,
      h4 : Int32,
      ridx : Int32,
      dir_mode : Int32,
      mb_px : Int32,
      mb_py : Int32,
      lx : Int32,
      ly : Int32,
    ) : Nil
      mvd_x = br.read_se
      mvd_y = br.read_se
      pmvx, pmvy = predict_mv(x4, y4, w4, h4, ridx, dir_mode)
      mvx = pmvx + mvd_x
      mvy = pmvy + mvd_y
      ref = ref_frame_for(ridx)
      set_block_inter_state(x4, y4, w4, h4, ridx.to_i8, ref.pic_id, mvx.to_i16, mvy.to_i16)
      InterPred.mc_luma(
        ref.y.to_unsafe, @stride_y, @stride_y, @mb_h * 16,
        @pred_y.to_unsafe + ly * 16 + lx, 16,
        mb_px + lx, mb_py + ly, w4 * 4, h4 * 4, mvx, mvy,
      )
      cx = lx >> 1
      cy = ly >> 1
      cw = w4 * 2
      ch = h4 * 2
      InterPred.mc_chroma(
        ref.u.to_unsafe, @stride_c, @stride_c, @mb_h * 8,
        @pred_u.to_unsafe + cy * 8 + cx, 8,
        (mb_px >> 1) + cx, (mb_py >> 1) + cy, cw, ch, mvx, mvy,
      )
      InterPred.mc_chroma(
        ref.v.to_unsafe, @stride_c, @stride_c, @mb_h * 8,
        @pred_v.to_unsafe + cy * 8 + cx, 8,
        (mb_px >> 1) + cx, (mb_py >> 1) + cy, cw, ch, mvx, mvy,
      )
    end

    private def mc_partition(
      ref : RefFrame,
      base_x : Int32,
      base_y : Int32,
      bw : Int32,
      bh : Int32,
      mv_x : Int32,
      mv_y : Int32,
      dst_y : Pointer(UInt8),
      dst_y_stride : Int32,
      dst_u : Pointer(UInt8),
      dst_v : Pointer(UInt8),
      dst_c_stride : Int32,
      *,
      direct_to_frame : Bool,
    ) : Nil
      y_out = direct_to_frame ? (dst_y + base_y * dst_y_stride + base_x) : dst_y
      c_off = direct_to_frame ? ((base_y >> 1) * dst_c_stride + (base_x >> 1)) : 0
      InterPred.mc_luma(ref.y.to_unsafe, @stride_y, @stride_y, @mb_h * 16, y_out, dst_y_stride, base_x, base_y, bw, bh, mv_x, mv_y)
      InterPred.mc_chroma(ref.u.to_unsafe, @stride_c, @stride_c, @mb_h * 8, dst_u + c_off, dst_c_stride, base_x >> 1, base_y >> 1, bw >> 1, bh >> 1, mv_x, mv_y)
      InterPred.mc_chroma(ref.v.to_unsafe, @stride_c, @stride_c, @mb_h * 8, dst_v + c_off, dst_c_stride, base_x >> 1, base_y >> 1, bw >> 1, bh >> 1, mv_x, mv_y)
    end

    private def decode_inter_luma_residual(br : BitReader, mb_x : Int32, mb_y : Int32, cbp_luma : Int32) : Nil
      coeffs = StaticArray(Int32, 16).new(0)
      res = StaticArray(Int32, 16).new(0)
      y0 = mb_y * 16
      x0 = mb_x * 16

      16.times do |blk_idx|
        bx4 = BLOCK_X4[blk_idx]
        by4 = BLOCK_Y4[blk_idx]
        x4 = mb_x * 4 + bx4
        y4 = mb_y * 4 + by4
        px = x0 + bx4 * 4
        py = y0 + by4 * 4
        pred_ptr = @pred_y.to_unsafe + by4 * 4 * 16 + bx4 * 4

        if (cbp_luma & (1 << (blk_idx >> 2))) != 0
          coeffs.to_unsafe.clear(16)
          tc = CAVLC.decode_block(br, coeffs.to_unsafe, 16, compute_nc_y(x4, y4))
          set_nnz_y(x4, y4, tc.to_u8)
          if tc > 0
            Transform.dequant_inverse_4x4(coeffs.to_unsafe, res.to_unsafe, @cur_qp)
            add_res_4x4(@cur_y.to_unsafe, @stride_y, px, py, pred_ptr, 16, res.to_unsafe)
          else
            copy_pred_4x4(@cur_y.to_unsafe, @stride_y, px, py, pred_ptr, 16)
          end
        else
          set_nnz_y(x4, y4, 0_u8)
          copy_pred_4x4(@cur_y.to_unsafe, @stride_y, px, py, pred_ptr, 16)
        end
      end
    end

    private def decode_and_reconstruct_chroma(br : BitReader, mb_x : Int32, mb_y : Int32, cbp_chroma : Int32) : Nil
      cy0 = mb_y * 8
      cx0 = mb_x * 8
      if cbp_chroma == 0
        clear_mb_nnz_c(mb_x, mb_y)
        8.times do |row|
          off = (cy0 + row) * @stride_c + cx0
          (@cur_u.to_unsafe + off).copy_from(@pred_u.to_unsafe + row * 8, 8)
          (@cur_v.to_unsafe + off).copy_from(@pred_v.to_unsafe + row * 8, 8)
        end
        return
      end

      @chroma_u_dc.to_unsafe.clear(4)
      @chroma_v_dc.to_unsafe.clear(4)
      CAVLC.decode_block(br, @chroma_u_dc.to_unsafe, 4, -1, zigzag: false)
      CAVLC.decode_block(br, @chroma_v_dc.to_unsafe, 4, -1, zigzag: false)

      @chroma_u_blocks.to_unsafe.clear(64)
      @chroma_v_blocks.to_unsafe.clear(64)
      if cbp_chroma == 2
        decode_chroma_ac_plane(br, @chroma_u_blocks.to_unsafe, @nnz_u, mb_x, mb_y)
        decode_chroma_ac_plane(br, @chroma_v_blocks.to_unsafe, @nnz_v, mb_x, mb_y)
      else
        clear_mb_nnz_c(mb_x, mb_y)
      end

      qp_c = Transform::CHROMA_QP[(@cur_qp + @cur_chroma_qp_offset).clamp(0, 51)]
      reconstruct_chroma_plane(@chroma_u_dc.to_unsafe, @chroma_u_blocks.to_unsafe, @pred_u.to_unsafe, @cur_u.to_unsafe, cx0, cy0, qp_c)
      reconstruct_chroma_plane(@chroma_v_dc.to_unsafe, @chroma_v_blocks.to_unsafe, @pred_v.to_unsafe, @cur_v.to_unsafe, cx0, cy0, qp_c)
    end

    private def decode_chroma_ac_plane(br : BitReader, blocks : Pointer(Int32), nnz : Slice(UInt8), mb_x : Int32, mb_y : Int32) : Nil
      4.times do |blk_idx|
        x2 = mb_x * 2 + CHROMA_X4[blk_idx]
        y2 = mb_y * 2 + CHROMA_Y4[blk_idx]
        tc = CAVLC.decode_block(br, blocks + blk_idx * 16, 15, compute_nc_c(nnz, x2, y2), start_idx: 1)
        set_nnz_c(nnz, x2, y2, tc.to_u8)
      end
    end

    private def reconstruct_chroma_plane(
      dc_in : Pointer(Int32),
      ac_blocks : Pointer(Int32),
      pred : Pointer(UInt8),
      dst : Pointer(UInt8),
      cx0 : Int32,
      cy0 : Int32,
      qp_c : Int32,
    ) : Nil
      dc_out = StaticArray(Int32, 4).new(0)
      Transform.inverse_hadamard_2x2_dequant(dc_in, dc_out.to_unsafe, qp_c)
      res = StaticArray(Int32, 16).new(0)
      4.times do |blk_idx|
        bx = CHROMA_X4[blk_idx] * 4
        by = CHROMA_Y4[blk_idx] * 4
        Transform.dequant_inverse_4x4(ac_blocks + blk_idx * 16, res.to_unsafe, qp_c, dc_override: dc_out[blk_idx])
        add_res_4x4(dst, @stride_c, cx0 + bx, cy0 + by, pred + by * 8 + bx, 8, res.to_unsafe)
      end
    end

    # --- MV Prediction (H.264 §8.4.1) ---

    private def derive_p_skip_mv(x4 : Int32, y4 : Int32) : Tuple(Int32, Int32)
      na = fetch_mv_neighbor(x4 - 1, y4)
      nb = fetch_mv_neighbor(x4, y4 - 1)
      if !na.avail || !nb.avail || zero_ref0?(na) || zero_ref0?(nb)
        return {0, 0}
      end
      predict_mv(x4, y4, 4, 4, 0, 0)
    end

    @[AlwaysInline]
    private def zero_ref0?(nb : MvNeighbor) : Bool
      nb.ref_idx == 0 && nb.mvx == 0 && nb.mvy == 0
    end

    # `dir_mode`: 0=normal, 1=16x8 top, 2=16x8 bottom, 3=8x16 left, 4=8x16 right
    private def predict_mv(x4 : Int32, y4 : Int32, w4 : Int32, h4 : Int32, ref_idx : Int32, dir_mode : Int32) : Tuple(Int32, Int32)
      na = fetch_mv_neighbor(x4 - 1, y4)
      nb = fetch_mv_neighbor(x4, y4 - 1)
      nc = fetch_mv_neighbor(x4 + w4, y4 - 1)
      nc = fetch_mv_neighbor(x4 - 1, y4 - 1) unless nc.avail

      if dir_override = directional_mv_override(dir_mode, ref_idx, na, nb, nc)
        return dir_override
      end
      return {na.mvx, na.mvy} if !nb.avail && !nc.avail && na.avail

      select_mv_by_ref(na, nb, nc, ref_idx)
    end

    private def directional_mv_override(
      dir_mode : Int32,
      ref_idx : Int32,
      na : MvNeighbor,
      nb : MvNeighbor,
      nc : MvNeighbor,
    ) : Tuple(Int32, Int32)?
      candidate = case dir_mode
                  when 1    then nb
                  when 2, 3 then na
                  when 4    then nc
                  else           return
                  end
      {candidate.mvx, candidate.mvy} if candidate.avail && candidate.ref_idx == ref_idx
    end

    private def select_mv_by_ref(na : MvNeighbor, nb : MvNeighbor, nc : MvNeighbor, ref_idx : Int32) : Tuple(Int32, Int32)
      ma = na.avail && na.ref_idx == ref_idx
      mb = nb.avail && nb.ref_idx == ref_idx
      mc = nc.avail && nc.ref_idx == ref_idx
      matches = (ma ? 1 : 0) + (mb ? 1 : 0) + (mc ? 1 : 0)
      if matches == 1
        chosen = ma ? na : (mb ? nb : nc)
        return {chosen.mvx, chosen.mvy}
      end
      {median3(na.mvx, nb.mvx, nc.mvx), median3(na.mvy, nb.mvy, nc.mvy)}
    end

    private def fetch_mv_neighbor(nx4 : Int32, ny4 : Int32) : MvNeighbor
      w4 = @mb_w * 4
      h4 = @mb_h * 4
      return MvNeighbor.new(false, -2, 0, 0) if nx4 < 0 || ny4 < 0 || nx4 >= w4 || ny4 >= h4
      mb_idx = (ny4 >> 2) * @mb_w + (nx4 >> 2)
      return MvNeighbor.new(false, -2, 0, 0) unless @mb_slice_id[mb_idx] == @cur_slice_id
      idx = ny4 * w4 + nx4
      ridx = @ref_idx[idx].to_i32
      return MvNeighbor.new(false, -2, 0, 0) if ridx == -2
      MvNeighbor.new(true, ridx, @mv_x[idx].to_i32, @mv_y[idx].to_i32)
    end

    @[AlwaysInline]
    private def median3(a : Int32, b : Int32, c : Int32) : Int32
      lo = a < b ? a : b
      hi = a > b ? a : b
      c < lo ? lo : (c > hi ? hi : c)
    end

    private def ref_frame_for(ref_idx : Int32) : RefFrame
      if ref_idx >= 0 && ref_idx < @ref_list_l0.size
        @ref_list_l0[ref_idx]
      elsif !@ref_list_l0.empty?
        @ref_list_l0[0]
      else
        raise Error.new("P-slice references missing DPB frame (ref_idx=#{ref_idx})")
      end
    end

    # --- Helpers for availability, state, residual add, and frame finalization ---

    private def intra_mb_avail?(mx : Int32, my : Int32) : Bool
      return false if mx < 0 || my < 0 || mx >= @mb_w || my >= @mb_h
      mb_idx = my * @mb_w + mx
      return false unless @mb_slice_id[mb_idx] == @cur_slice_id
      return true unless @cur_constrained_intra
      @mb_intra[mb_idx]
    end

    private def predict_intra4x4_mode(x4 : Int32, y4 : Int32) : Int32
      avail_a = x4 > 0 && intra_mb_avail?((x4 - 1) >> 2, y4 >> 2)
      avail_b = y4 > 0 && intra_mb_avail?(x4 >> 2, (y4 - 1) >> 2)
      return 2 unless avail_a && avail_b
      w4 = @mb_w * 4
      ma = @intra4x4_modes[y4 * w4 + x4 - 1].to_i32
      mb = @intra4x4_modes[(y4 - 1) * w4 + x4].to_i32
      ma < mb ? ma : mb
    end

    @[AlwaysInline]
    private def update_qp(br : BitReader) : Nil
      delta = br.read_se
      @cur_qp = (@cur_qp + delta + 52) % 52
    end

    private def compute_nc_y(x4 : Int32, y4 : Int32) : Int32
      w4 = @mb_w * 4
      avail_a = x4 > 0 && @mb_slice_id[(y4 >> 2) * @mb_w + ((x4 - 1) >> 2)] == @cur_slice_id
      avail_b = y4 > 0 && @mb_slice_id[((y4 - 1) >> 2) * @mb_w + (x4 >> 2)] == @cur_slice_id
      if avail_a && avail_b
        (@nnz_y.to_unsafe[y4 * w4 + x4 - 1].to_i32 + @nnz_y.to_unsafe[(y4 - 1) * w4 + x4].to_i32 + 1) >> 1
      elsif avail_a
        @nnz_y.to_unsafe[y4 * w4 + x4 - 1].to_i32
      elsif avail_b
        @nnz_y.to_unsafe[(y4 - 1) * w4 + x4].to_i32
      else
        0
      end
    end

    private def compute_nc_c(nnz : Slice(UInt8), x2 : Int32, y2 : Int32) : Int32
      w2 = @mb_w * 2
      avail_a = x2 > 0 && @mb_slice_id[(y2 >> 1) * @mb_w + ((x2 - 1) >> 1)] == @cur_slice_id
      avail_b = y2 > 0 && @mb_slice_id[((y2 - 1) >> 1) * @mb_w + (x2 >> 1)] == @cur_slice_id
      if avail_a && avail_b
        (nnz.to_unsafe[y2 * w2 + x2 - 1].to_i32 + nnz.to_unsafe[(y2 - 1) * w2 + x2].to_i32 + 1) >> 1
      elsif avail_a
        nnz.to_unsafe[y2 * w2 + x2 - 1].to_i32
      elsif avail_b
        nnz.to_unsafe[(y2 - 1) * w2 + x2].to_i32
      else
        0
      end
    end

    @[AlwaysInline]
    private def set_nnz_y(x4 : Int32, y4 : Int32, val : UInt8) : Nil
      @nnz_y.to_unsafe[y4 * (@mb_w * 4) + x4] = val
    end

    @[AlwaysInline]
    private def set_nnz_c(nnz : Slice(UInt8), x2 : Int32, y2 : Int32, val : UInt8) : Nil
      nnz.to_unsafe[y2 * (@mb_w * 2) + x2] = val
    end

    private def clear_mb_nnz_y(mb_x : Int32, mb_y : Int32) : Nil
      4.times do |row|
        4.times { |col| set_nnz_y(mb_x * 4 + col, mb_y * 4 + row, 0_u8) }
      end
    end

    private def clear_mb_nnz_c(mb_x : Int32, mb_y : Int32) : Nil
      2.times do |row|
        2.times do |col|
          set_nnz_c(@nnz_u, mb_x * 2 + col, mb_y * 2 + row, 0_u8)
          set_nnz_c(@nnz_v, mb_x * 2 + col, mb_y * 2 + row, 0_u8)
        end
      end
    end

    private def clear_mb_nnz(mb_x : Int32, mb_y : Int32) : Nil
      clear_mb_nnz_y(mb_x, mb_y)
      clear_mb_nnz_c(mb_x, mb_y)
    end

    private def set_mb_intra4x4_dc(mb_x : Int32, mb_y : Int32) : Nil
      w4 = @mb_w * 4
      4.times do |row|
        off = (mb_y * 4 + row) * w4 + mb_x * 4
        4.times { |col| @intra4x4_modes[off + col] = 2_u8 }
      end
    end

    private def set_mb_inter_state(mb_x : Int32, mb_y : Int32, ref_idx : Int8, pic_id : Int32, mvx : Int16, mvy : Int16) : Nil
      set_block_inter_state(mb_x * 4, mb_y * 4, 4, 4, ref_idx, pic_id, mvx, mvy)
    end

    private def set_block_inter_state(x4 : Int32, y4 : Int32, w4 : Int32, h4 : Int32, ref_idx : Int8, pic_id : Int32, mvx : Int16, mvy : Int16) : Nil
      w_all = @mb_w * 4
      h4.times do |row|
        off = (y4 + row) * w_all + x4
        w4.times do |col|
          idx = off + col
          @ref_idx[idx] = ref_idx
          @ref_pic_id[idx] = pic_id
          @mv_x[idx] = mvx
          @mv_y[idx] = mvy
        end
      end
    end

    private def copy_mb_pred_to_frame(mb_x : Int32, mb_y : Int32) : Nil
      y0 = mb_y * 16
      x0 = mb_x * 16
      16.times do |row|
        (@cur_y.to_unsafe + (y0 + row) * @stride_y + x0).copy_from(@pred_y.to_unsafe + row * 16, 16)
      end
      cy0 = mb_y * 8
      cx0 = mb_x * 8
      8.times do |row|
        off = (cy0 + row) * @stride_c + cx0
        (@cur_u.to_unsafe + off).copy_from(@pred_u.to_unsafe + row * 8, 8)
        (@cur_v.to_unsafe + off).copy_from(@pred_v.to_unsafe + row * 8, 8)
      end
    end

    @[AlwaysInline]
    private def copy_pred_4x4(dst : Pointer(UInt8), dst_stride : Int32, x0 : Int32, y0 : Int32, pred : Pointer(UInt8), pred_stride : Int32) : Nil
      4.times do |row|
        (dst + (y0 + row) * dst_stride + x0).copy_from(pred + row * pred_stride, 4)
      end
    end

    @[AlwaysInline]
    private def add_res_4x4(dst : Pointer(UInt8), dst_stride : Int32, x0 : Int32, y0 : Int32, pred : Pointer(UInt8), pred_stride : Int32, res : Pointer(Int32)) : Nil
      4.times do |row|
        d_row = dst + (y0 + row) * dst_stride + x0
        p_row = pred + row * pred_stride
        r_row = res + row * 4
        4.times do |col|
          d_row[col] = (p_row[col].to_i32 + r_row[col]).clamp(0, 255).to_u8
        end
      end
    end

    private def finish_frame(header : SliceHeader, sps : SPS, pps : PPS) : DecodedFrame
      ctx = Deblock::Context.new(
        y: @cur_y.to_unsafe,
        u: @cur_u.to_unsafe,
        v: @cur_v.to_unsafe,
        stride_y: @stride_y,
        stride_c: @stride_c,
        mb_w: @mb_w,
        mb_h: @mb_h,
        mb_qp: @mb_qp,
        mb_intra: @mb_intra,
        mb_slice_id: @mb_slice_id,
        mb_deblock_idc: @mb_deblock_idc,
        mb_alpha_off: @mb_alpha_off,
        mb_beta_off: @mb_beta_off,
        chroma_qp_offset: pps.chroma_qp_index_offset,
        nnz_y: @nnz_y,
        ref_pic_id: @ref_pic_id,
        mv_x: @mv_x,
        mv_y: @mv_y,
      )
      Deblock.filter_frame(ctx)
      @dpb.store_reference(@cur_y, @cur_u, @cur_v, header, sps, @cur_pic_id)
      build_cropped_frame(sps)
    end

    private def build_cropped_frame(sps : SPS) : DecodedFrame
      disp_w = sps.display_width
      disp_h = sps.display_height
      cw = disp_w // 2
      ch = disp_h // 2
      off_x = sps.crop_left * 2
      off_y = sps.crop_top * 2
      coff_x = sps.crop_left
      coff_y = sps.crop_top

      y_out = Bytes.new(disp_w * disp_h)
      u_out = Bytes.new(cw * ch)
      v_out = Bytes.new(cw * ch)

      disp_h.times do |row|
        (y_out.to_unsafe + row * disp_w).copy_from(@cur_y.to_unsafe + (off_y + row) * @stride_y + off_x, disp_w)
      end
      ch.times do |row|
        src_off = (coff_y + row) * @stride_c + coff_x
        (u_out.to_unsafe + row * cw).copy_from(@cur_u.to_unsafe + src_off, cw)
        (v_out.to_unsafe + row * cw).copy_from(@cur_v.to_unsafe + src_off, cw)
      end

      DecodedFrame.new(
        width: disp_w,
        height: disp_h,
        y_plane: y_out,
        u_plane: u_out,
        v_plane: v_out,
        y_stride: disp_w,
        uv_stride: cw,
        keyframe: @cur_frame_keyframe,
        color_space: sps.color_space,
        color_range: sps.color_range,
      )
    end
  end
end
