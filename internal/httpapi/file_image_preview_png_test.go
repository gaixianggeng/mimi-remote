package httpapi

import (
	"bytes"
	"context"
	"encoding/binary"
	"hash/crc32"
	"image"
	"image/color"
	"image/png"
	"testing"
)

func filePreviewTestChunk(kind string, payload []byte) []byte {
	chunk := make([]byte, len(payload)+12)
	binary.BigEndian.PutUint32(chunk, uint32(len(payload)))
	copy(chunk[4:8], kind)
	copy(chunk[8:], payload)
	binary.BigEndian.PutUint32(chunk[len(chunk)-4:], crc32.ChecksumIEEE(chunk[4:len(chunk)-4]))
	return chunk
}

func insertPreviewTestChunks(source []byte, chunks ...[]byte) []byte {
	result := bytes.Clone(source[:pngHeaderBytes])
	for _, chunk := range chunks {
		result = append(result, chunk...)
	}
	return append(result, source[pngHeaderBytes:]...)
}

func filePreviewTestEXIF(order binary.ByteOrder, orientation uint16) []byte {
	const size = 8 + 2 + 12 + 4
	data := make([]byte, size)
	if order == binary.BigEndian {
		copy(data, "MM")
	} else {
		copy(data, "II")
	}
	order.PutUint16(data[2:4], 42)
	order.PutUint32(data[4:8], 8)
	if orientation != 0 {
		order.PutUint16(data[8:10], 1)
		order.PutUint16(data[10:12], 0x0112)
		order.PutUint16(data[12:14], 3)
		order.PutUint32(data[14:18], 1)
		order.PutUint16(data[18:20], orientation)
	}
	return data
}

func TestFileImagePreviewReadPNGDisplayMetadata(t *testing.T) {
	picture := testHistoryNoisyPNG(t, 1800, 144)
	srgb := filePreviewTestChunk("sRGB", []byte{0})
	comment := filePreviewTestChunk("tEXt", []byte("Comment\x00eXIf iCCP acTL"))
	for _, order := range []binary.ByteOrder{binary.LittleEndian, binary.BigEndian} {
		for _, orientation := range []uint16{0, 1, 6} {
			exif := filePreviewTestChunk("eXIf", filePreviewTestEXIF(order, orientation))
			source := insertPreviewTestChunks(picture, srgb, exif, comment)
			preview, err := deriveLocalFileImage(context.Background(), "image/png", source)
			if err != nil {
				t.Fatal(err)
			}
			if orientation == 6 {
				if len(preview.data) != 0 {
					t.Fatal("rotated source should stay intact")
				}
			} else if preview.contentType != "image/jpeg" || len(preview.data) == 0 || len(preview.data) >= len(source) {
				t.Fatalf("expected a smaller preview for upright %s PNG with orientation %d", order, orientation)
			}
		}
	}

	badExif := filePreviewTestChunk("eXIf", []byte{0, 1})
	animation := filePreviewTestChunk("acTL", []byte{0, 0, 0, 2, 0, 0, 0, 0})
	xmp := filePreviewTestChunk("iTXt", []byte("XML:com.adobe.xmp\x00\x00\x00\x00\x00<tiff:Orientation>6</tiff:Orientation>"))
	for _, chunk := range [][]byte{badExif, animation, xmp} {
		if got := readFilePNGPreviewMetadata(insertPreviewTestChunks(picture, chunk)); got != nil {
			t.Fatalf("unexpected conversion of %s", chunk[4:8])
		}
	}
}

func TestFileImagePreviewKeeps16BitDisplayP3PNG(t *testing.T) {
	picture := image.NewNRGBA64(image.Rect(0, 0, 2000, 80))
	seed := uint32(7)
	for y := 0; y < 80; y++ {
		for x := 0; x < 2000; x++ {
			seed = seed*1664525 + 1013904223
			picture.SetNRGBA64(x, y, color.NRGBA64{R: uint16(seed >> 8), G: uint16(seed >> 16), B: uint16(seed), A: 0xffff})
		}
	}
	var encoded bytes.Buffer
	if err := png.Encode(&encoded, picture); err != nil {
		t.Fatal(err)
	}
	// PNG cICP 的 12/13/0/1 表示 Display P3 原色、sRGB 传递函数、RGB 矩阵、全范围。
	cicp := filePreviewTestChunk("cICP", []byte{12, 13, 0, 1})
	exif := filePreviewTestChunk("eXIf", filePreviewTestEXIF(binary.BigEndian, 1))
	source := insertPreviewTestChunks(encoded.Bytes(), cicp, exif)
	preview, err := deriveLocalFileImage(context.Background(), "image/png", source)
	if err != nil || preview.contentType != "image/png" || len(preview.data) >= len(source) {
		t.Fatalf("expected a compact PNG with unchanged color encoding, mime=%s err=%v", preview.contentType, err)
	}
	metadata := readFilePNGPreviewMetadata(preview.data)
	if metadata == nil || metadata.depth != 16 || len(metadata.colorChunks) != 1 || !bytes.Equal(cicp, metadata.colorChunks[0]) {
		t.Fatal("preview must keep the original bit depth and color chunk")
	}
	decoded, err := png.Decode(bytes.NewReader(preview.data))
	if err != nil || decoded.Bounds().Dx() != appServerHistoryMediaDerivedMaxDimension {
		t.Fatalf("expected a valid downsampled PNG: %v", err)
	}
}
