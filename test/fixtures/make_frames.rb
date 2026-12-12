# Writes test/fixtures/frames_64x48.yuyv: two YUYV frames of 64x48, raw, one
# after the other (12288 bytes). Run it with ruby or mruby, from anywhere:
#
#   ruby test/fixtures/make_frames.rb
#
# The frames are synthetic. Each byte follows from its position, so that
# test/camera_test.rb can say what every luma byte must be, and so that Y, U
# and V differ everywhere it matters: a reader that took a chroma byte for
# luma would fail. yuyv_frame below is the same as in the test.

# Frame `f` of width x height, as a binary String: Y0 U Y1 V for each pair of
# pixels. It is packed row by row, because an mruby Array holds at most
# 131072 elements, fewer than a 640x480 frame has bytes.
def yuyv_frame(width, height, f)
  frame = ""
  height.times do |y|
    row = []
    (width / 2).times do |pair|
      x = pair * 2
      row << ((x * 3 + y * 7 + f * 31) & 255)         # Y0
      row << ((200 - pair - f) & 255)                  # U
      row << (((x + 1) * 3 + y * 7 + f * 31) & 255)    # Y1
      row << ((y * 5 + 17 + f) & 255)                  # V
    end
    frame << row.pack("C*")
  end
  frame
end

path = File.join(File.dirname(__FILE__), "frames_64x48.yuyv")
File.open(path, "wb") do |file|
  2.times { |f| file.write(yuyv_frame(64, 48, f)) }
end
puts "wrote #{path}"
