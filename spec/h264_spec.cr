require "spec"
require "file_utils"
require "json"
require "../src/kino-h264"
require "../../kino-mp4/src/kino-mp4"

private def check_prefix_free(entries : Enumerable(Kino::H264::CAVLC::VLC), expected_sum : UInt64 = 65_536_u64) : Nil
  used = Slice(Bool).new(65_536, false)
  sum = 0_u64
  entries.each do |(code, len)|
    next if len == 0
    shift = 16 - len.to_i
    start = code.to_i << shift
    span = 1 << shift
    span.times do |i|
      used[start + i].should be_false
      used[start + i] = true
    end
    sum += span.to_u64
  end
  sum.should eq(expected_sum)
end

private def make_test_rgb(width : Int32, height : Int32, frame : Int32) : Bytes
  rgb = Bytes.new(width * height * 3)
  height.times do |y|
    width.times do |x|
      off = (y * width + x) * 3
      # Smooth gradient + moving bright rectangle so both intra and inter P-frames are exercised.
      in_box = (x >= 10 + frame * 3 && x < 42 + frame * 3 && y >= 12 && y < 44)
      if in_box
        rgb[off] = 235_u8
        rgb[off + 1] = 140_u8
        rgb[off + 2] = 40_u8
      else
        rgb[off] = ((x * 220) // width + 16).clamp(0, 255).to_u8
        rgb[off + 1] = ((y * 220) // height + 16).clamp(0, 255).to_u8
        rgb[off + 2] = 160_u8
      end
    end
  end
  rgb
end

describe Kino::H264 do
  it "has complete, prefix-free CAVLC VLC tables matching ITU-T H.264" do
    # Tables 9-5 (CT0..2) and 9-7 (tc=1) reserve the all-zero prefix per H.264 spec.
    check_prefix_free(Kino::H264::CAVLC::COEFF_TOKEN_0.flat_map(&.to_a), 65_534_u64)
    check_prefix_free(Kino::H264::CAVLC::COEFF_TOKEN_1.flat_map(&.to_a), 65_528_u64)
    check_prefix_free(Kino::H264::CAVLC::COEFF_TOKEN_2.flat_map(&.to_a), 65_472_u64)
    check_prefix_free(Kino::H264::CAVLC::COEFF_TOKEN_CHROMA_DC.flat_map(&.to_a), 65_536_u64)
    Kino::H264::CAVLC::TOTAL_ZEROS_4X4.each_with_index do |row, idx|
      check_prefix_free(row, idx == 0 ? 65_408_u64 : 65_536_u64)
    end
    Kino::H264::CAVLC::TOTAL_ZEROS_DC2X2.each { |row| check_prefix_free(row) }
    Kino::H264::CAVLC::RUN_BEFORE.each { |row| check_prefix_free(row) }
  end

  it "encodes IDR and P frames at arbitrary (non-16-aligned) resolutions and decodes cleanly via ffmpeg" do
    dir = File.tempname("kino-h264-spec")
    Dir.mkdir_p(dir)
    mp4 = File.join(dir, "video.mp4")
    decoded_raw = File.join(dir, "decoded.rgb")
    begin
      # 130x98 is even, not a multiple of 16 -> exercises SPS cropping!
      w = 130
      h = 98
      enc = Kino::H264::Encoder.new(w, h, fps: 30, qp: 22, gop_size: 10)
      vc = Kino::MP4::VideoTrackConfig.new(enc.width, enc.height, 30_000_u32, enc.sps, enc.pps)
      mux = Kino::MP4::Writer.new(mp4, vc)

      originals = [] of Bytes
      15.times do |f|
        # Frames 0..4 move, frames 5..9 are static (exercises P_Skip), frame 10 is second IDR.
        rgb = make_test_rgb(w, h, f < 5 ? f : (f < 10 ? 4 : f - 5))
        originals << rgb
        encoded = enc.encode_rgb(rgb)
        encoded.keyframe.should eq(f == 0 || f == 10)
        mux.write_video_nal(encoded.nal, 1000_u32, keyframe: encoded.keyframe)
      end
      mux.finish

      # Decode with ffmpeg and verify ZERO errors/warnings and high pixel fidelity!
      ffmpeg = Process.find_executable("ffmpeg") || "/opt/homebrew/bin/ffmpeg"
      err = IO::Memory.new
      status = Process.run(
        ffmpeg,
        args: ["-v", "error", "-i", mp4, "-f", "rawvideo", "-pix_fmt", "rgb24", decoded_raw],
        output: Process::Redirect::Close,
        error: err,
      )
      err.to_s.should eq("")
      status.success?.should be_true

      dec = File.read(decoded_raw).to_slice
      frame_bytes = w * h * 3
      dec.size.should eq(frame_bytes * 15)

      # Compute PSNR across all 15 decoded frames (IDR, P_L0_16x16, P_Skip, and 2nd IDR).
      15.times do |f|
        orig = originals[f]
        got = dec[f * frame_bytes, frame_bytes]
        mse = 0.0
        frame_bytes.times do |i|
          d = orig[i].to_f64 - got[i].to_f64
          mse += d * d
        end
        mse /= frame_bytes
        psnr = mse < 1e-6 ? 99.0 : 10.0 * Math.log10((255.0 * 255.0) / mse)
        psnr.should be > 30.0
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "streams fragmented MP4 directly to an arbitrary IO and supports viewport region cropping" do
    dir = File.tempname("kino-fmp4-spec")
    Dir.mkdir_p(dir)
    fmp4_path = File.join(dir, "stream.mp4")
    decoded_raw = File.join(dir, "stream.rgb")
    begin
      src_w = 160
      src_h = 120
      region = Kino::H264::Region.new(20, 16, 80, 64)
      enc = Kino::H264::Encoder.new(80, 64, fps: 30, qp: 22, gop_size: 5)
      vc = Kino::MP4::VideoTrackConfig.new(enc.width, enc.height, 30_000_u32, enc.sps, enc.pps)

      # Stream fragmented MP4 into an arbitrary non-seekable-style IO::Memory.
      stream_io = IO::Memory.new
      mux = Kino::MP4::Writer.new(stream_io, vc, fragmented: true)

      10.times do |f|
        rgb = make_test_rgb(src_w, src_h, f)
        encoded = enc.encode_rgb(rgb, src_w, src_h, region: region)
        mux.write_video_nal(encoded.nal, 1000_u32, keyframe: encoded.keyframe)
      end
      mux.finish
      mux.fragments_written.should eq(2) # 2 GOPs of 5 frames

      # Verify top-level box sequence is ftyp -> moov -> moof -> mdat -> moof -> mdat.
      raw = stream_io.to_slice
      boxes = [] of String
      pos = 0
      while pos + 8 <= raw.size
        size = IO::ByteFormat::BigEndian.decode(UInt32, raw[pos, 4]).to_i
        boxes << String.new(raw[pos + 4, 4])
        pos += size
      end
      boxes.should eq(["ftyp", "moov", "moof", "mdat", "moof", "mdat"])

      # Decode the streamed fMP4 bytes with ffmpeg and verify ZERO errors and exact frame count!
      File.write(fmp4_path, raw)
      ffmpeg = Process.find_executable("ffmpeg") || "/opt/homebrew/bin/ffmpeg"
      err = IO::Memory.new
      status = Process.run(
        ffmpeg,
        args: ["-v", "error", "-i", fmp4_path, "-f", "rawvideo", "-pix_fmt", "rgb24", decoded_raw],
        output: Process::Redirect::Close,
        error: err,
      )
      err.to_s.should eq("")
      status.success?.should be_true
      File.size(decoded_raw).should eq(80 * 64 * 3 * 10)
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
