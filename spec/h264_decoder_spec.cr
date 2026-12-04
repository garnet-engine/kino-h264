require "spec"
require "file_utils"
require "../src/kino-h264"
require "kino-mp4"

private def ffmpeg_bin : String
  Process.find_executable("ffmpeg") || "/opt/homebrew/bin/ffmpeg"
end

private def compute_psnr(expected : Bytes, actual : Bytes) : Float64
  expected.size.should eq(actual.size)
  mse = 0.0
  expected.size.times do |idx|
    diff = expected[idx].to_f64 - actual[idx].to_f64
    mse += diff * diff
  end
  mse /= expected.size.to_f64
  mse < 1e-12 ? 99.9 : 10.0 * Math.log10((255.0 * 255.0) / mse)
end

private def compute_rgb_rgba_psnr(rgb : Bytes, rgba : Bytes) : Float64
  pixels = rgb.size // 3
  rgba.size.should eq(pixels * 4)
  mse = 0.0
  pixels.times do |idx|
    dr = rgb[idx * 3].to_f64 - rgba[idx * 4].to_f64
    dg = rgb[idx * 3 + 1].to_f64 - rgba[idx * 4 + 1].to_f64
    db = rgb[idx * 3 + 2].to_f64 - rgba[idx * 4 + 2].to_f64
    mse += dr * dr + dg * dg + db * db
  end
  mse /= (pixels * 3).to_f64
  mse < 1e-12 ? 99.9 : 10.0 * Math.log10((255.0 * 255.0) / mse)
end

private def pack_i420(frame : Kino::H264::DecodedFrame) : Bytes
  cw = frame.width // 2
  ch = frame.height // 2
  y_bytes = frame.width * frame.height
  c_bytes = cw * ch
  buf = Bytes.new(y_bytes + c_bytes * 2)
  frame.height.times do |row|
    buf[row * frame.width, frame.width].copy_from(frame.y_plane[row * frame.y_stride, frame.width])
  end
  ch.times do |row|
    buf[y_bytes + row * cw, cw].copy_from(frame.u_plane[row * frame.uv_stride, cw])
    buf[y_bytes + c_bytes + row * cw, cw].copy_from(frame.v_plane[row * frame.uv_stride, cw])
  end
  buf
end

# Smooth multi-frame moving color pattern for Encoder -> Decoder round-trip tests.
private def make_moving_color_rgb(width : Int32, height : Int32, frame_idx : Int32) : Bytes
  rgb = Bytes.new(width * height * 3)
  box_x = 10 + frame_idx * 4
  box_y = 12 + frame_idx * 2
  height.times do |row|
    width.times do |col|
      off = (row * width + col) * 3
      if col >= box_x && col < box_x + 34 && row >= box_y && row < box_y + 30
        rgb[off] = 230_u8
        rgb[off + 1] = 135_u8
        rgb[off + 2] = 45_u8
      else
        rgb[off] = ((col * 210) // width + 20).clamp(0, 255).to_u8
        rgb[off + 1] = ((row * 210) // height + 20).clamp(0, 255).to_u8
        rgb[off + 2] = 155_u8
      end
    end
  end
  rgb
end

# Rich synthetic moving test scene with gradients, diagonal stripes, sharp edges,
# and moving blocks to exercise I_4x4, I_16x16, P_Skip, sub-MB partitions,
# quarter-pel MVs, multi-ref DPB, and in-loop deblocking.
private def make_complex_rgb(width : Int32, height : Int32, frame_idx : Int32) : Bytes
  rgb = Bytes.new(width * height * 3)
  box_x = 12 + frame_idx * 5
  box_y = 14 + (frame_idx * 3) // 2
  circle_cx = width - 36 - frame_idx * 3
  circle_cy = height - 30 - frame_idx * 2

  height.times do |row|
    width.times do |col|
      off = (row * width + col) * 3
      dx = col - circle_cx
      dy = row - circle_cy
      if col >= box_x && col < box_x + 34 && row >= box_y && row < box_y + 28
        stripe = (((col - box_x) + (row - box_y)) & 4) != 0 ? 40 : 0
        rgb[off] = (210 + stripe).clamp(0, 255).to_u8
        rgb[off + 1] = (90 + (col - box_x) * 3).clamp(0, 255).to_u8
        rgb[off + 2] = (35 + (row - box_y) * 4).clamp(0, 255).to_u8
      elsif dx * dx + dy * dy <= 18 * 18
        rgb[off] = (40 + (dx + 18) * 5).clamp(0, 255).to_u8
        rgb[off + 1] = (220 - (dy + 18) * 3).clamp(0, 255).to_u8
        rgb[off + 2] = 200_u8
      else
        band = ((col + row) % 29) < 3 ? 35 : 0
        rgb[off] = ((col * 190) // width + 24 + band).clamp(0, 255).to_u8
        rgb[off + 1] = ((row * 180) // height + 24).clamp(0, 255).to_u8
        rgb[off + 2] = (140 - (col * 60) // width + band).clamp(0, 255).to_u8
      end
    end
  end
  rgb
end

private def run_ffmpeg(args : Array(String)) : Nil
  err = IO::Memory.new
  status = Process.run(ffmpeg_bin, args: args, output: Process::Redirect::Close, error: err)
  unless status.success?
    raise "ffmpeg failed (#{args.join(" ")}): #{err}"
  end
end

describe Kino::H264::Decoder do
  it "round-trips Kino::H264::Encoder -> Kino::H264::Decoder (SW & HW) with PSNR > 34 dB and cropping" do
    w = 130
    h = 98
    enc = Kino::H264::Encoder.new(w, h, fps: 30, qp: 18, gop_size: 8)
    avcc = Kino::HW::AnnexB.build_avcc(enc.sps, enc.pps)

    sw_dec = Kino::H264::Decoder.from_avcc(avcc, hardware: false)
    sw_dec.hardware_active?.should be_false

    annex_io = IO::Memory.new
    annex_io.write(Bytes[0_u8, 0_u8, 0_u8, 1_u8])
    annex_io.write(enc.sps)
    annex_io.write(Bytes[0_u8, 0_u8, 0_u8, 1_u8])
    annex_io.write(enc.pps)

    originals = [] of Bytes
    12.times do |idx|
      rgb = make_moving_color_rgb(w, h, idx < 4 ? idx : (idx < 8 ? 3 : idx - 4))
      originals << rgb
      ef = enc.encode_rgb(rgb)
      annex_io.write(Bytes[0_u8, 0_u8, 0_u8, 1_u8])
      annex_io.write(ef.nal)

      frame = sw_dec.decode_nal(ef.nal)
      dec_frame = frame || raise "expected decoded frame #{idx}"
      dec_frame.width.should eq(w)
      dec_frame.height.should eq(h)
      dec_frame.keyframe?.should eq(ef.keyframe)

      rgba = dec_frame.to_rgba(bt709: true, full_range: false)
      compute_rgb_rgba_psnr(rgb, rgba).should be > 34.0

      # Verify to_nv12 and to_video_frame helpers
      y_nv12 = Bytes.new(w * h)
      uv_nv12 = Bytes.new(w * (h // 2))
      dec_frame.to_nv12(y_nv12, uv_nv12)
      y_nv12[0].should eq(dec_frame.y_plane[0])
      uv_nv12[0].should eq(dec_frame.u_plane[0])
      uv_nv12[1].should eq(dec_frame.v_plane[0])

      vf = dec_frame.to_video_frame(pts: idx / 30.0, duration: 1.0 / 30.0, index: idx)
      vf.pixel_format.should eq(Kino::Video::PixelFormat::I420)
      vf.width.should eq(w)
      vf.height.should eq(h)
      vf.keyframe?.should eq(ef.keyframe)
    end

    # Also test Annex-B stream decoding via default hardware path (VideoToolbox on macOS, SW fallback elsewhere)
    hw_dec = Kino::H264::Decoder.new(hardware: true)
    begin
      hw_frames = hw_dec.decode_annex_b_video_frames(annex_io.to_slice, fps: 30.0)
      hw_frames.size.should eq(12)
      hw_frames.each_with_index do |video_frame, idx|
        video_frame.width.should eq(w)
        video_frame.height.should eq(h)
        compute_rgb_rgba_psnr(originals[idx], video_frame.to_rgba).should be > 34.0
      end
    ensure
      hw_dec.close
    end
  end

  it "decodes real ffmpeg libx264 baseline streams (Annex-B & MP4/avcC) with PSNR > 45 dB on every frame" do
    w = 160
    h = 120
    num_frames = 15
    raw_rgb_file = File.tempfile("kino-h264-in", ".rgb")
    h264_file = File.tempfile("kino-h264-bitstream", ".h264")
    mp4_file = File.tempfile("kino-h264-mux", ".mp4")
    ref_yuv_file = File.tempfile("kino-h264-ref", ".yuv")
    begin
      File.open(raw_rgb_file.path, "wb") do |io|
        num_frames.times { |idx| io.write(make_complex_rgb(w, h, idx)) }
      end

      run_ffmpeg([
        "-y", "-v", "error",
        "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", "#{w}x#{h}", "-r", "30",
        "-i", raw_rgb_file.path,
        "-c:v", "libx264", "-profile:v", "baseline", "-pix_fmt", "yuv420p",
        "-g", "10", "-crf", "22",
        h264_file.path,
      ])
      run_ffmpeg([
        "-y", "-v", "error",
        "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", "#{w}x#{h}", "-r", "30",
        "-i", raw_rgb_file.path,
        "-c:v", "libx264", "-profile:v", "baseline", "-pix_fmt", "yuv420p",
        "-g", "10", "-crf", "22",
        "-movflags", "+faststart",
        mp4_file.path,
      ])
      run_ffmpeg([
        "-y", "-v", "error",
        "-i", h264_file.path,
        "-f", "rawvideo", "-pix_fmt", "yuv420p",
        ref_yuv_file.path,
      ])

      ref_yuv = File.read(ref_yuv_file.path).to_slice
      frame_yuv_bytes = w * h * 3 // 2
      ref_yuv.size.should eq(frame_yuv_bytes * num_frames)

      # 1. Pure-Crystal software decoder on Annex-B .h264
      sw_annex = Kino::H264::Decoder.new(hardware: false)
      annex_frames = sw_annex.decode_annex_b(File.read(h264_file.path).to_slice)
      annex_frames.size.should eq(num_frames)
      annex_frames.each_with_index do |frame, idx|
        frame.width.should eq(w)
        frame.height.should eq(h)
        frame.keyframe?.should eq(idx == 0 || idx == 10)
        got_yuv = pack_i420(frame)
        ref_slice = ref_yuv[idx * frame_yuv_bytes, frame_yuv_bytes]
        compute_psnr(ref_slice, got_yuv).should be > 45.0
      end

      # 2. Pure-Crystal software decoder via MP4 avcC + AVCC samples (Kino::MP4::Reader)
      File.open(mp4_file.path, "rb") do |io|
        reader = Kino::MP4::Reader.new(io)
        track = reader.first_video_track || raise "missing video track"
        sw_mp4 = Kino::H264::Decoder.from_avcc(track.codec_config, hardware: false)
        sw_mp4.hardware_active?.should be_false

        decoded_count = 0
        while sample = reader.read_sample(track.id)
          dec = sw_mp4.decode_avcc_sample(sample.data) || raise "expected decoded MP4 frame #{decoded_count}"
          dec.width.should eq(w)
          dec.height.should eq(h)
          ref_slice = ref_yuv[decoded_count * frame_yuv_bytes, frame_yuv_bytes]
          compute_psnr(ref_slice, pack_i420(dec)).should be > 45.0
          decoded_count += 1
        end
        decoded_count.should eq(num_frames)

        # Verify reset clears DPB and allows clean re-decoding from frame 0
        sw_mp4.reset
        reader.seek(track.id, 0_i64).should be_true
        first_sample = reader.read_sample(track.id) || raise "missing sample 0 after seek"
        re_decoded = sw_mp4.decode_avcc_sample(first_sample.data) || raise "expected decoded frame 0 after reset"
        compute_psnr(ref_yuv[0, frame_yuv_bytes], pack_i420(re_decoded)).should be > 45.0
      end

      # 3. Hardware-accelerated path (`hardware: true`, VideoToolbox on macOS) via MP4 avcC
      File.open(mp4_file.path, "rb") do |io|
        reader = Kino::MP4::Reader.new(io)
        track = reader.first_video_track || raise "missing video track"
        hw_mp4 = Kino::H264::Decoder.from_avcc(track.codec_config, hardware: true)
        begin
          hw_mp4.hardware_active?.should eq(Kino::HW.decode_supported?("avc1"))
          decoded_count = 0
          while sample = reader.read_sample(track.id)
            vf = hw_mp4.decode_avcc_video_frame(sample.data, index: decoded_count) || raise "expected HW frame #{decoded_count}"
            frame = Kino::H264::DecodedFrame.from_video_frame(vf)
            ref_slice = ref_yuv[decoded_count * frame_yuv_bytes, frame_yuv_bytes]
            compute_psnr(ref_slice, pack_i420(frame)).should be > 45.0
            decoded_count += 1
          end
          decoded_count.should eq(num_frames)
        ensure
          hw_mp4.close
        end
      end
    ensure
      raw_rgb_file.delete
      h264_file.delete
      mp4_file.delete
      ref_yuv_file.delete
    end
  end

  it "accurately decodes non-16-aligned and multi-ref/multi-slice libx264 baseline streams" do
    w = 138
    h = 102
    num_frames = 10
    raw_rgb_file = File.tempfile("kino-h264-adv-in", ".rgb")
    h264_file = File.tempfile("kino-h264-adv", ".h264")
    ref_yuv_file = File.tempfile("kino-h264-adv-ref", ".yuv")
    begin
      File.open(raw_rgb_file.path, "wb") do |io|
        num_frames.times { |idx| io.write(make_complex_rgb(w, h, idx)) }
      end
      run_ffmpeg([
        "-y", "-v", "error",
        "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", "#{w}x#{h}", "-r", "24",
        "-i", raw_rgb_file.path,
        "-c:v", "libx264", "-profile:v", "baseline", "-pix_fmt", "yuv420p",
        "-preset", "veryslow", "-refs", "4", "-slices", "2",
        "-x264-params", "constrained-intra=1:deblock=2,-2:chroma-qp-offset=-4",
        "-g", "6", "-crf", "20",
        h264_file.path,
      ])
      run_ffmpeg([
        "-y", "-v", "error",
        "-i", h264_file.path,
        "-f", "rawvideo", "-pix_fmt", "yuv420p",
        ref_yuv_file.path,
      ])

      ref_yuv = File.read(ref_yuv_file.path).to_slice
      frame_yuv_bytes = w * h * 3 // 2
      dec = Kino::H264::Decoder.new(hardware: false)
      frames = dec.decode_annex_b(File.read(h264_file.path).to_slice)
      frames.size.should eq(num_frames)
      frames.each_with_index do |frame, idx|
        frame.width.should eq(w)
        frame.height.should eq(h)
        compute_psnr(ref_yuv[idx * frame_yuv_bytes, frame_yuv_bytes], pack_i420(frame)).should be > 45.0
      end
    ensure
      raw_rgb_file.delete
      h264_file.delete
      ref_yuv_file.delete
    end
  end
end
