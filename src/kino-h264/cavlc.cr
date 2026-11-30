module Kino::H264
  # Exact ITU-T H.264 Section 9.2 CAVLC entropy coding tables and block encoder.
  module CAVLC
    # Each VLC entry stores `{code, length}`.
    alias VLC = Tuple(UInt16, UInt8)

    # ITU-T H.264 Table 9-4: codeNum (0..47) -> coded_block_pattern for Inter macroblocks.
    INTER_CODE_TO_CBP = StaticArray[
      0, 16, 1, 2, 4, 8, 32, 3, 5, 10, 12, 15, 47, 7, 11, 13,
      14, 6, 9, 31, 35, 37, 42, 44, 33, 34, 36, 40, 39, 43, 45, 46,
      17, 18, 20, 24, 19, 21, 26, 28, 23, 27, 29, 30, 22, 25, 38, 41,
    ]

    # Inverse lookup: cbp (0..47) -> codeNum for Inter macroblocks.
    INTER_CBP_TO_CODE = begin
      table = StaticArray(Int32, 48).new(0)
      INTER_CODE_TO_CBP.each_with_index { |cbp, code| table[cbp] = code }
      table
    end

    @[AlwaysInline]
    def self.inter_cbp_code(cbp : Int32) : Int32
      INTER_CBP_TO_CODE[cbp]
    end

    # ITU-T H.264 Table 9-5: coeff_token for 0 <= nC < 2.
    # Indexed by total_coeff (0..16), trailing_ones (0..3).
    COEFF_TOKEN_0 = StaticArray[
      StaticArray[{1_u16, 1_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}],
      StaticArray[{5_u16, 6_u8}, {1_u16, 2_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}],
      StaticArray[{7_u16, 8_u8}, {4_u16, 6_u8}, {1_u16, 3_u8}, {0_u16, 0_u8}],
      StaticArray[{7_u16, 9_u8}, {6_u16, 8_u8}, {5_u16, 7_u8}, {3_u16, 5_u8}],
      StaticArray[{7_u16, 10_u8}, {6_u16, 9_u8}, {5_u16, 8_u8}, {3_u16, 6_u8}],
      StaticArray[{7_u16, 11_u8}, {6_u16, 10_u8}, {5_u16, 9_u8}, {4_u16, 7_u8}],
      StaticArray[{15_u16, 13_u8}, {6_u16, 11_u8}, {5_u16, 10_u8}, {4_u16, 8_u8}],
      StaticArray[{11_u16, 13_u8}, {14_u16, 13_u8}, {5_u16, 11_u8}, {4_u16, 9_u8}],
      StaticArray[{8_u16, 13_u8}, {10_u16, 13_u8}, {13_u16, 13_u8}, {4_u16, 10_u8}],
      StaticArray[{15_u16, 14_u8}, {14_u16, 14_u8}, {9_u16, 13_u8}, {4_u16, 11_u8}],
      StaticArray[{11_u16, 14_u8}, {10_u16, 14_u8}, {13_u16, 14_u8}, {12_u16, 13_u8}],
      StaticArray[{15_u16, 15_u8}, {14_u16, 15_u8}, {9_u16, 14_u8}, {12_u16, 14_u8}],
      StaticArray[{11_u16, 15_u8}, {10_u16, 15_u8}, {13_u16, 15_u8}, {8_u16, 14_u8}],
      StaticArray[{15_u16, 16_u8}, {1_u16, 15_u8}, {9_u16, 15_u8}, {12_u16, 15_u8}],
      StaticArray[{11_u16, 16_u8}, {14_u16, 16_u8}, {13_u16, 16_u8}, {8_u16, 15_u8}],
      StaticArray[{7_u16, 16_u8}, {10_u16, 16_u8}, {9_u16, 16_u8}, {12_u16, 16_u8}],
      StaticArray[{4_u16, 16_u8}, {6_u16, 16_u8}, {5_u16, 16_u8}, {8_u16, 16_u8}],
    ]

    # ITU-T H.264 Table 9-5: coeff_token for 2 <= nC < 4.
    COEFF_TOKEN_1 = StaticArray[
      StaticArray[{3_u16, 2_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}],
      StaticArray[{11_u16, 6_u8}, {2_u16, 2_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}],
      StaticArray[{7_u16, 6_u8}, {7_u16, 5_u8}, {3_u16, 3_u8}, {0_u16, 0_u8}],
      StaticArray[{7_u16, 7_u8}, {10_u16, 6_u8}, {9_u16, 6_u8}, {5_u16, 4_u8}],
      StaticArray[{7_u16, 8_u8}, {6_u16, 6_u8}, {5_u16, 6_u8}, {4_u16, 4_u8}],
      StaticArray[{4_u16, 8_u8}, {6_u16, 7_u8}, {5_u16, 7_u8}, {6_u16, 5_u8}],
      StaticArray[{7_u16, 9_u8}, {6_u16, 8_u8}, {5_u16, 8_u8}, {8_u16, 6_u8}],
      StaticArray[{15_u16, 11_u8}, {6_u16, 9_u8}, {5_u16, 9_u8}, {4_u16, 6_u8}],
      StaticArray[{11_u16, 11_u8}, {14_u16, 11_u8}, {13_u16, 11_u8}, {4_u16, 7_u8}],
      StaticArray[{15_u16, 12_u8}, {10_u16, 11_u8}, {9_u16, 11_u8}, {4_u16, 9_u8}],
      StaticArray[{11_u16, 12_u8}, {14_u16, 12_u8}, {13_u16, 12_u8}, {12_u16, 11_u8}],
      StaticArray[{8_u16, 12_u8}, {10_u16, 12_u8}, {9_u16, 12_u8}, {8_u16, 11_u8}],
      StaticArray[{15_u16, 13_u8}, {14_u16, 13_u8}, {13_u16, 13_u8}, {12_u16, 12_u8}],
      StaticArray[{11_u16, 13_u8}, {10_u16, 13_u8}, {9_u16, 13_u8}, {12_u16, 13_u8}],
      StaticArray[{7_u16, 13_u8}, {11_u16, 14_u8}, {6_u16, 13_u8}, {8_u16, 13_u8}],
      StaticArray[{9_u16, 14_u8}, {8_u16, 14_u8}, {10_u16, 14_u8}, {1_u16, 13_u8}],
      StaticArray[{7_u16, 14_u8}, {6_u16, 14_u8}, {5_u16, 14_u8}, {4_u16, 14_u8}],
    ]

    # ITU-T H.264 Table 9-5: coeff_token for 4 <= nC < 8.
    COEFF_TOKEN_2 = StaticArray[
      StaticArray[{15_u16, 4_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}],
      StaticArray[{15_u16, 6_u8}, {14_u16, 4_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}],
      StaticArray[{11_u16, 6_u8}, {15_u16, 5_u8}, {13_u16, 4_u8}, {0_u16, 0_u8}],
      StaticArray[{8_u16, 6_u8}, {12_u16, 5_u8}, {14_u16, 5_u8}, {12_u16, 4_u8}],
      StaticArray[{15_u16, 7_u8}, {10_u16, 5_u8}, {11_u16, 5_u8}, {11_u16, 4_u8}],
      StaticArray[{11_u16, 7_u8}, {8_u16, 5_u8}, {9_u16, 5_u8}, {10_u16, 4_u8}],
      StaticArray[{9_u16, 7_u8}, {14_u16, 6_u8}, {13_u16, 6_u8}, {9_u16, 4_u8}],
      StaticArray[{8_u16, 7_u8}, {10_u16, 6_u8}, {9_u16, 6_u8}, {8_u16, 4_u8}],
      StaticArray[{15_u16, 8_u8}, {14_u16, 7_u8}, {13_u16, 7_u8}, {13_u16, 5_u8}],
      StaticArray[{11_u16, 8_u8}, {14_u16, 8_u8}, {10_u16, 7_u8}, {12_u16, 6_u8}],
      StaticArray[{15_u16, 9_u8}, {10_u16, 8_u8}, {13_u16, 8_u8}, {12_u16, 7_u8}],
      StaticArray[{11_u16, 9_u8}, {14_u16, 9_u8}, {9_u16, 8_u8}, {12_u16, 8_u8}],
      StaticArray[{8_u16, 9_u8}, {10_u16, 9_u8}, {13_u16, 9_u8}, {8_u16, 8_u8}],
      StaticArray[{13_u16, 10_u8}, {7_u16, 9_u8}, {9_u16, 9_u8}, {12_u16, 9_u8}],
      StaticArray[{9_u16, 10_u8}, {12_u16, 10_u8}, {11_u16, 10_u8}, {10_u16, 10_u8}],
      StaticArray[{5_u16, 10_u8}, {8_u16, 10_u8}, {7_u16, 10_u8}, {6_u16, 10_u8}],
      StaticArray[{1_u16, 10_u8}, {4_u16, 10_u8}, {3_u16, 10_u8}, {2_u16, 10_u8}],
    ]

    # ITU-T H.264 Table 9-5: coeff_token for Chroma DC 2x2 (nC == -1).
    COEFF_TOKEN_CHROMA_DC = StaticArray[
      StaticArray[{1_u16, 2_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}],
      StaticArray[{7_u16, 6_u8}, {1_u16, 1_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}],
      StaticArray[{4_u16, 6_u8}, {6_u16, 6_u8}, {1_u16, 3_u8}, {0_u16, 0_u8}],
      StaticArray[{3_u16, 6_u8}, {3_u16, 7_u8}, {2_u16, 7_u8}, {5_u16, 6_u8}],
      StaticArray[{2_u16, 6_u8}, {3_u16, 8_u8}, {2_u16, 8_u8}, {0_u16, 7_u8}],
    ]

    # ITU-T H.264 Table 9-7: total_zeros for 4x4 blocks (total_coeff = 1..15).
    # Indexed by [total_coeff - 1][total_zeros].
    TOTAL_ZEROS_4X4 = StaticArray[
      # tc = 1 (zeros 0..15)
      StaticArray[
        {1_u16, 1_u8}, {3_u16, 3_u8}, {2_u16, 3_u8}, {3_u16, 4_u8},
        {2_u16, 4_u8}, {3_u16, 5_u8}, {2_u16, 5_u8}, {3_u16, 6_u8},
        {2_u16, 6_u8}, {3_u16, 7_u8}, {2_u16, 7_u8}, {3_u16, 8_u8},
        {2_u16, 8_u8}, {3_u16, 9_u8}, {2_u16, 9_u8}, {1_u16, 9_u8},
      ],
      # tc = 2 (zeros 0..14)
      StaticArray[
        {7_u16, 3_u8}, {6_u16, 3_u8}, {5_u16, 3_u8}, {4_u16, 3_u8},
        {3_u16, 3_u8}, {5_u16, 4_u8}, {4_u16, 4_u8}, {3_u16, 4_u8},
        {2_u16, 4_u8}, {3_u16, 5_u8}, {2_u16, 5_u8}, {3_u16, 6_u8},
        {2_u16, 6_u8}, {1_u16, 6_u8}, {0_u16, 6_u8}, {0_u16, 0_u8},
      ],
      # tc = 3 (zeros 0..13)
      StaticArray[
        {5_u16, 4_u8}, {7_u16, 3_u8}, {6_u16, 3_u8}, {5_u16, 3_u8},
        {4_u16, 4_u8}, {3_u16, 4_u8}, {4_u16, 3_u8}, {3_u16, 3_u8},
        {2_u16, 4_u8}, {3_u16, 5_u8}, {2_u16, 5_u8}, {1_u16, 6_u8},
        {1_u16, 5_u8}, {0_u16, 6_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
      ],
      # tc = 4 (zeros 0..12)
      StaticArray[
        {3_u16, 5_u8}, {7_u16, 3_u8}, {5_u16, 4_u8}, {4_u16, 4_u8},
        {6_u16, 3_u8}, {5_u16, 3_u8}, {4_u16, 3_u8}, {3_u16, 4_u8},
        {3_u16, 3_u8}, {2_u16, 4_u8}, {2_u16, 5_u8}, {1_u16, 5_u8},
        {0_u16, 5_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
      ],
      # tc = 5 (zeros 0..11)
      StaticArray[
        {5_u16, 4_u8}, {4_u16, 4_u8}, {3_u16, 4_u8}, {7_u16, 3_u8},
        {6_u16, 3_u8}, {5_u16, 3_u8}, {4_u16, 3_u8}, {3_u16, 3_u8},
        {2_u16, 4_u8}, {1_u16, 5_u8}, {1_u16, 4_u8}, {0_u16, 5_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
      ],
      # tc = 6 (zeros 0..10)
      StaticArray[
        {1_u16, 6_u8}, {1_u16, 5_u8}, {7_u16, 3_u8}, {6_u16, 3_u8},
        {5_u16, 3_u8}, {4_u16, 3_u8}, {3_u16, 3_u8}, {2_u16, 3_u8},
        {1_u16, 4_u8}, {1_u16, 3_u8}, {0_u16, 6_u8}, {0_u16, 0_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
      ],
      # tc = 7 (zeros 0..9)
      StaticArray[
        {1_u16, 6_u8}, {1_u16, 5_u8}, {5_u16, 3_u8}, {4_u16, 3_u8},
        {3_u16, 3_u8}, {3_u16, 2_u8}, {2_u16, 3_u8}, {1_u16, 4_u8},
        {1_u16, 3_u8}, {0_u16, 6_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
      ],
      # tc = 8 (zeros 0..8)
      StaticArray[
        {1_u16, 6_u8}, {1_u16, 4_u8}, {1_u16, 5_u8}, {3_u16, 3_u8},
        {3_u16, 2_u8}, {2_u16, 2_u8}, {2_u16, 3_u8}, {1_u16, 3_u8},
        {0_u16, 6_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
      ],
      # tc = 9 (zeros 0..7)
      StaticArray[
        {1_u16, 6_u8}, {0_u16, 6_u8}, {1_u16, 4_u8}, {3_u16, 2_u8},
        {2_u16, 2_u8}, {1_u16, 3_u8}, {1_u16, 2_u8}, {1_u16, 5_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
      ],
      # tc = 10 (zeros 0..6)
      StaticArray[
        {1_u16, 5_u8}, {0_u16, 5_u8}, {1_u16, 3_u8}, {3_u16, 2_u8},
        {2_u16, 2_u8}, {1_u16, 2_u8}, {1_u16, 4_u8}, {0_u16, 0_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
      ],
      # tc = 11 (zeros 0..5)
      StaticArray[
        {0_u16, 4_u8}, {1_u16, 4_u8}, {1_u16, 3_u8}, {2_u16, 3_u8},
        {1_u16, 1_u8}, {3_u16, 3_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
      ],
      # tc = 12 (zeros 0..4)
      StaticArray[
        {0_u16, 4_u8}, {1_u16, 4_u8}, {1_u16, 2_u8}, {1_u16, 1_u8},
        {1_u16, 3_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
      ],
      # tc = 13 (zeros 0..3)
      StaticArray[
        {0_u16, 3_u8}, {1_u16, 3_u8}, {1_u16, 1_u8}, {1_u16, 2_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
      ],
      # tc = 14 (zeros 0..2)
      StaticArray[
        {0_u16, 2_u8}, {1_u16, 2_u8}, {1_u16, 1_u8}, {0_u16, 0_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
      ],
      # tc = 15 (zeros 0..1)
      StaticArray[
        {0_u16, 1_u8}, {1_u16, 1_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
        {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8},
      ],
    ]

    # ITU-T H.264 Table 9-9a: total_zeros for Chroma DC 2x2 (total_coeff = 1..3).
    TOTAL_ZEROS_DC2X2 = StaticArray[
      StaticArray[{1_u16, 1_u8}, {1_u16, 2_u8}, {1_u16, 3_u8}, {0_u16, 3_u8}],
      StaticArray[{1_u16, 1_u8}, {1_u16, 2_u8}, {0_u16, 2_u8}, {0_u16, 0_u8}],
      StaticArray[{1_u16, 1_u8}, {0_u16, 1_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}],
    ]

    # ITU-T H.264 Table 9-10: run_before for zerosLeft = 1..6 (rows 0..5).
    RUN_BEFORE = StaticArray[
      # zerosLeft = 1 (run 0..1)
      StaticArray[{1_u16, 1_u8}, {0_u16, 1_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}],
      # zerosLeft = 2 (run 0..2)
      StaticArray[{1_u16, 1_u8}, {1_u16, 2_u8}, {0_u16, 2_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}],
      # zerosLeft = 3 (run 0..3)
      StaticArray[{3_u16, 2_u8}, {2_u16, 2_u8}, {1_u16, 2_u8}, {0_u16, 2_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}],
      # zerosLeft = 4 (run 0..4)
      StaticArray[{3_u16, 2_u8}, {2_u16, 2_u8}, {1_u16, 2_u8}, {1_u16, 3_u8}, {0_u16, 3_u8}, {0_u16, 0_u8}, {0_u16, 0_u8}],
      # zerosLeft = 5 (run 0..5)
      StaticArray[{3_u16, 2_u8}, {2_u16, 2_u8}, {3_u16, 3_u8}, {2_u16, 3_u8}, {1_u16, 3_u8}, {0_u16, 3_u8}, {0_u16, 0_u8}],
      # zerosLeft = 6 (run 0..6)
      StaticArray[{3_u16, 2_u8}, {0_u16, 3_u8}, {1_u16, 3_u8}, {3_u16, 3_u8}, {2_u16, 3_u8}, {5_u16, 3_u8}, {4_u16, 3_u8}],
    ]

    # ITU-T H.264 Table 9-10: run_before for zerosLeft > 6 (run 0..14).
    RUN_BEFORE_GT6 = StaticArray[
      {7_u16, 3_u8}, {6_u16, 3_u8}, {5_u16, 3_u8}, {4_u16, 3_u8},
      {3_u16, 3_u8}, {2_u16, 3_u8}, {1_u16, 3_u8}, {1_u16, 4_u8},
      {1_u16, 5_u8}, {1_u16, 6_u8}, {1_u16, 7_u8}, {1_u16, 8_u8},
      {1_u16, 9_u8}, {1_u16, 10_u8}, {1_u16, 11_u8},
    ]

    # Encodes a scanned coefficient array *coeffs* of length *max_num_coeff*
    # (16 for 4x4 full / I_16x16 DC, 15 for I_16x16 AC / Chroma AC, 4 for Chroma DC)
    # using CAVLC with neighbor context *nc* (-1 for Chroma DC 2x2).
    # Returns `total_coeff` (number of non-zero coefficients encoded).
    def self.encode_block(bw : BitWriter, coeffs : Pointer(Int32), max_num_coeff : Int32, nc : Int32) : Int32
      # Scan in reverse to gather non-zero levels, trailing ones, runs, and total_zeros.
      levels = uninitialized Int32[16]
      runs = uninitialized Int32[16]
      total_coeff = 0
      total_zeros = 0
      trailing_ones = 0
      counting_t1 = true
      zero_run = 0
      found_first = false

      idx = max_num_coeff - 1
      while idx >= 0
        c = coeffs[idx]
        if c != 0
          if found_first
            runs[total_coeff - 1] = zero_run
            total_zeros += zero_run
          end
          found_first = true
          zero_run = 0
          levels[total_coeff] = c
          if counting_t1 && c.abs == 1 && trailing_ones < 3
            trailing_ones += 1
          else
            counting_t1 = false
          end
          total_coeff += 1
        elsif found_first
          zero_run += 1
        end
        idx -= 1
      end
      if found_first
        runs[total_coeff - 1] = zero_run
        total_zeros += zero_run
      end

      # 1. coeff_token
      write_coeff_token(bw, total_coeff, trailing_ones, nc)
      return 0 if total_coeff == 0

      # 2. Trailing ones signs (0 = positive, 1 = negative)
      trailing_ones.times do |i|
        bw.write_bit(levels[i] < 0 ? 1 : 0)
      end

      # 3. Remaining non-zero levels (ITU-T H.264 Section 9.2.2)
      suffix_length = (total_coeff > 10 && trailing_ones < 3) ? 1 : 0
      i = trailing_ones
      while i < total_coeff
        level = levels[i]
        level_code = level > 0 ? ((level << 1) - 2) : ((-level << 1) - 1)
        if i == trailing_ones && trailing_ones < 3
          level_code -= 2
        end

        prefix_limit = suffix_length == 0 ? 14 : 15
        if (level_code >> suffix_length) < prefix_limit
          prefix = level_code >> suffix_length
          bw.write_bits(0_u32, prefix) if prefix > 0
          bw.write_bit(1)
          if suffix_length > 0
            mask = (1_u32 << suffix_length) - 1_u32
            bw.write_bits(level_code.to_u32 & mask, suffix_length)
          end
        elsif suffix_length == 0 && level_code < 30
          bw.write_bits(0_u32, 14)
          bw.write_bit(1)
          bw.write_bits((level_code - 14).to_u32, 4)
        else
          # Escape code (level_prefix >= 15) per ITU-T H.264 Section 9.2.2
          if suffix_length == 0
            level_code -= 30
          else
            level_code -= (15 << suffix_length)
          end
          prefix = 15
          suffix_bits = 12
          while level_code >= (1 << suffix_bits)
            level_code -= (1 << suffix_bits)
            prefix += 1
            suffix_bits = prefix - 3
          end
          bw.write_bits(0_u32, prefix)
          bw.write_bit(1)
          bw.write_bits(level_code.to_u32, suffix_bits)
        end

        # Update suffixLength per H.264 Section 9.2.2
        suffix_length = 1 if suffix_length == 0
        if level.abs > (3 << (suffix_length - 1)) && suffix_length < 6
          suffix_length += 1
        end
        i += 1
      end

      # 4. total_zeros (omitted if total_coeff == max_num_coeff)
      if total_coeff < max_num_coeff
        vlc = if max_num_coeff == 4
                TOTAL_ZEROS_DC2X2[total_coeff - 1][total_zeros]
              else
                TOTAL_ZEROS_4X4[total_coeff - 1][total_zeros]
              end
        bw.write_bits(vlc[0].to_u32, vlc[1].to_i)
      end

      # 5. run_before for each coefficient except the last (or once zeros_left == 0)
      zeros_left = total_zeros
      i = 0
      while i < total_coeff - 1 && zeros_left > 0
        run = runs[i]
        vlc = zeros_left <= 6 ? RUN_BEFORE[zeros_left - 1][run] : RUN_BEFORE_GT6[run]
        bw.write_bits(vlc[0].to_u32, vlc[1].to_i)
        zeros_left -= run
        i += 1
      end

      total_coeff
    end

    private def self.write_coeff_token(bw : BitWriter, total_coeff : Int32, trailing_ones : Int32, nc : Int32) : Nil
      if nc == -1
        vlc = COEFF_TOKEN_CHROMA_DC[total_coeff][trailing_ones]
        bw.write_bits(vlc[0].to_u32, vlc[1].to_i)
      elsif nc < 2
        vlc = COEFF_TOKEN_0[total_coeff][trailing_ones]
        bw.write_bits(vlc[0].to_u32, vlc[1].to_i)
      elsif nc < 4
        vlc = COEFF_TOKEN_1[total_coeff][trailing_ones]
        bw.write_bits(vlc[0].to_u32, vlc[1].to_i)
      elsif nc < 8
        vlc = COEFF_TOKEN_2[total_coeff][trailing_ones]
        bw.write_bits(vlc[0].to_u32, vlc[1].to_i)
      else
        if total_coeff == 0
          bw.write_bits(3_u32, 6)
        else
          bw.write_bits((((total_coeff - 1) << 2) | trailing_ones).to_u32, 6)
        end
      end
    end
  end
end
