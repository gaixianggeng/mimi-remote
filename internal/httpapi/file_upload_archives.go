package httpapi

import (
	"archive/zip"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"
)

const (
	maxUploadArchiveEntries = 4096
	maxUploadXMLBytes       = 16 << 20
	maxUploadSharedStrings  = 100_000
)

// 仅读取指定的 XML 部件，不落地解压、不解析外部关系。普通 ZIP 只展示目录，
// 避免把包内用户没有单独选取的配置、密钥等正文一并送入会话。
func uploadedArchivePreview(path, ext string) (string, error) {
	archive, err := zip.OpenReader(path)
	if err != nil {
		return "", err
	}
	defer archive.Close()
	if len(archive.File) > maxUploadArchiveEntries {
		return "", errUnsupportedFileUpload
	}

	var preview uploadPreview
	if ext == ".zip" {
		for _, f := range archive.File {
			if !f.FileInfo().Mode().IsRegular() {
				continue
			}
			preview.append(fmt.Sprintf("%q (%d bytes)\n", f.Name, f.UncompressedSize64))
			if preview.full {
				break
			}
		}
		return preview.text(), nil
	}

	parts := make(map[string]*zip.File)
	for _, f := range archive.File {
		if _, exists := parts[f.Name]; exists {
			return "", errUnsupportedFileUpload
		}
		parts[f.Name] = f
	}
	doc := uploadDocument{remaining: maxUploadXMLBytes}
	switch ext {
	case ".docx":
		err = doc.readXML(parts["word/document.xml"], "document", &preview)
	case ".odt", ".ods", ".odp":
		mime, mimeErr := readUploadMIME(parts["mimetype"])
		if mimeErr != nil || mime != uploadArchiveTypes[ext] {
			return "", errUnsupportedFileUpload
		}
		err = doc.readXML(parts["content.xml"], "document-content", &preview)
	case ".xlsx", ".pptx":
		prefix, root, label := "ppt/slides/slide", "sld", "Slide"
		if ext == ".xlsx" {
			prefix, root, label = "xl/worksheets/sheet", "worksheet", "Sheet"
			if shared := parts["xl/sharedStrings.xml"]; shared != nil {
				if err := doc.readXML(shared, "sst", &preview); err != nil {
					return "", err
				}
			}
		}
		for _, number := range uploadPartNumbers(parts, prefix) {
			part := parts[prefix+strconv.Itoa(number)+".xml"]
			var page uploadPreview
			if err := doc.readXML(part, root, &page); err != nil {
				return "", err
			}
			if content := page.text(); content != "" {
				preview.append(fmt.Sprintf("[%s %d]\n%s\n", label, number, content))
			}
			if preview.full {
				break
			}
		}
	}
	return preview.text(), err
}

func readUploadMIME(f *zip.File) (string, error) {
	if f == nil || f.UncompressedSize64 > 128 {
		return "", errUnsupportedFileUpload
	}
	r, err := f.Open()
	if err != nil {
		return "", err
	}
	defer r.Close()
	data, err := io.ReadAll(io.LimitReader(r, 129))
	return string(data), err
}

func uploadPartNumbers(parts map[string]*zip.File, prefix string) []int {
	var result []int
	for name := range parts {
		suffix, ok := strings.CutPrefix(name, prefix)
		if !ok {
			continue
		}
		number, err := strconv.Atoi(strings.TrimSuffix(suffix, ".xml"))
		if err == nil && number > 0 && suffix == strconv.Itoa(number)+".xml" {
			result = append(result, number)
		}
	}
	slices.Sort(result)
	return result
}

type uploadPreview struct {
	body strings.Builder
	full bool
}

func (p *uploadPreview) append(s string) {
	remaining := fileUploadPreviewBytes - p.body.Len()
	if len(s) > remaining {
		for remaining > 0 && !utf8.RuneStart(s[remaining]) {
			remaining--
		}
		s = s[:remaining]
		p.full = true
	}
	p.body.WriteString(s)
	p.full = p.full || p.body.Len() == fileUploadPreviewBytes
}

func (p *uploadPreview) text() string {
	return strings.TrimSpace(p.body.String())
}

type uploadDocument struct {
	remaining int64
	shared    []string
}

func (doc *uploadDocument) readXML(f *zip.File, root string, out *uploadPreview) error {
	if f == nil || f.Flags&1 != 0 || f.UncompressedSize64 > uint64(doc.remaining) {
		return errUnsupportedFileUpload
	}
	r, err := f.Open()
	if err != nil {
		return err
	}
	defer r.Close()
	reader := &io.LimitedReader{R: r, N: doc.remaining + 1}
	decoder := xml.NewDecoder(reader)
	var depth, paragraphDepth int
	var seenRoot, sharedCell bool
	var value strings.Builder
	for {
		token, err := decoder.Token()
		if errors.Is(err, io.EOF) && seenRoot && depth == 0 && reader.N > 0 {
			doc.remaining = reader.N - 1
			return nil
		}
		if err != nil || reader.N == 0 {
			return errUnsupportedFileUpload
		}
		switch t := token.(type) {
		case xml.StartElement:
			if depth == 0 {
				if seenRoot || t.Name.Local != root {
					return errUnsupportedFileUpload
				}
				seenRoot = true
			}
			depth++
			if depth > 128 {
				return errUnsupportedFileUpload
			}
			// 满额后继续检查本部件的 XML 结构和 CRC，但不再创建额外文本。
			if out.full {
				continue
			}
			switch t.Name.Local {
			case "p", "h":
				if root == "document-content" {
					paragraphDepth = depth
				}
			case "tab":
				out.append("\t")
			case "br", "line-break":
				out.append("\n")
			case "c":
				sharedCell = false
				for _, attr := range t.Attr {
					switch attr.Name.Local {
					case "t":
						sharedCell = attr.Value == "s"
					case "r":
						out.append(attr.Value + "=")
					}
				}
			case "t", "v":
				var text string
				if err := decoder.DecodeElement(&text, &t); err != nil {
					return err
				}
				depth--
				if root == "sst" {
					value.WriteString(text)
				} else if sharedCell && t.Name.Local == "v" {
					index, err := strconv.Atoi(strings.TrimSpace(text))
					if err != nil || index < 0 || index >= len(doc.shared) {
						return errUnsupportedFileUpload
					}
					out.append(doc.shared[index])
				} else {
					out.append(text)
				}
			}
		case xml.CharData:
			if paragraphDepth > 0 && !out.full {
				out.append(string(t))
			}
		case xml.EndElement:
			depth--
			if out.full {
				continue
			}
			switch t.Name.Local {
			case "si":
				if len(doc.shared) >= maxUploadSharedStrings {
					return errUnsupportedFileUpload
				}
				doc.shared = append(doc.shared, value.String())
				value.Reset()
			case "p", "h", "row":
				out.append("\n")
			case "c", "tc":
				out.append("\t")
			}
			if paragraphDepth > depth {
				paragraphDepth = 0
			}
		}
	}
}
