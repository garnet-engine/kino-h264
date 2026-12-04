module Kino::H264
  # A single reconstructed reference picture stored in the Decoded Picture Buffer (DPB).
  class RefFrame
    getter y : Slice(UInt8)
    getter u : Slice(UInt8)
    getter v : Slice(UInt8)
    getter frame_num : Int32
    getter pic_id : Int32
    property pic_num : Int32
    property? long_term : Bool
    property long_term_frame_idx : Int32

    def initialize(
      @y : Slice(UInt8),
      @u : Slice(UInt8),
      @v : Slice(UInt8),
      @frame_num : Int32,
      @pic_id : Int32,
      @long_term : Bool = false,
      @long_term_frame_idx : Int32 = 0,
    )
      @pic_num = @frame_num
    end
  end

  # ITU-T H.264 Section 8.2.4 / 8.2.5 Decoded Picture Buffer (DPB) with
  # sliding-window reference management, MMCO operations, and L0 list ordering.
  class DPB
    @refs = [] of RefFrame
    @max_long_term_frame_idx : Int32 = -1
    @next_pic_id : Int32 = 1

    def clear : Nil
      @refs.clear
      @max_long_term_frame_idx = -1
    end

    def next_pic_id : Int32
      id = @next_pic_id
      @next_pic_id += 1
      id
    end

    # Builds Reference Picture List 0 for a P-slice (H.264 §8.2.4.2.1 & §8.2.4.3.1).
    def build_ref_list_l0(header : SliceHeader, sps : SPS) : Array(RefFrame)
      max_fn = sps.max_frame_num
      cur_fn = header.frame_num
      @refs.each do |ref|
        next if ref.long_term?
        ref.pic_num = ref.frame_num > cur_fn ? (ref.frame_num - max_fn) : ref.frame_num
      end

      short_term = @refs.reject(&.long_term?).sort_by! { |ref| -ref.pic_num }
      long_term = @refs.select(&.long_term?).sort_by!(&.long_term_frame_idx)
      list = short_term + long_term

      apply_l0_modifications(list, header, max_fn) unless header.ref_pic_list_mods.empty?

      active = header.num_ref_idx_l0_active
      if list.size > active
        list.truncate(0, active)
      elsif !list.empty?
        while list.size < active
          list << list.last
        end
      end
      list
    end

    # Stores a completed reference frame and updates reference markings (H.264 §8.2.5).
    def store_reference(
      y : Slice(UInt8),
      u : Slice(UInt8),
      v : Slice(UInt8),
      header : SliceHeader,
      sps : SPS,
      pic_id : Int32,
    ) : Nil
      return if header.nal_ref_idc == 0

      if header.idr_pic_flag?
        clear
        if header.long_term_reference_flag?
          @max_long_term_frame_idx = 0
          @refs << RefFrame.new(y.dup, u.dup, v.dup, header.frame_num, pic_id, long_term: true, long_term_frame_idx: 0)
        elsif sps.max_num_ref_frames > 0
          @refs << RefFrame.new(y.dup, u.dup, v.dup, header.frame_num, pic_id)
        end
        return
      end

      mark_current_as_lt : Int32? = nil
      if header.adaptive_ref_pic_marking_mode_flag?
        mark_current_as_lt = apply_mmco(header, sps)
      else
        apply_sliding_window(header.frame_num, sps)
      end

      return if sps.max_num_ref_frames <= 0 && mark_current_as_lt.nil?

      if lt_idx = mark_current_as_lt
        @refs.reject! { |ref| ref.long_term? && ref.long_term_frame_idx == lt_idx }
        @refs << RefFrame.new(y.dup, u.dup, v.dup, header.frame_num, pic_id, long_term: true, long_term_frame_idx: lt_idx)
      else
        @refs << RefFrame.new(y.dup, u.dup, v.dup, header.frame_num, pic_id)
      end
    end

    private def apply_l0_modifications(list : Array(RefFrame), header : SliceHeader, max_fn : Int32) : Nil
      pic_num_pred = header.frame_num
      ref_idx = 0
      header.ref_pic_list_mods.each do |mod|
        target = case mod.idc
                 when 0, 1
                   pic_num_pred, pic_num = step_pic_num(pic_num_pred, mod.idc, mod.value + 1, header.frame_num, max_fn)
                   @refs.find { |ref| !ref.long_term? && ref.pic_num == pic_num }
                 when 2
                   @refs.find { |ref| ref.long_term? && ref.long_term_frame_idx == mod.value }
                 end
        next unless target
        list.delete(target)
        insert_pos = ref_idx < list.size ? ref_idx : list.size
        list.insert(insert_pos, target)
        ref_idx += 1
      end
    end

    private def step_pic_num(pred : Int32, idc : Int32, diff : Int32, cur_fn : Int32, max_fn : Int32) : Tuple(Int32, Int32)
      no_wrap = if idc == 0
                  val = pred - diff
                  val < 0 ? val + max_fn : val
                else
                  val = pred + diff
                  val >= max_fn ? val - max_fn : val
                end
      pic_num = no_wrap > cur_fn ? (no_wrap - max_fn) : no_wrap
      {no_wrap, pic_num}
    end

    private def apply_sliding_window(cur_fn : Int32, sps : SPS) : Nil
      max_refs = sps.max_num_ref_frames
      return if max_refs <= 0
      max_fn = sps.max_frame_num
      while @refs.size >= max_refs
        oldest = @refs.reject(&.long_term?).min_by? do |ref|
          ref.frame_num > cur_fn ? (ref.frame_num - max_fn) : ref.frame_num
        end
        break unless oldest
        @refs.delete(oldest)
      end
    end

    private def apply_mmco(header : SliceHeader, sps : SPS) : Int32?
      cur_fn = header.frame_num
      max_fn = sps.max_frame_num
      @refs.each do |ref|
        next if ref.long_term?
        ref.pic_num = ref.frame_num > cur_fn ? (ref.frame_num - max_fn) : ref.frame_num
      end

      mark_current_lt : Int32? = nil
      header.mmco_ops.each do |op|
        if op.op == 6
          mark_current_lt = op.arg1
        else
          exec_mmco_op(op, cur_fn)
        end
      end
      mark_current_lt
    end

    private def exec_mmco_op(op : MmcoOp, cur_fn : Int32) : Nil
      case op.op
      when 1
        pic_num = cur_fn - (op.arg1 + 1)
        @refs.reject! { |ref| !ref.long_term? && ref.pic_num == pic_num }
      when 2
        @refs.reject! { |ref| ref.long_term? && ref.long_term_frame_idx == op.arg1 }
      when 3
        convert_short_to_long_term(cur_fn - (op.arg1 + 1), op.arg2)
      when 4
        @max_long_term_frame_idx = op.arg1 - 1
        @refs.reject! { |ref| ref.long_term? && ref.long_term_frame_idx > @max_long_term_frame_idx }
      when 5
        clear
      end
    end

    private def convert_short_to_long_term(pic_num : Int32, lt_idx : Int32) : Nil
      @refs.reject! { |ref| ref.long_term? && ref.long_term_frame_idx == lt_idx }
      if target = @refs.find { |ref| !ref.long_term? && ref.pic_num == pic_num }
        target.long_term = true
        target.long_term_frame_idx = lt_idx
      end
    end
  end
end
