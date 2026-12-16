package httpapi

import (
	"bufio"
	"fmt"
	"image"
	"io"
	"os"
	"path/filepath"
	"strings"
	"unicode/utf8"
)

const fileUploadPreviewBytes = 128 << 10

var uploadArchiveTypes = map[string]string{
	".docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
	".xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
	".pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
	".odt":  "application/vnd.oasis.opendocument.text",
	".ods":  "application/vnd.oasis.opendocument.spreadsheet",
	".odp":  "application/vnd.oasis.opendocument.presentation",
	".zip":  "application/zip",
}

// 只有需要宿主解包的文件才返回预览。文本、图片和 PDF 由移动端从同一份暂存内容生成。
func inspectUploadedFile(name, path string) (contentType, preview string, err error) {
	ext := strings.ToLower(filepath.Ext(name))
	if mime, ok := uploadArchiveTypes[ext]; ok {
		preview, err := uploadedArchivePreview(path, ext)
		if err != nil || preview == "" {
			return "", "", fmt.Errorf("%w：无法预览此文档或压缩包", errUnsupportedFileUpload)
		}
		return mime, preview, nil
	}
	file, err := os.Open(path)
	if err != nil {
		return "", "", err
	}
	defer file.Close()

	switch ext {
	case ".exe", ".dll", ".com", ".msi", ".dylib", ".so", ".dmg", ".pkg", ".apk", ".ipa", ".bin":
		return "", "", errUnsupportedFileUpload
	case ".pdf":
		var header [5]byte
		if _, err := io.ReadFull(file, header[:]); err != nil || string(header[:]) != "%PDF-" {
			return "", "", fmt.Errorf("%w：PDF 文件头无效", errUnsupportedFileUpload)
		}
		return "application/pdf", "", nil
	case ".jpg", ".jpeg", ".png", ".gif", ".webp":
		format := ext[1:]
		if format == "jpg" {
			format = "jpeg"
		}
		config, detected, err := image.DecodeConfig(file)
		if err != nil || detected != format || !withinImagePreviewBudget(config) {
			return "", "", fmt.Errorf("%w：图片格式或尺寸无效", errUnsupportedFileUpload)
		}
		return "image/" + format, "", nil
	case ".heic", ".heif":
		// ImageIO 在移动端实际解码，宿主校验 HEIF 容器，避免把 MP4 当作图片接收。
		var header [12]byte
		if _, err := io.ReadFull(file, header[:]); err == nil && string(header[4:8]) == "ftyp" {
			switch string(header[8:]) {
			case "heic", "heix", "hevc", "hevx", "mif1", "msf1":
				return "image/" + ext[1:], "", nil
			}
		}
		return "", "", errUnsupportedFileUpload
	}

	if err := validateUploadText(file); err != nil {
		return "", "", err
	}
	switch ext {
	case ".json":
		return "application/json", "", nil
	case ".csv":
		return "text/csv", "", nil
	case ".tsv":
		return "text/tab-separated-values", "", nil
	case ".html", ".htm":
		return "text/html", "", nil
	case ".css":
		return "text/css", "", nil
	case ".xml":
		return "application/xml", "", nil
	default:
		return "text/plain; charset=utf-8", "", nil
	}
}

// 逐字检查整个文件，ReadRune 能跨缓冲区解码，也能区分合法的 U+FFFD 和无效字节。
func validateUploadText(file io.Reader) error {
	reader := bufio.NewReader(file)
	for {
		r, size, err := reader.ReadRune()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		if r == 0 || (r == utf8.RuneError && size == 1) {
			return fmt.Errorf("%w：文本包含二进制内容或不是 UTF-8", errUnsupportedFileUpload)
		}
	}
}
