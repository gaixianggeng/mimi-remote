package httpapi

import (
	"archive/zip"
	"bytes"
	"encoding/json"
	"errors"
	"image"
	"image/png"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"unicode/utf8"
)

func TestFileUploadTextIsContentBasedAndChecksPastBlockBoundaries(t *testing.T) {
	content := strings.Repeat("a", (32<<10)-1) + "部署成功\uFFFD"
	store := newFileUploadStore(t.TempDir())
	for _, name := range []string{"build.LOG", "data.jsonl", "site.vue", ".gitignore", "Dockerfile", "custom.anything"} {
		file, _, err := store.put(name, name, strings.NewReader(content))
		if err != nil || file.ContentType != "text/plain; charset=utf-8" || file.PreviewText != "" {
			t.Fatalf("%s: unexpected text result: %s, %v", name, file.ContentType, err)
		}
	}
	for _, ending := range []string{"\x00", "\xff", "\xe4\xb8"} {
		if err := validateUploadText(strings.NewReader(content + ending)); !errors.Is(err, errUnsupportedFileUpload) {
			t.Fatalf("invalid tail %q: %v", ending, err)
		}
	}
}

func TestFileUploadImageAndPDFTypes(t *testing.T) {
	store := newFileUploadStore(t.TempDir())
	var data bytes.Buffer
	if err := png.Encode(&data, image.NewRGBA(image.Rect(0, 0, 2, 2))); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name, mime string
		data       []byte
	}{
		{"photo.PNG", "image/png", data.Bytes()},
		{"mismatch.jpeg", "", data.Bytes()},
		{"invalid.png", "", []byte("plain text")},
		{"invalid.heic", "", []byte("\x00\x00\x00\x18ftypmp42")},
		{"report.PDF", "application/pdf", []byte("%PDF-1.7\n")},
	} {
		file, _, err := store.put(tc.name, tc.name, bytes.NewReader(tc.data))
		if tc.mime == "" {
			if !errors.Is(err, errUnsupportedFileUpload) {
				t.Errorf("should reject %s: %v", tc.name, err)
			}
		} else if err != nil || file.ContentType != tc.mime {
			t.Errorf("%s: got %q, %v", tc.name, file.ContentType, err)
		}
	}
}

func uploadTestArchive(t *testing.T, parts map[string]string) []byte {
	t.Helper()
	var data bytes.Buffer
	writer := zip.NewWriter(&data)
	for name, content := range parts {
		f, err := writer.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := f.Write([]byte(content)); err != nil {
			t.Fatal(err)
		}
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}
	return data.Bytes()
}

func TestFileUploadOfficeResponseMatchesSharedPreviewAndRetry(t *testing.T) {
	cache := t.TempDir()
	t.Setenv("AGENTD_FILE_UPLOAD_CACHE_DIR", cache)
	server := newTestServer(t)
	var expected fileUploadResponse
	if err := json.Unmarshal(readProtocolFixture(t, "file-upload-preview.json"), &expected); err != nil {
		t.Fatal(err)
	}
	data := uploadTestArchive(t, map[string]string{
		"word/document.xml": `<w:document xmlns:w="urn:word"><w:body><w:p><w:r><w:t>第一段</w:t></w:r></w:p><w:p><w:r><w:t>第二段</w:t></w:r></w:p></w:body></w:document>`,
		"word/comments.xml": "<ignored/>",
	})
	var first fileUploadResponse
	for _, status := range []int{http.StatusCreated, http.StatusOK} {
		rec := httptest.NewRecorder()
		server.handler.ServeHTTP(rec, rawFileUploadRequest(t, expected.Name, "office-preview", data))
		var got fileUploadResponse
		if rec.Code != status || json.Unmarshal(rec.Body.Bytes(), &got) != nil {
			t.Fatalf("invalid response, status = %d", rec.Code)
		}
		if got.PreviewText != expected.PreviewText || got.ContentType != expected.ContentType || got.PreviewText == "" {
			t.Fatalf("got %q, %q", got.ContentType, got.PreviewText)
		}
		if status == http.StatusCreated {
			first = got
		} else if got != first {
			t.Fatal("retry did not restore the same preview")
		}
	}
	// 同一组 ZIP 字节改后缀会切换预览类型，不能把目录清单和先前的文档元数据混在一起。
	conflict := httptest.NewRecorder()
	server.handler.ServeHTTP(conflict, rawFileUploadRequest(t, "notes.zip", "office-preview", data))
	if conflict.Code != http.StatusConflict {
		t.Fatalf("type-changing retry returned %d", conflict.Code)
	}
	metadata, err := os.ReadFile(filepath.Join(cache, first.ID, fileUploadMetadataFilename))
	if err != nil || bytes.Contains(metadata, []byte("preview_text")) {
		t.Fatalf("preview should not be duplicated in cache metadata: %v", err)
	}
	download := httptest.NewRecorder()
	server.handler.ServeHTTP(download, authedRequest(t, http.MethodGet, first.DownloadPath, nil))
	if !bytes.Equal(download.Body.Bytes(), data) || download.Header().Get("Content-Type") != expected.ContentType {
		t.Fatal("download did not preserve original document")
	}
}

const uploadTestWorkbook = `<workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
	<sheets><sheet name="本月 &amp; 汇总" sheetId="2" r:id="new"/><sheet name="上月" sheetId="1" r:id="old"/></sheets>
</workbook>`

const uploadTestSheetLinks = `<Relationships>
	<Relationship Id="old" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
	<Relationship Id="new" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="/xl/worksheets/sheet2.xml"/>
</Relationships>`

const uploadTestPresentation = `<p:presentation xmlns:p="urn:presentation" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
	<p:sldIdLst><p:sldId id="257" r:id="second"/><p:sldId id="256" r:id="first"/></p:sldIdLst>
</p:presentation>`

const uploadTestSlideLinks = `<Relationships>
	<Relationship Id="first" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide" Target="slides/slide2.xml"/>
	<Relationship Id="second" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide" Target="slides/slide10.xml"/>
</Relationships>`

func TestFileUploadArchivePreviews(t *testing.T) {
	store := newFileUploadStore(t.TempDir())
	for _, tc := range []struct {
		ext   string
		parts map[string]string
		want  string
	}{
		{".xlsx", map[string]string{
			"xl/workbook.xml":            uploadTestWorkbook,
			"xl/_rels/workbook.xml.rels": uploadTestSheetLinks,
			"xl/worksheets/sheet2.xml":   `<worksheet><row><c r="A1"><v>78</v></c></row></worksheet>`,
			"xl/sharedStrings.xml":       `<sst><si><r><t>销售</t></r><r><t>额</t></r></si></sst>`,
			"xl/worksheets/sheet1.xml":   `<worksheet><sheetData><row><c r="A1" t="s"><v>0</v></c><c r="B1"><v>42</v></c><c r="C1" t="inlineStr"><is><t>元</t></is></c></row></sheetData></worksheet>`,
		}, "[Sheet 1 · 本月 & 汇总]\nA1=78\n[Sheet 2 · 上月]\nA1=销售额\tB1=42\tC1=元"},
		{".pptx", map[string]string{
			"ppt/presentation.xml":            uploadTestPresentation,
			"ppt/_rels/presentation.xml.rels": uploadTestSlideLinks,
			"ppt/slides/slide1.xml":           `<sld><p><t>未引用</t></p></sld>`,
			"ppt/slides/slide10.xml":          `<sld><p><t>十</t></p></sld>`,
			"ppt/slides/slide2.xml":           `<sld><p><t>二</t></p></sld>`,
		}, "[Slide 1]\n十\n[Slide 2]\n二"},
		{".odt", map[string]string{
			"mimetype":    uploadArchiveTypes[".odt"],
			"content.xml": `<office:document-content><text:p>第一<text:span>段</text:span></text:p><text:p>第二段</text:p></office:document-content>`,
		}, "第一段\n第二段"},
		{".zip", map[string]string{"src/main.go": "not exposed"}, `"src/main.go" (11 bytes)`},
	} {
		t.Run(tc.ext, func(t *testing.T) {
			file, _, err := store.put("sample"+tc.ext, tc.ext, bytes.NewReader(uploadTestArchive(t, tc.parts)))
			if err != nil || file.ContentType != uploadArchiveTypes[tc.ext] || file.PreviewText != tc.want {
				t.Fatalf("preview = %q, %v", file.PreviewText, err)
			}
		})
	}
}

func TestFileUploadDocumentLimitsAndCorruption(t *testing.T) {
	store := newFileUploadStore(t.TempDir())
	document := func(text string) []byte {
		return uploadTestArchive(t, map[string]string{"word/document.xml": "<document><p><t>" + text + "</t></p></document>"})
	}
	file, _, err := store.put("long.docx", "long", bytes.NewReader(document(strings.Repeat("字", fileUploadPreviewBytes))))
	if err != nil || len(file.PreviewText) != fileUploadPreviewBytes/3*3 || !utf8.ValidString(file.PreviewText) {
		t.Fatalf("invalid truncated preview, bytes=%d, err=%v", len(file.PreviewText), err)
	}
	for _, tc := range []struct {
		name string
		data []byte
	}{
		{"bad.zip", []byte("not a zip")},
		{"empty.docx", document("")},
		{"other.docx", uploadTestArchive(t, map[string]string{"readme.md": "hello"})},
		{"bad.docx", uploadTestArchive(t, map[string]string{"word/document.xml": "<document><p><t>bad</t>"})},
		{"bad.xlsx", uploadTestArchive(t, map[string]string{
			"xl/workbook.xml":            uploadTestWorkbook,
			"xl/_rels/workbook.xml.rels": uploadTestSheetLinks,
			"xl/worksheets/sheet2.xml":   `<worksheet><c t="s"><v>9</v></c></worksheet>`})},
		{"wrong.ods", uploadTestArchive(t, map[string]string{"mimetype": uploadArchiveTypes[".odt"], "content.xml": "<document-content/>"})},
		{"oversize.docx", document(strings.Repeat("x", maxUploadXMLBytes))},
	} {
		if _, _, err := store.put(tc.name, tc.name, bytes.NewReader(tc.data)); !errors.Is(err, errUnsupportedFileUpload) {
			t.Errorf("expected to reject %s, got %v", tc.name, err)
		}
	}
}

func TestFileUploadPresentationOrderPrecedesTruncation(t *testing.T) {
	parts := map[string]string{
		"ppt/presentation.xml":            uploadTestPresentation,
		"ppt/_rels/presentation.xml.rels": uploadTestSlideLinks,
		"ppt/slides/slide2.xml":           "<sld><t>" + strings.Repeat("x", fileUploadPreviewBytes) + "</t></sld>",
		"ppt/slides/slide10.xml":          "<sld><t>开场</t></sld>",
	}
	store := newFileUploadStore(t.TempDir())
	file, _, err := store.put("slides.pptx", "ordered", bytes.NewReader(uploadTestArchive(t, parts)))
	if err != nil || !strings.HasPrefix(file.PreviewText, "[Slide 1]\n开场\n[Slide 2]\n") || len(file.PreviewText) != fileUploadPreviewBytes {
		t.Fatalf("opening slide was not preserved: bytes=%d err=%v", len(file.PreviewText), err)
	}
	for _, tc := range []struct{ name, links string }{
		{"external", strings.Replace(uploadTestSlideLinks, `Id="second"`, `Id="second" TargetMode="External"`, 1)},
		{"missing", strings.Replace(uploadTestSlideLinks, "slide10.xml", "missing.xml", 1)},
		{"duplicate", strings.Replace(uploadTestSlideLinks, `Id="first"`, `Id="second"`, 1)},
	} {
		parts["ppt/_rels/presentation.xml.rels"] = tc.links
		if _, _, err := store.put("bad.pptx", tc.name, bytes.NewReader(uploadTestArchive(t, parts))); !errors.Is(err, errUnsupportedFileUpload) {
			t.Fatalf("%s relationship should fail: %v", tc.name, err)
		}
	}
}
