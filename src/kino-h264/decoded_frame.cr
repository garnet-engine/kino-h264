require "kino-hw"

module Kino::H264
  # A decoded planar YUV420p (I420) video frame produced by `Kino::H264::Decoder`.
  class DecodedFrame
    getter width : Int32
    getter height : Int32
    getter y_plane : Bytes
    getter u_plane : Bytes
    getter v_plane : Bytes
    getter y_stride : Int32
    getter uv_stride : Int32
    getter? keyframe : Bool
    getter color_space : Kino::Video::ColorSpace
    getter color_range : Kino::Video::ColorRange

    def initialize(
      @width : Int32,
      @height : Int32,
      @y_plane : Bytes,
      @u_plane : Bytes,
      @v_plane : Bytes,
      @y_stride : Int32,
      @uv_stride : Int32,
      @keyframe : Bool,
      @color_space : Kino::Video::ColorSpace = Kino::Video::ColorSpace::BT709,
      @color_range : Kino::Video::ColorRange = Kino::Video::ColorRange::Limited,
    )
    end

    # Builds a planar `I420` `DecodedFrame` from a universal `Kino::Video::Frame`
    # (deinterleaving `NV12` UV planes when coming from hardware decoders).
    def self.from_video_frame(frame : Kino::Video::Frame) : DecodedFrame
      if frame.pixel_format.i420?
        return new(
          frame.width,
          frame.height,
          frame.planes[0],
          frame.planes[1],
          frame.planes[2],
          frame.strides[0],
          frame.strides[1],
          frame.keyframe?,
          frame.color_space,
          frame.color_range,
        )
      end

      cw = (frame.width + 1) // 2
      ch = (frame.height + 1) // 2
      y_buf = Bytes.new(frame.width * frame.height)
      u_buf = Bytes.new(cw * ch)
      v_buf = Bytes.new(cw * ch)
      frame.to_i420(y_buf, u_buf, v_buf)
      new(
        frame.width,
        frame.height,
        y_buf,
        u_buf,
        v_buf,
        frame.width,
        cw,
        frame.keyframe?,
        frame.color_space,
        frame.color_range,
      )
    end

    # Wraps this `I420` frame as a universal `Kino::Video::Frame` without copying planes.
    def to_video_frame(pts : Float64 = 0.0, duration : Float64 = 0.0, index : Int32 = 0) : Kino::Video::Frame
      Kino::Video::Frame.new(
        @width,
        @height,
        Kino::Video::PixelFormat::I420,
        [@y_plane, @u_plane, @v_plane],
        [@y_stride, @uv_stride, @uv_stride],
        pts: pts,
        duration: duration,
        index: index,
        keyframe: @keyframe,
        color_space: @color_space,
        color_range: @color_range,
      )
    end

    # Copies planar Y and interleaved UV planes into NV12 destination buffers.
    # *y_dst* must be at least `width * height` bytes, and *uv_dst* must be at
    # least `width * (height // 2)` bytes.
    def to_nv12(y_dst : Bytes, uv_dst : Bytes) : Nil
      cw = @width // 2
      ch = @height // 2
      needed_y = @width * @height
      needed_uv = cw * 2 * ch
      raise ArgumentError.new("NV12 Y buffer too small (#{y_dst.size} < #{needed_y})") if y_dst.size < needed_y
      raise ArgumentError.new("NV12 UV buffer too small (#{uv_dst.size} < #{needed_uv})") if uv_dst.size < needed_uv

      y_src_ptr = @y_plane.to_unsafe
      y_dst_ptr = y_dst.to_unsafe
      @height.times do |row|
        (y_dst_ptr + row * @width).copy_from(y_src_ptr + row * @y_stride, @width)
      end

      u_src_ptr = @u_plane.to_unsafe
      v_src_ptr = @v_plane.to_unsafe
      uv_dst_ptr = uv_dst.to_unsafe
      uv_row_bytes = cw * 2
      ch.times do |row|
        u_row = u_src_ptr + row * @uv_stride
        v_row = v_src_ptr + row * @uv_stride
        dst_row = uv_dst_ptr + row * uv_row_bytes
        cw.times do |col|
          dst_row[col * 2] = u_row[col]
          dst_row[col * 2 + 1] = v_row[col]
        end
      end
    end

    # Converts this YUV420p frame to tightly packed RGBA8 into *dst*.
    def to_rgba(dst : Bytes, *, bt709 : Bool = false, full_range : Bool = false) : Nil
      needed = @width * @height * 4
      raise ArgumentError.new("RGBA buffer too small (#{dst.size} < #{needed})") if dst.size < needed

      y_off, cy, cr_r, cb_g, cr_g, cb_b = yuv_to_rgb_coeffs(bt709, full_range)
      y_ptr = @y_plane.to_unsafe
      u_ptr = @u_plane.to_unsafe
      v_ptr = @v_plane.to_unsafe
      dst_ptr = dst.to_unsafe

      @height.times do |row|
        y_row = y_ptr + row * @y_stride
        c_row_off = (row >> 1) * @uv_stride
        u_row = u_ptr + c_row_off
        v_row = v_ptr + c_row_off
        out_row = dst_ptr + row * @width * 4

        @width.times do |col|
          ccol = col >> 1
          yv = y_row[col].to_i32 - y_off
          uv = u_row[ccol].to_i32 - 128
          vv = v_row[ccol].to_i32 - 128
          y_term = cy * yv + 32_768

          r = (y_term + cr_r * vv) >> 16
          g = (y_term + cb_g * uv + cr_g * vv) >> 16
          b = (y_term + cb_b * uv) >> 16

          off = col * 4
          out_row[off] = r.clamp(0, 255).to_u8
          out_row[off + 1] = g.clamp(0, 255).to_u8
          out_row[off + 2] = b.clamp(0, 255).to_u8
          out_row[off + 3] = 255_u8
        end
      end
    end

    # Converts this YUV420p frame to a newly allocated tightly packed RGBA8 buffer.
    def to_rgba(*, bt709 : Bool = false, full_range : Bool = false) : Bytes
      dst = Bytes.new(@width * @height * 4)
      to_rgba(dst, bt709: bt709, full_range: full_range)
      dst
    end

    private def yuv_to_rgb_coeffs(bt709 : Bool, full_range : Bool) : Tuple(Int32, Int32, Int32, Int32, Int32, Int32)
      if bt709
        if full_range
          {0, 65_536, 103_206, -12_276, -30_679, 121_609}
        else
          {16, 76_309, 117_489, -13_975, -34_925, 138_438}
        end
      elsif full_range
        {0, 65_536, 91_881, -22_554, -46_802, 116_130}
      else
        {16, 76_309, 104_597, -25_675, -53_279, 132_201}
      end
    end
  end
end
