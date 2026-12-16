package httpapi

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"image"
	"image/color"
	"image/gif"
	"image/jpeg"
	"image/png"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func requestFileImage(t *testing.T, handler http.Handler, path, variant, version string) *httptest.ResponseRecorder {
	t.Helper()
	target := "/api/files/read"
	if variant != "" {
		target += "?variant=" + variant
	}
	request := authedRequest(t, http.MethodPost, target, map[string]string{"path": path})
	if version != "" {
		request.Header.Set(fileContentVersionHeader, version)
	}
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, request)
	return rec
}

func TestFileImagePreviewTransferAndContentVersion(t *testing.T) {
	server := newTestServer(t)
	path := filepath.Join(configuredProjectPath(t, server.handler), "test.png")
	original := testHistoryNoisyPNG(t, 1920, 1080)
	if err := os.WriteFile(path, original, 0o600); err != nil {
		t.Fatal(err)
	}
	digest := sha256.Sum256(original)
	version := hex.EncodeToString(digest[:])

	legacy := requestFileImage(t, server.handler, path, "", "")
	legacyBody := decodeJSON(t, legacy)
	if legacy.Code != http.StatusOK || legacyBody["contentVersion"] != nil || legacyBody["unchanged"] != nil ||
		legacyBody["original_byte_count"] != nil || legacyBody["content_base64"] != base64.StdEncoding.EncodeToString(original) {
		t.Fatal("legacy read must return the original payload and legacy fields")
	}
	full := requestFileImage(t, server.handler, path, "original", "")
	fullBytes := full.Body.Len()
	fullBody := decodeJSON(t, full)
	if full.Code != http.StatusOK || fullBody["contentVersion"] != version ||
		fullBody["content_base64"] != legacyBody["content_base64"] {
		t.Fatal("explicit original must carry the source version and exact original bytes")
	}
	preview := requestFileImage(t, server.handler, path, "preview", "")
	var previewBody fileReadResponse
	if err := json.Unmarshal(preview.Body.Bytes(), &previewBody); err != nil {
		t.Fatal(err)
	}
	if preview.Code != http.StatusOK || previewBody.ContentVersion != version || previewBody.OriginalByteCount != int64(len(original)) ||
		previewBody.ContentType != "image/jpeg" || previewBody.Name != "test.jpg" || previewBody.Size >= int64(len(original)) {
		t.Fatalf("unexpected preview: status=%d size=%d original=%d name=%s", preview.Code, previewBody.Size, len(original), previewBody.Name)
	}
	decoded := decodeFileReadImage(t, previewBody)
	if max(decoded.Bounds().Dx(), decoded.Bounds().Dy()) != appServerHistoryMediaDerivedMaxDimension {
		t.Fatalf("unexpected preview bounds: %v", decoded.Bounds())
	}
	for _, variant := range []string{"preview", "original", ""} {
		hit := requestFileImage(t, server.handler, path, variant, version)
		hitBytes := hit.Body.Len()
		body := decodeJSON(t, hit)
		if hit.Code != http.StatusOK || body["contentVersion"] != version || body["unchanged"] != true || body["content_base64"] != nil {
			t.Fatalf("unexpected conditional result for %q: %v", variant, body)
		}
		if variant == "preview" {
			t.Logf("same fixture, HTTP JSON body bytes: original=%d preview=%d revalidated=%d", fullBytes, preview.Body.Len(), hitBytes)
		}
	}
}

func TestFileImagePreviewRevalidatesAuthorizationAndContents(t *testing.T) {
	server := newTestServer(t)
	path := filepath.Join(configuredProjectPath(t, server.handler), "same.png")
	first := testHistoryNoisyPNG(t, 30, 20)
	second := append(bytes.Clone(first), 1)
	first = append(first, 0) // 两份文件的长度和修改时间相同。
	modTime := time.Unix(1_700_000_000, 0)
	write := func(path string, data []byte) {
		t.Helper()
		if err := os.WriteFile(path, data, 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.Chtimes(path, modTime, modTime); err != nil {
			t.Fatal(err)
		}
	}
	write(path, first)
	rec := requestFileImage(t, server.handler, path, "original", "")
	version := decodeJSON(t, rec)["contentVersion"].(string)
	write(path, second)
	replaced := requestFileImage(t, server.handler, path, "original", version)
	body := decodeJSON(t, replaced)
	if replaced.Code != http.StatusOK || body["contentVersion"] == version || body["unchanged"] != nil ||
		body["content_base64"] != base64.StdEncoding.EncodeToString(second) {
		t.Fatal("same-size replacement must produce a new version and body")
	}
	outside := filepath.Join(t.TempDir(), "outside.png")
	write(outside, first)
	denied := requestFileImage(t, server.handler, outside, "preview", version)
	if denied.Code != http.StatusForbidden || bytes.Contains(denied.Body.Bytes(), []byte(version)) {
		t.Fatal("a matching digest cannot authorize an out-of-scope path")
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	missing := requestFileImage(t, server.handler, path, "original", body["contentVersion"].(string))
	if missing.Code != http.StatusForbidden || decodeJSON(t, missing)["code"] != fileReadCodeNotFound {
		t.Fatal("a missing file must not reuse the stored version")
	}
}

func TestFileImagePreviewPreservesOrientedJPEGAndAnimation(t *testing.T) {
	var encoded bytes.Buffer
	if err := jpeg.Encode(&encoded, image.NewGray(image.Rect(0, 0, 1900, 12)), nil); err != nil {
		t.Fatal(err)
	}
	// A valid APP1 EXIF segment with orientation 6.
	segment, err := hex.DecodeString("ffe1002245786966000049492a0008000000010012010300010000000600000000000000")
	if err != nil {
		t.Fatal(err)
	}
	rotated := append([]byte{0xff, 0xd8}, segment...)
	rotated = append(rotated, encoded.Bytes()[2:]...)
	encoded.Reset()
	palette := color.Palette{color.Black, color.White}
	frame := image.NewPaletted(image.Rect(0, 0, 1800, 2), palette)
	if err := gif.EncodeAll(&encoded, &gif.GIF{Image: []*image.Paletted{frame, frame}, Delay: []int{4, 4}}); err != nil {
		t.Fatal(err)
	}

	server := newTestServer(t)
	project := configuredProjectPath(t, server.handler)
	for name, data := range map[string][]byte{"portrait.jpg": rotated, "animated.gif": encoded.Bytes()} {
		path := filepath.Join(project, name)
		if err := os.WriteFile(path, data, 0o600); err != nil {
			t.Fatal(err)
		}
		rec := requestFileImage(t, server.handler, path, "preview", "")
		if rec.Code != http.StatusOK || decodeJSON(t, rec)["content_base64"] != base64.StdEncoding.EncodeToString(data) {
			t.Fatalf("expected an unchanged representation for %s", name)
		}
	}
}

func TestFileImagePreviewBudgetsBeforeFullDecode(t *testing.T) {
	for _, config := range []image.Config{{Width: 8000, Height: 8000}, {Width: 32769, Height: 1}} {
		if withinImagePreviewBudget(config) {
			t.Fatalf("over-budget dimensions accepted: %v", config)
		}
	}
	server := newTestServer(t)
	project := configuredProjectPath(t, server.handler)
	path := filepath.Join(project, "panorama.png")
	var encoded bytes.Buffer
	if err := png.Encode(&encoded, image.NewGray(image.Rect(0, 0, 32769, 1))); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, encoded.Bytes(), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := requestFileImage(t, server.handler, path, "preview", ""); got.Code != http.StatusOK ||
		decodeJSON(t, got)["content_base64"] != base64.StdEncoding.EncodeToString(encoded.Bytes()) {
		t.Fatalf("expected original bytes without server-side panorama decoding, got %d", got.Code)
	}
	if got := requestFileImage(t, server.handler, path, "original", ""); got.Code != http.StatusOK {
		t.Fatalf("original representation returned %d", got.Code)
	}
	textPath := filepath.Join(project, "note.txt")
	if err := os.WriteFile(textPath, []byte("note"), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := requestFileImage(t, server.handler, textPath, "preview", ""); got.Code != http.StatusUnsupportedMediaType {
		t.Fatalf("non-image preview returned %d", got.Code)
	}
}
