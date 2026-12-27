package httpapi

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"image"
	"image/gif"
	"image/jpeg"
	"image/png"
	"net/http"
	"strings"
	"sync"
	"time"

	"golang.org/x/image/draw"
	"golang.org/x/image/webp"
)

const appServerHistoryMediaURLPrefix = "agentd-history-media://"

var (
	appServerHistoryMediaTTL                       = 30 * time.Minute
	appServerHistoryMediaMaxEntries                = 128
	appServerHistoryMediaMaxBytes            int64 = 256 << 20
	appServerHistoryMediaMaxItemBytes        int64 = 20 << 20
	appServerHistoryMediaDerivedMaxDimension       = 1600
	appServerHistoryMediaJPEGQuality               = 80
)

// image.data、工具 result 之类的裸 base64 只有大到影响 gateway cap / 隧道带宽时才值得改写；
// 小图继续内联，避免为几 KB 的内容多一次往返。
var appServerHistoryMediaMinRawBase64Chars = 16 << 10

type appServerHistoryMediaStore struct {
	mu              sync.Mutex
	entries         map[string]appServerHistoryMediaEntry
	idByHash        map[[32]byte]string
	hashDupIDs      map[[32]byte]map[string]struct{}
	totalBytes      int64
	reservedEntries int
	reservedBytes   int64
	accessSequence  uint64
	ttl             time.Duration
	maxEntries      int
	maxBytes        int64
	maxItemBytes    int64
	nowFunc         func() time.Time
}

type appServerHistoryMediaEntry struct {
	id               string
	contentType      string
	data             []byte
	hash             [32]byte
	derived          map[string]appServerHistoryMediaVariant
	createdAt        time.Time
	lastAccess       time.Time
	accessOrder      uint64
	activeWritePins  int
	gracePinExpiries []time.Time
}

type appServerHistoryMediaVariant struct {
	contentType string
	data        []byte
}

func newAppServerHistoryMediaStore() *appServerHistoryMediaStore {
	return newAppServerHistoryBlobStore(
		appServerHistoryMediaTTL,
		appServerHistoryMediaMaxEntries,
		appServerHistoryMediaMaxBytes,
		appServerHistoryMediaMaxItemBytes,
	)
}

func newAppServerHistoryBlobStore(ttl time.Duration, maxEntries int, maxBytes int64, maxItemBytes int64) *appServerHistoryMediaStore {
	return &appServerHistoryMediaStore{
		entries:      map[string]appServerHistoryMediaEntry{},
		idByHash:     map[[32]byte]string{},
		ttl:          ttl,
		maxEntries:   maxEntries,
		maxBytes:     maxBytes,
		maxItemBytes: maxItemBytes,
	}
}

func (s *appServerHistoryMediaStore) now() time.Time {
	if s != nil && s.nowFunc != nil {
		return s.nowFunc()
	}
	return time.Now()
}

func (e appServerHistoryMediaEntry) isEffectivelyPinned(now time.Time) bool {
	if e.activeWritePins > 0 {
		return true
	}
	for _, exp := range e.gracePinExpiries {
		if exp.After(now) {
			return true
		}
	}
	return false
}

func (e *appServerHistoryMediaEntry) pruneExpiredGracePins(now time.Time) {
	if len(e.gracePinExpiries) == 0 {
		return
	}
	kept := e.gracePinExpiries[:0]
	for _, exp := range e.gracePinExpiries {
		if exp.After(now) {
			kept = append(kept, exp)
		}
	}
	if len(kept) == 0 {
		e.gracePinExpiries = nil
		return
	}
	e.gracePinExpiries = kept
}

func (s *appServerHistoryMediaStore) put(contentType string, data []byte) (string, bool) {
	if s == nil || len(data) == 0 || (s.maxItemBytes > 0 && int64(len(data)) > s.maxItemBytes) {
		return "", false
	}
	now := s.now()
	hash := sha256.Sum256(data)

	s.mu.Lock()
	defer s.mu.Unlock()
	s.pruneLocked(now)
	if s.idByHash == nil {
		s.idByHash = map[[32]byte]string{}
	}
	if existingID := s.idByHash[hash]; existingID != "" {
		if entry, ok := s.entries[existingID]; ok {
			s.touchEntryLocked(&entry, now)
			s.entries[existingID] = entry
			return existingID, true
		}
		delete(s.idByHash, hash)
	}
	pinnedEntries, pinnedBytes := s.pinnedUsageLocked(now)
	if s.maxEntries > 0 && pinnedEntries+s.reservedEntries+1 > s.maxEntries {
		return "", false
	}
	if s.maxBytes > 0 && pinnedBytes+s.reservedBytes+int64(len(data)) > s.maxBytes {
		return "", false
	}
	id, ok := randomHistoryMediaID()
	if !ok {
		return "", false
	}
	entry := appServerHistoryMediaEntry{
		id:          id,
		contentType: contentType,
		data:        append([]byte(nil), data...),
		hash:        hash,
		createdAt:   now,
		lastAccess:  now,
	}
	s.touchEntryLocked(&entry, now)
	s.entries[id] = entry
	s.indexHashLocked(hash, id)
	s.totalBytes += entry.totalBytes()
	s.enforceLimitsLocked(now)
	if _, stillPresent := s.entries[id]; !stillPresent {
		return "", false
	}
	return id, true
}

func (s *appServerHistoryMediaStore) get(id string) (appServerHistoryMediaEntry, bool) {
	if s == nil {
		return appServerHistoryMediaEntry{}, false
	}
	id = strings.TrimSpace(id)
	if id == "" {
		return appServerHistoryMediaEntry{}, false
	}
	now := s.now()
	s.mu.Lock()
	defer s.mu.Unlock()
	s.pruneLocked(now)
	entry, ok := s.entries[id]
	if !ok {
		return appServerHistoryMediaEntry{}, false
	}
	s.touchEntryLocked(&entry, now)
	s.entries[id] = entry
	return entry, true
}

func (s *appServerHistoryMediaStore) getDerived(id string, key string) (appServerHistoryMediaEntry, appServerHistoryMediaVariant, bool) {
	if s == nil {
		return appServerHistoryMediaEntry{}, appServerHistoryMediaVariant{}, false
	}
	id = strings.TrimSpace(id)
	key = strings.TrimSpace(key)
	if id == "" || key == "" {
		return appServerHistoryMediaEntry{}, appServerHistoryMediaVariant{}, false
	}
	now := s.now()
	s.mu.Lock()
	defer s.mu.Unlock()
	s.pruneLocked(now)
	entry, ok := s.entries[id]
	if !ok {
		return appServerHistoryMediaEntry{}, appServerHistoryMediaVariant{}, false
	}
	s.touchEntryLocked(&entry, now)
	s.entries[id] = entry
	variant, ok := entry.derived[key]
	if !ok {
		return entry, appServerHistoryMediaVariant{}, false
	}
	variant.data = append([]byte(nil), variant.data...)
	return entry, variant, true
}

func (s *appServerHistoryMediaStore) storeDerived(id string, key string, variant appServerHistoryMediaVariant) (appServerHistoryMediaEntry, appServerHistoryMediaVariant, bool) {
	if s == nil || strings.TrimSpace(id) == "" || strings.TrimSpace(key) == "" || len(variant.data) == 0 {
		return appServerHistoryMediaEntry{}, appServerHistoryMediaVariant{}, false
	}
	now := s.now()
	s.mu.Lock()
	defer s.mu.Unlock()
	s.pruneLocked(now)
	entry, ok := s.entries[id]
	if !ok {
		return appServerHistoryMediaEntry{}, appServerHistoryMediaVariant{}, false
	}
	if entry.derived == nil {
		entry.derived = map[string]appServerHistoryMediaVariant{}
	}
	if existing, ok := entry.derived[key]; ok {
		s.touchEntryLocked(&entry, now)
		s.entries[id] = entry
		existing.data = append([]byte(nil), existing.data...)
		return entry, existing, true
	}
	// 派生变体必须遵守预留字节与活跃 pin 上限：无法在不淘汰活跃 pin 或不超限的前提下容纳时放弃缓存。
	deltaBytes := int64(len(variant.data))
	if s.maxBytes > 0 {
		_, pinnedBytes := s.pinnedUsageLocked(now)
		requiredPinned := pinnedBytes
		if !entry.isEffectivelyPinned(now) {
			// 本条目若本身未被 pin，加入派生后仍受总上限约束（但绝不能挤掉活跃 pin + 预留）。
			if pinnedBytes+s.reservedBytes+deltaBytes+entry.totalBytes() > s.maxBytes {
				return appServerHistoryMediaEntry{}, appServerHistoryMediaVariant{}, false
			}
		} else if requiredPinned+s.reservedBytes+deltaBytes > s.maxBytes {
			return appServerHistoryMediaEntry{}, appServerHistoryMediaVariant{}, false
		}
	}
	copied := appServerHistoryMediaVariant{
		contentType: variant.contentType,
		data:        append([]byte(nil), variant.data...),
	}
	entry.derived[key] = copied
	s.touchEntryLocked(&entry, now)
	s.entries[id] = entry
	s.totalBytes += deltaBytes
	s.enforceLimitsLocked(now)
	copied.data = append([]byte(nil), copied.data...)
	return entry, copied, true
}

func (s *appServerHistoryMediaStore) totalBytesForTest() int64 {
	if s == nil {
		return 0
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.totalBytes
}

func (s *appServerHistoryMediaStore) pruneLocked(now time.Time) {
	for id, entry := range s.entries {
		before := len(entry.gracePinExpiries)
		entry.pruneExpiredGracePins(now)
		if s.ttl > 0 && now.Sub(entry.createdAt) > s.ttl && !entry.isEffectivelyPinned(now) {
			s.deleteEntryLocked(id, entry)
			continue
		}
		if len(entry.gracePinExpiries) != before {
			s.entries[id] = entry
		}
	}
	if s.totalBytes < 0 {
		s.totalBytes = 0
	}
}

func (s *appServerHistoryMediaStore) pinnedUsageLocked(now time.Time) (int, int64) {
	pinnedEntries := 0
	pinnedBytes := int64(0)
	for _, entry := range s.entries {
		if entry.isEffectivelyPinned(now) {
			pinnedEntries++
			pinnedBytes += entry.totalBytes()
		}
	}
	return pinnedEntries, pinnedBytes
}

func (s *appServerHistoryMediaStore) enforceLimitsLocked(now time.Time) {
	for (s.maxEntries > 0 && len(s.entries)+s.reservedEntries > s.maxEntries) ||
		(s.maxBytes > 0 && s.totalBytes+s.reservedBytes > s.maxBytes) {
		oldestID := ""
		var oldestOrder uint64
		for id, entry := range s.entries {
			entry.pruneExpiredGracePins(now)
			s.entries[id] = entry
			if entry.isEffectivelyPinned(now) {
				continue
			}
			if oldestID == "" || entry.accessOrder < oldestOrder {
				oldestID = id
				oldestOrder = entry.accessOrder
			}
		}
		if oldestID == "" {
			return
		}
		entry := s.entries[oldestID]
		s.deleteEntryLocked(oldestID, entry)
	}
	if s.totalBytes < 0 {
		s.totalBytes = 0
	}
}

func (s *appServerHistoryMediaStore) touchEntryLocked(entry *appServerHistoryMediaEntry, now time.Time) {
	s.accessSequence++
	entry.lastAccess = now
	entry.accessOrder = s.accessSequence
}

func (s *appServerHistoryMediaStore) indexHashLocked(hash [32]byte, id string) {
	if hash == ([32]byte{}) || id == "" {
		return
	}
	if s.idByHash == nil {
		s.idByHash = map[[32]byte]string{}
	}
	if prev, exists := s.idByHash[hash]; exists && prev != "" && prev != id {
		if _, prevAlive := s.entries[prev]; prevAlive {
			if s.hashDupIDs == nil {
				s.hashDupIDs = map[[32]byte]map[string]struct{}{}
			}
			dups := s.hashDupIDs[hash]
			if dups == nil {
				dups = map[string]struct{}{}
				s.hashDupIDs[hash] = dups
			}
			dups[prev] = struct{}{}
			dups[id] = struct{}{}
		}
	} else if dups, hasDups := s.hashDupIDs[hash]; hasDups {
		dups[id] = struct{}{}
	}
	s.idByHash[hash] = id
}

func (s *appServerHistoryMediaStore) deleteEntryLocked(id string, entry appServerHistoryMediaEntry) {
	delete(s.entries, id)
	if entry.hash != ([32]byte{}) {
		if dups, hasDups := s.hashDupIDs[entry.hash]; hasDups {
			delete(dups, id)
			if s.idByHash != nil && s.idByHash[entry.hash] == id {
				delete(s.idByHash, entry.hash)
				for otherID := range dups {
					if _, alive := s.entries[otherID]; alive {
						s.idByHash[entry.hash] = otherID
						break
					}
					delete(dups, otherID)
				}
			}
			if len(dups) <= 1 {
				delete(s.hashDupIDs, entry.hash)
			}
		} else if s.idByHash != nil && s.idByHash[entry.hash] == id {
			delete(s.idByHash, entry.hash)
		}
	}
	s.totalBytes -= entry.totalBytes()
}

func (e appServerHistoryMediaEntry) totalBytes() int64 {
	total := int64(len(e.data))
	for _, variant := range e.derived {
		total += int64(len(variant.data))
	}
	return total
}

func randomHistoryMediaID() (string, bool) {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", false
	}
	return base64.RawURLEncoding.EncodeToString(raw[:]), true
}

func (r *Router) appServerHistoryMediaHandler(w http.ResponseWriter, req *http.Request) {
	if req.Method != http.MethodGet {
		methodNotAllowed(w)
		return
	}
	id := strings.TrimPrefix(req.URL.Path, "/api/app-server/history-media/")
	id = strings.TrimSpace(id)
	if id == "" || strings.Contains(id, "/") {
		writeError(w, http.StatusBadRequest, "history media id 无效")
		return
	}
	if historyMediaOriginalRequested(req) {
		entry, ok := r.historyMedia.get(id)
		if !ok {
			writeError(w, http.StatusNotFound, "history media 已过期或不存在")
			return
		}
		writeJSON(w, http.StatusOK, historyMediaFileReadResponse(entry.id, entry.contentType, entry.data, 0))
		return
	}
	entry, variant, derived := r.historyMediaValueForDefaultRead(id)
	if entry.id == "" {
		writeError(w, http.StatusNotFound, "history media 已过期或不存在")
		return
	}
	if derived {
		writeJSON(w, http.StatusOK, historyMediaFileReadResponse(entry.id, variant.contentType, variant.data, int64(len(entry.data))))
		return
	}
	writeJSON(w, http.StatusOK, historyMediaFileReadResponse(entry.id, entry.contentType, entry.data, 0))
}

func historyMediaOriginalRequested(req *http.Request) bool {
	value := strings.TrimSpace(req.URL.Query().Get("original"))
	return value == "1" || strings.EqualFold(value, "true")
}

func (r *Router) historyMediaValueForDefaultRead(id string) (appServerHistoryMediaEntry, appServerHistoryMediaVariant, bool) {
	const key = "1600"
	// 派生图未命中时 getDerived 仍返回并刷新原图，无需再次加锁和清理缓存。
	entry, variant, ok := r.historyMedia.getDerived(id, key)
	if ok || entry.id == "" {
		return entry, variant, ok
	}
	variant, changed := deriveHistoryMediaVariant(entry)
	if !changed {
		return entry, appServerHistoryMediaVariant{}, false
	}
	storedEntry, storedVariant, ok := r.historyMedia.storeDerived(id, key, variant)
	if !ok {
		return entry, variant, true
	}
	return storedEntry, storedVariant, true
}

func historyMediaFileReadResponse(id string, contentType string, data []byte, originalByteCount int64) fileReadPayload {
	return fileReadPayload{
		Path:              appServerHistoryMediaURLPrefix + id,
		Name:              historyMediaFilename(id, contentType),
		ContentType:       contentType,
		Size:              int64(len(data)),
		Content:           fileReadContent(data),
		OriginalByteCount: originalByteCount,
	}
}

func deriveHistoryMediaVariant(entry appServerHistoryMediaEntry) (appServerHistoryMediaVariant, bool) {
	config, format, err := image.DecodeConfig(bytes.NewReader(entry.data))
	if err != nil || !withinImagePreviewBudget(config) {
		return appServerHistoryMediaVariant{}, false
	}
	if format == "jpeg" && appServerHistoryMediaDerivedMaxDimension > 0 &&
		max(config.Width, config.Height) <= appServerHistoryMediaDerivedMaxDimension {
		contentType, _, _ := strings.Cut(entry.contentType, ";")
		switch strings.ToLower(strings.TrimSpace(contentType)) {
		case "image/jpeg", "image/jpg":
			// JPEG 只有需要降采样时才生成衍生图。小图可直接走原始字节路径。
			return appServerHistoryMediaVariant{}, false
		}
	}
	return deriveImagePreview(entry.contentType, entry.data, nil)
}

// 调用方已从同一份数据检查过图片尺寸与解码预算。
func deriveImagePreview(contentType string, source []byte, pngMetadata *filePNGPreviewMetadata) (appServerHistoryMediaVariant, bool) {
	img, format, ok := decodeHistoryMediaImage(contentType, source)
	if !ok {
		return appServerHistoryMediaVariant{}, false
	}
	bounds := img.Bounds()
	width := bounds.Dx()
	height := bounds.Dy()
	if width <= 0 || height <= 0 {
		return appServerHistoryMediaVariant{}, false
	}

	target := img
	resized := false
	if appServerHistoryMediaDerivedMaxDimension > 0 && max(width, height) > appServerHistoryMediaDerivedMaxDimension {
		targetWidth, targetHeight := scaledHistoryMediaSize(width, height, appServerHistoryMediaDerivedMaxDimension)
		destinationRect := image.Rect(0, 0, targetWidth, targetHeight)
		var dst draw.Image
		if pngMetadata != nil && pngMetadata.depth == 16 {
			dst = image.NewNRGBA64(destinationRect)
		} else {
			dst = image.NewNRGBA(destinationRect)
		}
		// 核心逻辑：降采样只发生在按需取图接口，WebSocket 主链路永远只传短 URL。
		draw.CatmullRom.Scale(dst, dst.Bounds(), img, bounds, draw.Over, nil)
		target = dst
		resized = true
	}

	if (pngMetadata != nil && pngMetadata.keepPNG) || imageHasTransparency(target) {
		if !resized {
			return appServerHistoryMediaVariant{}, false
		}
		data, ok := encodeHistoryMediaPNG(target)
		if ok && pngMetadata != nil {
			data = pngMetadata.withColorChunks(data)
		}
		return appServerHistoryMediaVariant{contentType: "image/png", data: data}, ok
	}

	if resized {
		data, ok := encodeHistoryMediaJPEG(target)
		return appServerHistoryMediaVariant{contentType: "image/jpeg", data: data}, ok
	}

	if historyMediaIsPNG(contentType, format) {
		data, ok := encodeHistoryMediaJPEG(target)
		if ok && len(data) < len(source)*85/100 {
			return appServerHistoryMediaVariant{contentType: "image/jpeg", data: data}, true
		}
	}
	return appServerHistoryMediaVariant{}, false
}

func decodeHistoryMediaImage(contentType string, data []byte) (image.Image, string, bool) {
	reader := bytes.NewReader(data)
	switch strings.ToLower(strings.TrimSpace(strings.Split(contentType, ";")[0])) {
	case "image/png":
		img, err := png.Decode(reader)
		return img, "png", err == nil
	case "image/jpeg", "image/jpg":
		img, err := jpeg.Decode(reader)
		return img, "jpeg", err == nil
	case "image/gif":
		img, err := gif.Decode(reader)
		return img, "gif", err == nil
	case "image/webp":
		img, err := webp.Decode(reader)
		return img, "webp", err == nil
	}
	img, format, err := image.Decode(bytes.NewReader(data))
	return img, format, err == nil
}

func scaledHistoryMediaSize(width int, height int, maxDimension int) (int, int) {
	if width >= height {
		targetWidth := maxDimension
		targetHeight := max(1, height*maxDimension/width)
		return targetWidth, targetHeight
	}
	targetHeight := maxDimension
	targetWidth := max(1, width*maxDimension/height)
	return targetWidth, targetHeight
}

func imageHasTransparency(img image.Image) bool {
	bounds := img.Bounds()
	for y := bounds.Min.Y; y < bounds.Max.Y; y++ {
		for x := bounds.Min.X; x < bounds.Max.X; x++ {
			_, _, _, alpha := img.At(x, y).RGBA()
			if alpha != 0xffff {
				return true
			}
		}
	}
	return false
}

func encodeHistoryMediaJPEG(img image.Image) ([]byte, bool) {
	var buf bytes.Buffer
	if err := jpeg.Encode(&buf, img, &jpeg.Options{Quality: appServerHistoryMediaJPEGQuality}); err != nil {
		return nil, false
	}
	return buf.Bytes(), true
}

func encodeHistoryMediaPNG(img image.Image) ([]byte, bool) {
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		return nil, false
	}
	return buf.Bytes(), true
}

func historyMediaIsPNG(contentType string, format string) bool {
	return strings.EqualFold(strings.TrimSpace(strings.Split(contentType, ";")[0]), "image/png") || strings.EqualFold(format, "png")
}

func (r *Router) redactInlineHistoryImagesInGatewayResponse(payload []byte) ([]byte, bool) {
	rewritten, _, changed := r.redactHistoryImages(payload)
	return rewritten, changed
}

func (r *Router) redactHistoryImages(payload []byte) ([]byte, any, bool) {
	if r == nil || r.historyMedia == nil || !historyMayContainImages(payload) {
		return payload, nil, false
	}
	var root any
	decoder := json.NewDecoder(bytes.NewReader(payload))
	decoder.UseNumber()
	if err := decoder.Decode(&root); err != nil {
		return payload, nil, false
	}
	if !r.redactInlineHistoryImagesValue(root) {
		return payload, root, false
	}
	rewritten, err := json.Marshal(root)
	if err != nil {
		return payload, nil, false
	}
	return rewritten, root, true
}

// 仍匹配原有带双引号的完整类型名。一次定位相邻引号，避免对长正文逐个查找每种类型。
// 这里只做预筛，字段的实际含义由解码后的对象决定。
func historyHasItemType(payload []byte, types ...string) bool {
	first := bytes.IndexByte(payload, '"')
	if first < 0 {
		return false
	}
	for payload = payload[first+1:]; len(payload) != 0; {
		end := bytes.IndexByte(payload, '"')
		if end < 0 {
			return false
		}
		for _, name := range types {
			if string(payload[:end]) == name {
				return true
			}
		}
		payload = payload[end+1:]
	}
	return false
}

func historyMayContainImages(payload []byte) bool {
	// screenshot.url 也可能出现在没有 type 的 _meta 内。
	return bytes.Contains(payload, []byte("data:image/")) ||
		historyHasItemType(payload, "image", "imageGeneration", "mcpToolCall", "dynamicToolCall")
}

func (r *Router) redactInlineHistoryImagesValue(value any) bool {
	switch typed := value.(type) {
	case map[string]any:
		changed := r.redactInlineHistoryImageObject(typed)
		if r.redactInlineHistoryImageGenerationObject(typed) {
			changed = true
		}
		if r.redactInlineHistoryToolImageObject(typed) {
			changed = true
		}
		if r.redactInlineHistoryDataURLObject(typed) {
			changed = true
		}
		for _, child := range typed {
			if r.redactInlineHistoryImagesValue(child) {
				changed = true
			}
		}
		return changed
	case []any:
		changed := false
		for _, child := range typed {
			if r.redactInlineHistoryImagesValue(child) {
				changed = true
			}
		}
		return changed
	default:
		return false
	}
}

func (r *Router) redactInlineHistoryImageObject(object map[string]any) bool {
	rawType, _ := object["type"].(string)
	if strings.TrimSpace(rawType) != "image" {
		return false
	}
	rawURL, _ := object["url"].(string)
	contentType, data, ok := decodeHistoryImageDataURL(rawURL)
	if !ok {
		rawData, _ := object["data"].(string)
		contentType, data, ok = decodeHistoryInlineImage(rawData)
		if !ok {
			return false
		}
	}
	id, ok := r.historyMedia.put(contentType, data)
	if !ok {
		return false
	}
	// 核心逻辑：历史 full 响应里的 inline 图片对首屏文字没有必要，
	// 先替换成短 URL，避免大 base64 把 gateway 历史 cap 撞爆。
	object["url"] = appServerHistoryMediaURLPrefix + id
	delete(object, "data")
	object["contentType"] = contentType
	object["byteCount"] = len(data)
	object["redacted"] = true
	return true
}

// imageGeneration item 的 result 字段是不带 data: 前缀的裸 base64 整图（旁边有 savedPath），
// 单张 1-2MB，是历史 full 响应撞 cap 的最大来源；iPad 端不消费该字段，改写成短 URL 零损失。
func (r *Router) redactInlineHistoryImageGenerationObject(object map[string]any) bool {
	rawType, _ := object["type"].(string)
	if strings.TrimSpace(rawType) != "imageGeneration" {
		return false
	}
	rawResult, _ := object["result"].(string)
	contentType, data, ok := decodeHistoryRawBase64Image(rawResult)
	if !ok {
		return false
	}
	id, ok := r.historyMedia.put(contentType, data)
	if !ok {
		return false
	}
	object["result"] = appServerHistoryMediaURLPrefix + id
	object["resultContentType"] = contentType
	object["resultByteCount"] = len(data)
	object["resultRedacted"] = true
	return true
}

// MCP 和 dynamic tool 的图片可能出现在 url（data URL）或 result（裸 base64）。
// 只检查这些有明确语义的字段，并用图片文件头二次确认，避免误改普通工具文本。
func (r *Router) redactInlineHistoryToolImageObject(object map[string]any) bool {
	rawType, _ := object["type"].(string)
	switch strings.TrimSpace(rawType) {
	case "mcpToolCall", "dynamicToolCall":
	default:
		return false
	}

	changed := false
	for _, field := range []string{"url", "result"} {
		rawValue, _ := object[field].(string)
		contentType, data, ok := decodeHistoryInlineImage(rawValue)
		if !ok {
			continue
		}
		id, ok := r.historyMedia.put(contentType, data)
		if !ok {
			continue
		}
		object[field] = appServerHistoryMediaURLPrefix + id
		object[field+"ContentType"] = contentType
		object[field+"ByteCount"] = len(data)
		object[field+"Redacted"] = true
		changed = true
	}
	return changed
}

// data:image URL 已经显式声明内容类型，不需要依赖外围对象的 type。
// 浏览器工具会把截图放在 result._meta["codex/toolSurface"].screenshot.url，
// screenshot 对象本身没有 type；统一识别 URL 才能避免这类嵌套图片漏过历史响应 cap。
func (r *Router) redactInlineHistoryDataURLObject(object map[string]any) bool {
	rawURL, _ := object["url"].(string)
	contentType, data, ok := decodeHistoryImageDataURL(rawURL)
	if !ok {
		return false
	}
	id, ok := r.historyMedia.put(contentType, data)
	if !ok {
		return false
	}
	object["url"] = appServerHistoryMediaURLPrefix + id
	object["urlContentType"] = contentType
	object["urlByteCount"] = len(data)
	object["urlRedacted"] = true
	return true
}

func decodeHistoryInlineImage(value string) (string, []byte, bool) {
	if contentType, data, ok := decodeHistoryImageDataURL(value); ok {
		return contentType, data, true
	}
	return decodeHistoryRawBase64Image(value)
}

func decodeHistoryRawBase64Image(value string) (string, []byte, bool) {
	trimmed := strings.TrimSpace(value)
	if len(trimmed) < appServerHistoryMediaMinRawBase64Chars {
		return "", nil, false
	}
	if strings.HasPrefix(strings.ToLower(trimmed), "data:") {
		return "", nil, false
	}
	data, err := base64.StdEncoding.DecodeString(trimmed)
	if err != nil || len(data) == 0 {
		return "", nil, false
	}
	contentType := http.DetectContentType(data)
	if !strings.HasPrefix(contentType, "image/") {
		return "", nil, false
	}
	return contentType, data, true
}

func decodeHistoryImageDataURL(value string) (string, []byte, bool) {
	trimmed := strings.TrimSpace(value)
	// 大小写转换只需覆盖元数据，避免复制和转换整段 base64。
	comma := strings.IndexByte(trimmed, ',')
	if comma <= len("data:") || !strings.HasPrefix(strings.ToLower(trimmed[:comma]), "data:image/") {
		return "", nil, false
	}
	metadata := trimmed[len("data:"):comma]
	parts := strings.Split(metadata, ";")
	contentType := strings.TrimSpace(parts[0])
	if !strings.HasPrefix(strings.ToLower(contentType), "image/") {
		return "", nil, false
	}
	isBase64 := false
	for _, part := range parts[1:] {
		if strings.EqualFold(strings.TrimSpace(part), "base64") {
			isBase64 = true
			break
		}
	}
	if !isBase64 {
		return "", nil, false
	}
	data, err := base64.StdEncoding.DecodeString(trimmed[comma+1:])
	if err != nil || len(data) == 0 {
		return "", nil, false
	}
	return contentType, data, true
}

func historyMediaFilename(id, contentType string) string {
	switch strings.ToLower(strings.TrimSpace(contentType)) {
	case "image/png":
		return "history-" + id + ".png"
	case "image/jpeg", "image/jpg":
		return "history-" + id + ".jpg"
	case "image/gif":
		return "history-" + id + ".gif"
	case "image/webp":
		return "history-" + id + ".webp"
	default:
		return "history-" + id + ".bin"
	}
}
