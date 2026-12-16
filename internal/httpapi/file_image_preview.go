package httpapi

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"image"
	"net/http"
	"path/filepath"
	"strings"
)

// 缩放期间会同时持有压缩数据、原尺寸像素与输出。将 CPU 和内存较重的本地文件派生串行化。
var localFileImagePreviewSlot = make(chan struct{}, 1)

const fileContentVersionHeader = "X-Mimi-If-Content-Version"

// 只接受调用方已经完成鉴权、路径、普通文件、大小与 MIME 复核的字节。
// 同一路径内容可被替换，版本必须来自本次实际读取的数据。
func writeFileReadResult(w http.ResponseWriter, req *http.Request, path, contentType string, source []byte) {
	variant := req.URL.Query().Get("variant")
	knownVersion := req.Header.Get(fileContentVersionHeader)
	response := fileReadResponse{Path: path, Name: filepath.Base(path), ContentType: contentType}
	switch variant {
	case "preview":
		if !strings.HasPrefix(contentType, "image/") {
			writeError(w, http.StatusUnsupportedMediaType, "预览变体仅适用于图片")
			return
		}
	case "", "original":
	default:
		writeError(w, http.StatusBadRequest, "未知的文件预览类型")
		return
	}
	if variant != "" || knownVersion != "" {
		digest := sha256.Sum256(source)
		response.ContentVersion = hex.EncodeToString(digest[:])
		if knownVersion == response.ContentVersion {
			writeJSON(w, http.StatusOK, struct {
				ContentVersion string `json:"contentVersion"`
				Unchanged      bool   `json:"unchanged"`
			}{ContentVersion: response.ContentVersion, Unchanged: true})
			return
		}
	}

	data := source
	if variant == "preview" {
		derived, err := deriveLocalFileImage(req.Context(), contentType, source)
		if err != nil {
			return
		}
		if len(derived.data) > 0 {
			data = derived.data
			response.OriginalByteCount = int64(len(source))
			response.ContentType = derived.contentType
			if derived.contentType != contentType {
				ext := ".jpg"
				if derived.contentType == "image/png" {
					ext = ".png"
				}
				response.Name = strings.TrimSuffix(response.Name, filepath.Ext(response.Name)) + ext
			}
		}
	}
	response.Size = int64(len(data))
	response.ContentBase64 = base64.StdEncoding.EncodeToString(data)
	writeJSON(w, http.StatusOK, response)
}

func withinImagePreviewBudget(config image.Config) bool {
	// 极端长宽比还会放大缩放器的单边工作区。
	const maxSide = 32_768
	return config.Width > 0 && config.Height > 0 && config.Width <= maxSide && config.Height <= maxSide &&
		int64(config.Width) <= gatewayLocalImageMaxPixels/int64(config.Height)
}

func deriveLocalFileImage(ctx context.Context, contentType string, source []byte) (appServerHistoryMediaVariant, error) {
	config, format, err := image.DecodeConfig(bytes.NewReader(source))
	if err != nil {
		// 例如 HEIC 可由 iOS 原生解码，沿用原文件。
		return appServerHistoryMediaVariant{}, nil
	}
	if !withinImagePreviewBudget(config) {
		// 保留已受文件大小限制的原始表示，交给客户端按屏幕尺寸下采样。
		return appServerHistoryMediaVariant{}, nil
	}
	// 只转码能保留显示语义的静态图片；其余格式仍可由原生解码器打开。
	var pngMetadata *filePNGPreviewMetadata
	switch format {
	case "png":
		pngMetadata = readFilePNGPreviewMetadata(source)
		if pngMetadata == nil || (pngMetadata.keepPNG && max(config.Width, config.Height) <= appServerHistoryMediaDerivedMaxDimension) {
			return appServerHistoryMediaVariant{}, nil
		}
	case "jpeg":
		if max(config.Width, config.Height) <= appServerHistoryMediaDerivedMaxDimension ||
			bytes.Contains(source, []byte{0xff, 0xe1}) || bytes.Contains(source, []byte{0xff, 0xe2}) {
			return appServerHistoryMediaVariant{}, nil
		}
	default:
		return appServerHistoryMediaVariant{}, nil
	}
	select {
	case localFileImagePreviewSlot <- struct{}{}:
		defer func() { <-localFileImagePreviewSlot }()
	case <-ctx.Done():
		return appServerHistoryMediaVariant{}, ctx.Err()
	}
	if err := ctx.Err(); err != nil {
		return appServerHistoryMediaVariant{}, err
	}
	derived, changed := deriveImagePreview(contentType, source, pngMetadata)
	if !changed || len(derived.data) >= len(source) {
		return appServerHistoryMediaVariant{}, nil
	}
	return derived, nil
}
