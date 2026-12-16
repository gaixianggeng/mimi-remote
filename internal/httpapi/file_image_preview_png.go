package httpapi

import (
	"bytes"
	"encoding/binary"
)

type filePNGPreviewMetadata struct {
	depth       byte
	keepPNG     bool
	colorChunks [][]byte
}

const pngHeaderBytes = 8 + 12 + 13 // PNG 签名和完整 IHDR 块。

// 沿块边界读取图片属性，压缩像素数据不参与关键字匹配。源图的完整性仍由 PNG 解码器检查。
func readFilePNGPreviewMetadata(source []byte) *filePNGPreviewMetadata {
	if len(source) < pngHeaderBytes || !bytes.HasPrefix(source, []byte("\x89PNG\r\n\x1a\n")) ||
		binary.BigEndian.Uint32(source[8:12]) != 13 || string(source[12:16]) != "IHDR" {
		return nil
	}
	meta := &filePNGPreviewMetadata{depth: source[24], keepPNG: source[24] == 16}
	colorType := source[25]
	seen := map[string]bool{}
	for rest := source[pngHeaderBytes:]; len(rest) >= 12; {
		size := binary.BigEndian.Uint32(rest[:4])
		if uint64(size) > uint64(len(rest)-12) {
			return nil
		}
		chunk := rest[:12+int(size)]
		rest = rest[len(chunk):]
		kind := string(chunk[4:8])
		switch kind {
		case "acTL", "fcTL", "fdAT", "sBIT":
			// 多帧或要求精确通道位数的图保留原件。
			return nil
		case "tEXt", "iTXt", "zTXt":
			// XMP 也可能为照片指定方向；其他普通注释不会妨碍缩图。
			if bytes.HasPrefix(chunk[8:len(chunk)-4], []byte("XML:com.adobe.xmp\x00")) {
				return nil
			}
		case "eXIf":
			if seen[kind] || !uprightTIFFOrientation(chunk[8:len(chunk)-4]) {
				return nil
			}
			seen[kind] = true
		case "iCCP", "cICP", "gAMA", "cHRM", "mDCV", "cLLI", "sRGB":
			if seen[kind] {
				return nil
			}
			seen[kind] = true
			meta.colorChunks = append(meta.colorChunks, chunk)
			if kind == "sRGB" && (size != 1 || chunk[8] > 3) {
				return nil
			}
			if kind != "sRGB" || chunk[8] != 0 {
				// iCCP 可能是 Display P3 等工作空间，保留色彩块，并按原有精度编码 PNG。
				meta.keepPNG = true
			}
		case "IEND":
			if meta.keepPNG && (colorType == 0 || colorType == 4) {
				// 本地缩放输出 RGB。灰阶 ICC 不能贴到 RGB 文件上。
				return nil
			}
			return meta
		}
	}
	return nil
}

func uprightTIFFOrientation(data []byte) bool {
	if len(data) < 8 {
		return false
	}
	var order binary.ByteOrder
	switch string(data[:2]) {
	case "II":
		order = binary.LittleEndian
	case "MM":
		order = binary.BigEndian
	default:
		return false
	}
	if order.Uint16(data[2:4]) != 42 {
		return false
	}
	offset := int64(order.Uint32(data[4:8]))
	if offset < 8 || offset > int64(len(data)-2) {
		return false
	}
	directory := data[offset:]
	count := int(order.Uint16(directory[:2]))
	if len(directory) < 2+12*count+4 {
		return false
	}
	// 主图方向在 IFD0；其他目录描述缩略图或相机信息。
	seen := false
	for i := 0; i < count; i++ {
		field := directory[2+12*i : 2+12*(i+1)]
		if order.Uint16(field[:2]) == 0x0112 {
			if seen || order.Uint16(field[2:4]) != 3 || order.Uint32(field[4:8]) != 1 ||
				order.Uint16(field[8:10]) != 1 {
				return false
			}
			seen = true
		}
	}
	return true
}

// Go 的 PNG 编码器只产生 IHDR/IDAT/IEND。将与原 RGB 采样对应的色彩块放回原顺序，
// 包括 ICC 的压缩内容和 CRC；不复制源图尺寸、EXIF、iDOT 或动画信息。
func (m *filePNGPreviewMetadata) withColorChunks(encoded []byte) []byte {
	if len(m.colorChunks) == 0 {
		return encoded
	}
	size := len(encoded)
	for _, chunk := range m.colorChunks {
		size += len(chunk)
	}
	result := make([]byte, 0, size)
	result = append(result, encoded[:pngHeaderBytes]...)
	for _, chunk := range m.colorChunks {
		result = append(result, chunk...)
	}
	return append(result, encoded[pngHeaderBytes:]...)
}
