package httpapi

import (
	"archive/zip"
	"encoding/xml"
	"fmt"
	"path"
	"strings"
)

func uploadXMLAttr(element xml.StartElement, name string) string {
	for _, attr := range element.Attr {
		if attr.Name.Space == "" && attr.Name.Local == name {
			return attr.Value
		}
	}
	return ""
}

type officePageFormat struct {
	dir, root, list, item  string
	relationship, pageRoot string
}

type officePageRef struct {
	id   string
	name string
}

// 幻灯片的数字 id 和 r:id 是两个属性。真正的页面顺序在 sldIdLst 或 sheets 中，
// ZIP 里的部件编号可以保持创建时的顺序，还可能有不再引用的部件。
func (doc *uploadDocument) officePageOrder(file *zip.File, format officePageFormat) ([]officePageRef, error) {
	var pages []officePageRef
	var inList bool
	err := doc.walkXML(file, format.root, func(token xml.Token, depth int) error {
		el, ok := token.(xml.StartElement)
		if !ok {
			return nil
		}
		if depth == 2 {
			inList = el.Name.Local == format.list
		}
		if !inList || depth != 3 || el.Name.Local != format.item {
			return nil
		}
		var id string
		for _, attr := range el.Attr {
			if attr.Name.Local == "id" && strings.HasSuffix(attr.Name.Space, "/relationships") {
				id = attr.Value
			}
		}
		if id == "" || len(pages) >= maxUploadArchiveEntries {
			return errUnsupportedFileUpload
		}
		pages = append(pages, officePageRef{id: id, name: uploadXMLAttr(el, "name")})
		return nil
	})
	return pages, err
}

// 只查本次上传 ZIP 内的部件，接受相对文档和相对包根目录两种 Target。
func (doc *uploadDocument) officePageLinks(file *zip.File, dir, kind string) (map[string]string, error) {
	targets := make(map[string]string)
	err := doc.walkXML(file, "Relationships", func(token xml.Token, depth int) error {
		el, ok := token.(xml.StartElement)
		if !ok || depth != 2 || el.Name.Local != "Relationship" {
			return nil
		}
		if !strings.HasSuffix(uploadXMLAttr(el, "Type"), "/"+kind) {
			return nil
		}
		id, target := uploadXMLAttr(el, "Id"), uploadXMLAttr(el, "Target")
		mode := uploadXMLAttr(el, "TargetMode")
		if id == "" || targets[id] != "" || len(targets) >= maxUploadArchiveEntries ||
			(mode != "" && mode != "Internal") || strings.ContainsAny(target, `:\`) {
			return errUnsupportedFileUpload
		}
		if !strings.HasPrefix(target, "/") {
			target = dir + "/" + target
		}
		target = path.Clean(strings.TrimPrefix(target, "/"))
		if !strings.HasPrefix(target, dir+"/"+kind+"s/") || path.Ext(target) != ".xml" {
			return errUnsupportedFileUpload
		}
		targets[id] = target
		return nil
	})
	return targets, err
}

func (doc *uploadDocument) readOfficePages(parts map[string]*zip.File, ext string, preview *uploadPreview) error {
	format := officePageFormat{
		dir: "ppt", root: "presentation", list: "sldIdLst", item: "sldId",
		relationship: "slide", pageRoot: "sld",
	}
	if ext == ".xlsx" {
		format = officePageFormat{
			dir: "xl", root: "workbook", list: "sheets", item: "sheet",
			relationship: "worksheet", pageRoot: "worksheet",
		}
		if shared := parts["xl/sharedStrings.xml"]; shared != nil {
			if err := doc.readXML(shared, "sst", preview); err != nil {
				return err
			}
		}
	}
	order, err := doc.officePageOrder(parts[format.dir+"/"+format.root+".xml"], format)
	if err != nil {
		return err
	}
	relations := parts[format.dir+"/_rels/"+format.root+".xml.rels"]
	links, err := doc.officePageLinks(relations, format.dir, format.relationship)
	if err != nil {
		return err
	}
	for i, ref := range order {
		target, ok := links[ref.id]
		if !ok {
			return errUnsupportedFileUpload
		}
		var page uploadPreview
		if err := doc.readXML(parts[target], format.pageRoot, &page); err != nil {
			return err
		}
		if content := page.text(); content != "" {
			label := fmt.Sprintf("Slide %d", i+1)
			if ext == ".xlsx" {
				label = fmt.Sprintf("Sheet %d · %s", i+1, ref.name)
			}
			preview.append("[" + label + "]\n" + content + "\n")
		}
		if preview.full {
			break
		}
	}
	return nil
}
