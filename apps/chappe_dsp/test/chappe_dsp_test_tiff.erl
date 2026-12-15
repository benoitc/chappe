%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% Minimal pure-Erlang bi-level TIFF-F generator (1728x100 standard A4 R8 fax
%% page) for softfax integration tests.
-module(chappe_dsp_test_tiff).

-export([write_page/1]).

-spec write_page(file:filename_all()) -> ok.
write_page(Path) ->
    Width = 1728,
    Height = 100,
    RowBytes = Width div 8,
    %% Alternating white and horizontal black bars so the page has real image data.
    WhiteRow = binary:copy(<<0>>, RowBytes),
    StripeRow = binary:copy(<<16#AA>>, RowBytes),
    Pixels = iolist_to_binary([
        case (Y div 10) rem 2 of
            0 -> WhiteRow;
            1 -> StripeRow
        end
     || Y <- lists:seq(0, Height - 1)
    ]),
    PixelLen = byte_size(Pixels),
    %% Layout:
    %%   0..7:      TIFF header (II, 42, IFD offset = 8)
    %%   8..169:    IFD (2 byte count + 13 * 12 bytes + 4 byte next IFD = 162 bytes)
    %%   170..177:  XResolution rational (204 / 1)
    %%   178..185:  YResolution rational (98 / 1)
    %%   186..end:  Pixel strip data
    XResOff = 170,
    YResOff = 178,
    PixOff = 186,
    Entries = [
        %% NewSubfileType = FILETYPE_PAGE (2)
        ifd_long(254, 2),
        %% ImageWidth = 1728
        ifd_long(256, Width),
        %% ImageLength = 100
        ifd_long(257, Height),
        %% BitsPerSample = 1
        ifd_short(258, 1),
        %% Compression = 1 (uncompressed)
        ifd_short(259, 1),
        %% PhotometricInterpretation = 0 (MinIsWhite)
        ifd_short(262, 0),
        %% StripOffsets
        ifd_long(273, PixOff),
        %% SamplesPerPixel = 1
        ifd_short(277, 1),
        %% RowsPerStrip = Height
        ifd_long(278, Height),
        %% StripByteCounts
        ifd_long(279, PixelLen),
        %% XResolution = 204 dpi
        ifd_rational(282, XResOff),
        %% YResolution = 98 lpi
        ifd_rational(283, YResOff),
        %% ResolutionUnit = 2 (inch)
        ifd_short(296, 2)
    ],
    IfdCount = length(Entries),
    Bin = iolist_to_binary([
        <<"II", 42:16/little, 8:32/little>>,
        <<IfdCount:16/little>>,
        Entries,
        <<0:32/little>>,
        <<204:32/little, 1:32/little>>,
        <<98:32/little, 1:32/little>>,
        Pixels
    ]),
    ok = filelib:ensure_dir(Path),
    ok = file:write_file(Path, Bin).

ifd_short(Tag, Val) ->
    <<Tag:16/little, 3:16/little, 1:32/little, Val:16/little, 0:16/little>>.

ifd_long(Tag, Val) ->
    <<Tag:16/little, 4:16/little, 1:32/little, Val:32/little>>.

ifd_rational(Tag, Offset) ->
    <<Tag:16/little, 5:16/little, 1:32/little, Offset:32/little>>.
